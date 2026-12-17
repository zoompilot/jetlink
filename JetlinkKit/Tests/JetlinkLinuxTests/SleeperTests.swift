#if os(Linux)
  import Foundation
  import Glibc
  import JetlinkServer
  import Testing

  @testable import JetlinkLinux

  /// The sleeper on a copy of the Jetson's sysfs and a clock the test moves.
  /// The kernel is the writer: `mem` to /sys/power/state sleeps (the success
  /// count rises), or fails with the errno the test chooses.
  final class Kernel: @unchecked Sendable {
    let tree = Tree.jetsonCopy()
    let monotonic = Locked(1000.0)
    /// The wall clock, moving with the monotonic one.
    let wall = Locked(1_800_000_000.0)
    let lines = Lines()
    /// Each write, as (path under the tree, text).
    let writes = Locked<[(String, String)]>([])
    /// errno for a write to a path ending so.
    let failing = Locked<[String: Int32]>([:])
    /// Whether a suspend sleeps, or returns at once without sleeping.
    let sleeps = Locked(true)

    /// Made at once, so the idle count starts with the kernel.
    private(set) var sleeper: Sleeper!

    let commands = FakeCommands()

    /// `seen`: a comma has shown up this boot already, as for a server
    /// restarted after a drive; the count is `after` from the start.
    init(seen: Bool = true, untilSeen: TimeInterval = Sleeper.untilSeenDefault) {
      tree.makeDirectory("/run")
      if seen { tree.write(Sleeper.seenFile, "1800000000\n") }
      sleeper = Sleeper(
        after: 120, untilSeen: untilSeen, root: tree.root, lockPath: tree.path("/run/jetlink-awake.lock"),
        monotonic: { [monotonic] in monotonic.value }, wallClock: { [wall] in wall.value },
        runner: commands,
        write: { [unowned self] path, text throws(KernelError) in try kernelWrite(path, text) }, log: lines.log)
    }

    /// The state file, as a dictionary.
    var state: [String: String] {
      var out: [String: String] = [:]
      for line in (tree.read(Sleeper.stateFile) ?? "").split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1)
        if parts.count == 2 { out[String(parts[0])] = String(parts[1]) }
      }
      return out
    }

    private func kernelWrite(_ path: String, _ text: String) throws(KernelError) {
      let relative = String(path.dropFirst(tree.url.path.count))
      writes.value.append((relative, text))
      if let error = failing.value.first(where: { relative.hasSuffix($0.key) })?.value {
        throw KernelError(what: path, errno: error)
      }
      if relative == "/sys/power/state" {
        if sleeps.value {
          let count = Int(tree.read("/sys/power/suspend_stats/success")!.trimmingCharacters(in: .whitespacesAndNewlines))!
          tree.write("/sys/power/suspend_stats/success", "\(count + 1)\n")
        }
        return
      }
      try Sysfs.write(path, text)
    }

    var suspends: Int { writes.value.filter { $0.0 == "/sys/power/state" }.count }

    func wait(_ seconds: TimeInterval) {
      monotonic.value += seconds
      wall.value += seconds
    }
  }

  @Suite("Sleeping before the comma")
  struct BeforeTheCommaTests {
    @Test("No comma this boot: half an hour, not two minutes, and the state file says when")
    func halfAnHour() {
      let kernel = Kernel(seen: false)
      #expect(kernel.lines.has(.info, "no comma yet this boot: suspending after 30 min without one"))
      #expect(!kernel.sleeper.handle(.absent))
      #expect(kernel.state["JETLINK_SLEEP"] == "counting")
      #expect(kernel.state["JETLINK_SLEEP_SEEN"] == "0")
      #expect(kernel.state["JETLINK_SLEEP_AT"] == "1800001800")
      kernel.wait(120)
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(1679)
      #expect(!kernel.sleeper.handle(.absent))
      #expect(kernel.suspends == 0)
      kernel.wait(1)
      #expect(kernel.sleeper.handle(.absent))
      #expect(kernel.suspends == 1)
      // back on the button: another half hour for the comma to show up
      #expect(kernel.state["JETLINK_SLEEP_AT"] == "\(1_800_001_800 + 1800)")
    }

    @Test("0 waits for a comma: no suspend, however long")
    func waits() {
      let kernel = Kernel(seen: false, untilSeen: 0)
      #expect(kernel.lines.has(.info, "not suspending until one has connected"))
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(100_000)
      #expect(!kernel.sleeper.handle(.absent))
      #expect(kernel.suspends == 0)
      #expect(kernel.state["JETLINK_SLEEP"] == "waiting")
      #expect(kernel.state["JETLINK_SLEEP_AT"] == nil)
    }

    @Test("The first comma: said, written to /run, and from then on two minutes after it goes")
    func firstComma() {
      let kernel = Kernel(seen: false)
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(60)
      #expect(!kernel.sleeper.handle(.present))
      #expect(kernel.tree.read(Sleeper.seenFile) != nil)
      #expect(kernel.lines.count("a comma is here") == 1)
      #expect(kernel.state["JETLINK_SLEEP"] == "comma")
      #expect(kernel.state["JETLINK_SLEEP_SEEN"] == "1")
      // a second visit says nothing new
      #expect(!kernel.sleeper.handle(.connected))
      #expect(kernel.lines.count("a comma is here") == 1)
      kernel.wait(600)
      #expect(!kernel.sleeper.handle(.absent))
      #expect(kernel.state["JETLINK_SLEEP"] == "counting")
      #expect(kernel.state["JETLINK_SLEEP_AT"] == "\(Int(kernel.wall.value) + 120)")
      kernel.wait(120)
      #expect(kernel.sleeper.handle(.absent))
    }

    @Test("A comma over TCP counts as one")
    func overTCP() {
      let kernel = Kernel(seen: false)
      #expect(!kernel.sleeper.handle(.absent))
      #expect(!kernel.sleeper.handle(.connected))
      #expect(!kernel.sleeper.handle(.disconnected))
      kernel.wait(120)
      #expect(kernel.sleeper.handle(.absent))
    }

    @Test("A restarted server finds the comma it saw this boot in /run")
    func restarted() {
      let kernel = Kernel(seen: true)
      #expect(!kernel.lines.has(.info, "no comma yet this boot"))
      #expect(kernel.state["JETLINK_SLEEP_SEEN"] == "1")
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(120)
      #expect(kernel.sleeper.handle(.absent))
    }

    @Test("Off until the next boot: held, said once; on again, the count starts from there")
    func offUntilBoot() {
      let kernel = Kernel(seen: false)
      kernel.tree.write(Sleeper.offFile, "web page\n")
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(1800)
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(5)
      #expect(!kernel.sleeper.handle(.absent))
      #expect(kernel.suspends == 0)
      #expect(kernel.lines.count("sleep is off until the next boot") == 1)
      #expect(kernel.state["JETLINK_SLEEP"] == "off")
      kernel.tree.remove(Sleeper.offFile)
      #expect(!kernel.sleeper.handle(.absent))
      #expect(kernel.lines.count("no longer held awake; suspending after 1800 s more") == 1)
      #expect(kernel.state["JETLINK_SLEEP"] == "counting")
      kernel.wait(1799)
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(1)
      #expect(kernel.sleeper.handle(.absent))
    }

    @Test("A server that does not sleep takes away a state file left behind")
    func noSleeper() {
      let tree = Tree.jetsonCopy()
      tree.write(Sleeper.stateFile, "JETLINK_SLEEP=counting\n")
      _ = LinuxHost.hooks(sleepAfter: 0, poweroff: false, telemetry: nil, root: tree.root)
      #expect(tree.read(Sleeper.stateFile) == nil)
    }
  }

  @Suite("Sleeper")
  struct SleeperTests {
    @Test("No gadget for sleep_after seconds: deep suspend, and back")
    func sleeps() {
      let kernel = Kernel()
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(119)
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(1)
      #expect(kernel.sleeper.handle(.absent))
      #expect(kernel.suspends == 1)
      #expect(kernel.commands.ran.all.isEmpty)
      #expect(kernel.lines.has(.info, "no gadget for 120 s, suspending"))
      #expect(kernel.lines.has(.info, "resumed after"))
      // Deep is selected already ("s2idle [deep]"), and every hub is armed.
      #expect(!kernel.writes.value.contains { $0.0 == "/sys/power/mem_sleep" })
      #expect(!kernel.writes.value.contains { $0.0.hasSuffix("/power/wakeup") })
      // Only an edge wakes it: no clock alarm is set
      #expect(!kernel.writes.value.contains { $0.0.hasPrefix("/sys/class/rtc") })
      // Awake again on a USB edge: whatever woke it gets the whole count to show up.
      kernel.wait(119)
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(1)
      #expect(kernel.sleeper.handle(.absent))
      #expect(kernel.suspends == 2)
    }

    @Test("The optional sleep hook brackets even a rejected suspend", arguments: [Int32(0), EBUSY])
    func sleepHook(error: Int32) {
      let kernel = Kernel()
      let hook = "/usr/lib/systemd/system-sleep/jetlink"
      kernel.tree.write(hook, "")
      if error != 0 { kernel.failing.value = ["/sys/power/state": error] }
      kernel.wait(120)
      #expect(kernel.sleeper.idle() == (error == 0))
      let path = kernel.tree.path(hook)
      #expect(kernel.commands.ran.all == [[path, "pre", "suspend"], [path, "post", "suspend"]])
    }

    @Test("A connection or its end restarts the count while the gadget is away")
    func touches() {
      for event in [GadgetIdleEvent.connected, .disconnected] {
        let kernel = Kernel()
        #expect(!kernel.sleeper.handle(.absent))
        kernel.wait(100)
        // a comma over TCP, with no gadget on the bus
        #expect(!kernel.sleeper.handle(event))
        kernel.wait(100)
        #expect(!kernel.sleeper.handle(.absent))
        kernel.wait(20)
        #expect(kernel.sleeper.handle(.absent))
      }
    }

    @Test("A gadget held with no session longer than sleep_after starts the count when it goes, not before")
    func countsFromTheGoing() {
      let kernel = Kernel()
      #expect(!kernel.sleeper.handle(.present))
      // The session that never said hello: nothing polls meanwhile.
      kernel.wait(200)
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(119)
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(1)
      #expect(kernel.sleeper.handle(.absent))
      #expect(kernel.suspends == 1)
    }

    @Test("A hub shipped disarmed is armed before the suspend; one that will not arm is said loudly")
    func hubs() {
      let kernel = Kernel()
      kernel.tree.write("/sys/bus/usb/devices/2-1/power/wakeup", "disabled\n")
      kernel.tree.write("/sys/bus/usb/devices/usb1/power/wakeup", "disabled\n")
      kernel.failing.value = ["/usb1/power/wakeup": EACCES]
      kernel.wait(120)
      #expect(kernel.sleeper.idle())
      #expect(kernel.tree.read("/sys/bus/usb/devices/2-1/power/wakeup") == "enabled\n")
      // 1-3 is Bluetooth (class e0), disabled and left alone.
      #expect(kernel.tree.read("/sys/bus/usb/devices/1-3/power/wakeup") == "disabled\n")
      #expect(kernel.lines.has(.error, "hub(s) usb1 could not be armed for remote wakeup"))
    }

    @Test("s2idle only: never sleeps; deep offered but not selected: selects it")
    func deep() {
      let kernel = Kernel()
      kernel.tree.write("/sys/power/mem_sleep", "[s2idle]\n")
      kernel.wait(120)
      #expect(!kernel.sleeper.idle())
      #expect(!kernel.sleeper.enabled)
      kernel.wait(1000)
      #expect(!kernel.sleeper.idle())
      #expect(kernel.suspends == 0)
      #expect(kernel.lines.has(.error, "deep suspend is not available (mem_sleep: [s2idle])"))

      let offered = Kernel()
      offered.tree.write("/sys/power/mem_sleep", "[s2idle] deep\n")
      offered.wait(120)
      #expect(offered.sleeper.idle())
      #expect(offered.tree.read("/sys/power/mem_sleep") == "deep")

      let refused = Kernel()
      refused.tree.write("/sys/power/mem_sleep", "[s2idle] deep\n")
      refused.failing.value = ["/sys/power/mem_sleep": EINVAL]
      refused.wait(120)
      #expect(!refused.sleeper.idle())
      #expect(!refused.sleeper.enabled)

      let unknown = Kernel()
      unknown.tree.remove("/sys/power/mem_sleep")
      unknown.wait(120)
      #expect(unknown.sleeper.idle())
    }

    @Test("EBUSY, EINVAL and the rest back off 10 s, doubling to 300 s", arguments: [EBUSY, EINVAL, EIO, EAGAIN])
    func backsOff(errno: Int32) {
      let kernel = Kernel()
      kernel.failing.value = ["/sys/power/state": errno]
      kernel.wait(120)
      var attempts = 0
      for backoff in [10.0, 20, 40, 80, 160, 300, 300] {
        #expect(!kernel.sleeper.idle())
        attempts += 1
        #expect(kernel.suspends == attempts)
        kernel.wait(backoff - 1)
        #expect(!kernel.sleeper.idle())
        #expect(kernel.suspends == attempts)
        kernel.wait(1)
      }
      #expect(kernel.sleeper.enabled)
      #expect(kernel.lines.has(.warning, "suspend failed"))
      // Unlike a failure, the comma resets the backoff; the retry time stands.
      kernel.sleeper.touch()
      kernel.failing.value = [:]
      kernel.wait(120)
      #expect(kernel.sleeper.idle())
    }

    @Test("EACCES, EPERM, EROFS and ENOENT turn sleeping off for good", arguments: [EACCES, EPERM, EROFS, ENOENT])
    func disables(errno: Int32) {
      let kernel = Kernel()
      kernel.failing.value = ["/sys/power/state": errno]
      kernel.wait(120)
      #expect(!kernel.sleeper.idle())
      #expect(!kernel.sleeper.enabled)
      kernel.failing.value = [:]
      kernel.wait(10_000)
      #expect(!kernel.sleeper.idle())
      #expect(kernel.suspends == 1)
      #expect(kernel.lines.has(.error, "sleep disabled"))
    }

    @Test("A write that returns with the success count unmoved never slept, and backs off")
    func wokeDuringFreeze() {
      let kernel = Kernel()
      kernel.tree.write("/sys/power/suspend_stats/last_failed_step", "suspend\n")
      kernel.tree.write("/sys/power/suspend_stats/last_failed_dev", "3610000.usb\n")
      kernel.sleeps.value = false
      kernel.wait(120)
      #expect(!kernel.sleeper.idle())
      #expect(kernel.lines.has(.warning, "without sleeping (last failed step suspend in 3610000.usb)"))
      kernel.wait(9)
      #expect(!kernel.sleeper.idle())
      kernel.sleeps.value = true
      kernel.wait(1)
      #expect(kernel.sleeper.idle())
    }
  }

  @Suite("Hold awake")
  struct HoldAwakeTests {
    /// A `jetlink caffeinate`: a shared flock on its own read-only open.
    final class Holder {
      let fd: Int32

      init(_ path: String) {
        fd = open(path, O_RDONLY | O_CLOEXEC)
        precondition(fd >= 0 && flock(fd, LOCK_SH) == 0)
      }

      func release() {
        close(fd)
      }
    }

    func kernel() -> Kernel {
      let kernel = Kernel()
      try! Sleeper.createAwakeLock(kernel.tree.path("/run/jetlink-awake.lock"))
      return kernel
    }

    @Test("Held: no suspend, said once, looked at again each poll")
    func held() {
      let kernel = kernel()
      let holder = Holder(kernel.tree.path("/run/jetlink-awake.lock"))
      defer { holder.release() }
      #expect(!kernel.sleeper.handle(.absent))
      kernel.wait(120)
      for _ in 0..<5 {
        #expect(!kernel.sleeper.handle(.absent))
        kernel.wait(0.5)
      }
      #expect(kernel.suspends == 0)
      #expect(kernel.lines.count("held awake by jetlink caffeinate") == 1)
    }

    @Test("Released: the count starts again from the release")
    func released() {
      let kernel = kernel()
      let holder = Holder(kernel.tree.path("/run/jetlink-awake.lock"))
      kernel.wait(500)
      #expect(!kernel.sleeper.idle())
      holder.release()
      #expect(!kernel.sleeper.idle())
      #expect(kernel.lines.count("no longer held awake") == 1)
      kernel.wait(119)
      #expect(!kernel.sleeper.idle())
      kernel.wait(1)
      #expect(kernel.sleeper.idle())
      #expect(kernel.suspends == 1)
    }

    @Test("A holder that died let go with its descriptor: no hold")
    func staleHolder() {
      let kernel = kernel()
      Holder(kernel.tree.path("/run/jetlink-awake.lock")).release()
      kernel.wait(120)
      #expect(kernel.sleeper.idle())
      #expect(kernel.lines.count("held awake") == 0)
    }

    @Test("The daemon makes the lock world-readable whatever the umask, and keeps one that is there")
    func created() throws {
      let tree = Tree()
      let path = tree.path("/jetlink-awake.lock")
      let old = umask(0o077)
      defer { umask(old) }
      try Sleeper.createAwakeLock(path)
      var info = stat()
      stat(path, &info)
      #expect(info.st_mode & 0o777 == 0o644)
      let holder = Holder(path)
      defer { holder.release() }
      try Sleeper.createAwakeLock(path)
      #expect(FileManager.default.fileExists(atPath: path))
    }
  }
#endif
