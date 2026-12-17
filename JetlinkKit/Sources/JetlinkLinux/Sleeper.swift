#if os(Linux)
  import Foundation
  import Glibc
  import JetlinkServer

  /// Suspends the box once the comma has been gone long enough (Python's
  /// `jetlink/server/sleep.py`).
  ///
  /// On an always-on supply a Jetson idles at about 7 W, a flat battery over
  /// a long park. Deep suspend keeps the engine resident: about 6 s back,
  /// against about 65 s for a cold boot and a plan reload. USB is the wake
  /// source and both edges wake it, so this is a loop, not a command from the
  /// comma: ignition-off pulls the gadget and wakes the box, and no gadget for
  /// `after` seconds means sleep again. Writing `mem` to /sys/power/state
  /// blocks until resume, so the USB loop carries on where it stopped with
  /// the engine, the CUDA context and the gadget's descriptor intact. Nothing
  /// else wakes it: a box whose USB wake fails sleeps until it is
  /// power-cycled.
  ///
  /// `jetlink caffeinate` holds the box awake with a shared flock on
  /// /run/jetlink-awake.lock; a held lock puts off the suspend until it goes.
  ///
  /// Until a comma has shown up this boot, the count is `untilSeen`, not
  /// `after`: a Jetson powered up on a bench is being worked on, and one that
  /// boots in a parked car without its comma still sleeps in the end. The
  /// files that say so are in /run, which a boot empties: a restart of the
  /// server keeps them, a reboot does not.
  public final class Sleeper: @unchecked Sendable {
    public static let retryMin: TimeInterval = 10
    public static let retryMax: TimeInterval = 300
    /// Before a comma this boot: half an hour.
    public static let untilSeenDefault: TimeInterval = 1800
    /// Outside any systemd RuntimeDirectory, so a restart of the server never
    /// unlinks it under a holder.
    public static let awakeLock = "/run/jetlink-awake.lock"
    /// Made when a comma first shows up this boot.
    public static let seenFile = "/run/jetlink-comma-seen"
    /// `jetlink sleep off` and the web page's "until the next boot": no
    /// suspend while it is there.
    public static let offFile = "/run/jetlink-sleep-off"
    /// What the sleeper will do, for the web page and the login message:
    /// `KEY=VALUE` lines, rewritten when that changes.
    public static let stateFile = "/run/jetlink-sleep"

    public let after: TimeInterval
    /// The count before a comma has shown up this boot; 0 waits for one.
    public let untilSeen: TimeInterval
    let root: HostRoot
    let lockPath: String
    /// CLOCK_MONOTONIC, for the idle count: it stands still while asleep.
    let monotonic: @Sendable () -> TimeInterval
    /// The wall clock, for when the state file says the suspend is due.
    let wallClock: @Sendable () -> TimeInterval
    /// Every write to sysfs: `mem` to /sys/power/state returns once the box
    /// is back. A test's stand-in for the kernel.
    let write: @Sendable (String, String) throws(KernelError) -> Void
    let runner: any HostCommands
    let log: ServerLog

    private let lock = NSLock()
    private(set) var enabled = true
    private var lastSeen: TimeInterval
    private var retryAt: TimeInterval = 0
    private var backoff = Sleeper.retryMin
    /// What holds the box awake at the last due count: a `jetlink
    /// caffeinate`, or sleep turned off until the next boot.
    private var held: Hold?
    /// The last poll found no gadget.
    private var gone = false
    /// A comma has shown up this boot.
    private var seen: Bool
    /// A comma is on the bus or connected: no count runs.
    private var present = false
    /// The state file as last written.
    private var published = ""

    enum Hold: Equatable {
      case caffeinate, off

      var said: String {
        switch self {
        case .caffeinate: "held awake by jetlink caffeinate"
        case .off: "sleep is off until the next boot (jetlink sleep off)"
        }
      }
    }

    init(
      after: TimeInterval, untilSeen: TimeInterval = Sleeper.untilSeenDefault, root: HostRoot, lockPath: String,
      monotonic: @escaping @Sendable () -> TimeInterval = { Sleeper.now(CLOCK_MONOTONIC) },
      wallClock: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
      runner: any HostCommands = SpawnedCommands(),
      write: @escaping @Sendable (String, String) throws(KernelError) -> Void = Sysfs.write, log: ServerLog = ServerLog(category: "sleep")
    ) {
      self.after = after
      self.untilSeen = untilSeen
      self.root = root
      self.lockPath = lockPath
      self.monotonic = monotonic
      self.wallClock = wallClock
      self.runner = runner
      self.write = write
      self.log = log
      lastSeen = monotonic()
      seen = root.exists(Sleeper.seenFile)
      if !seen {
        log.info(
          untilSeen > 0
            ? "no comma yet this boot: suspending after \(Int(untilSeen / 60)) min without one, then \(Int(after)) s after a comma goes"
            : "no comma yet this boot: not suspending until one has connected")
      }
      publish()
    }

    static func now(_ clock: clockid_t) -> TimeInterval {
      var time = timespec()
      clock_gettime(clock, &time)
      return TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1e9
    }

    /// `ServerHooks.gadgetIdle`: only an absent gadget may end in a suspend.
    /// True when the box slept.
    public func handle(_ event: GadgetIdleEvent) -> Bool {
      switch event {
      case .present, .connected:
        lock.withLock {
          if event == .present { gone = false }
          present = true
        }
        commaSeen()
        touch()
        return false
      case .disconnected:
        lock.withLock { present = false }
        touch()
        return false
      case .absent:
        // The count starts when the gadget goes, as Python's did. A gadget
        // held with no session is not polled, so without this one that
        // leaves after `after` seconds of that suspends the box at once.
        let leaving = lock.withLock {
          defer { gone = true }
          return !gone
        }
        if leaving {
          lock.withLock { present = false }
          touch()
          return false
        }
        return idle()
      }
    }

    /// The first comma this boot: from now on the count is `after`.
    private func commaSeen() {
      let first = lock.withLock {
        defer { seen = true }
        return !seen
      }
      guard first else { return }
      let path = root.path(Sleeper.seenFile)
      if FileManager.default.createFile(atPath: path, contents: Data("\(Int(wallClock()))\n".utf8)) {
        log.info("a comma is here: suspending \(Int(after)) s after it goes, until the next boot")
      } else {
        log.warning("cannot write \(path): a restart of the server waits for the comma again")
      }
    }

    /// The count that applies now; nil when none runs out.
    private var count: TimeInterval? {
      let count = seen ? after : untilSeen
      return count > 0 ? count : nil
    }

    public func touch() {
      lock.withLock {
        lastSeen = monotonic()
        backoff = Sleeper.retryMin
      }
      publish()
    }

    /// True when the box slept, and is back.
    public func idle() -> Bool {
      let due = lock.withLock {
        let now = monotonic()
        guard enabled, let count else { return false }
        return now - lastSeen >= count && now >= retryAt
      }
      guard due else { return false }
      let hold: Hold? = root.exists(Sleeper.offFile) ? .off : heldAwake() ? .caffeinate : nil
      let wasHeld = lock.withLock {
        defer { held = hold }
        return held
      }
      if let hold {
        if wasHeld != hold {
          log.info(hold.said)
          publish()
        }
        return false
      }
      if wasHeld != nil {
        // The count starts again from the release, not from the comma.
        log.info("no longer held awake; suspending after \(Int(lock.withLock { count } ?? after)) s more without a gadget")
        touch()
        return false
      }
      let slept = suspend()
      lock.withLock {
        let now = monotonic()
        if slept {
          // Woken by an edge: give whatever caused it the whole count to show up.
          lastSeen = now
          backoff = Sleeper.retryMin
        } else {
          retryAt = now + backoff
          backoff = min(backoff * 2, Sleeper.retryMax)
        }
      }
      publish()
      return slept
    }

    // MARK: the state file

    /// What the sleeper will do, in the state file's words: `comma` while one
    /// is here, `held` or `off` while held awake, `counting` with the wall
    /// clock it is due at, `waiting` for a comma before any count, `never`
    /// once suspending is off for good.
    func state() -> [(String, String)] {
      lock.withLock {
        var state: String
        var at: Int?
        if !enabled {
          state = "never"
        } else if present {
          state = "comma"
        } else if let held {
          state = held == .off ? "off" : "held"
        } else if let count {
          state = "counting"
          let due = max(lastSeen + count, retryAt)
          at = Int((wallClock() + due - monotonic()).rounded())
        } else {
          state = "waiting"
        }
        var lines = [("JETLINK_SLEEP", state)]
        if let at { lines.append(("JETLINK_SLEEP_AT", String(at))) }
        lines += [
          ("JETLINK_SLEEP_SEEN", seen ? "1" : "0"), ("JETLINK_SLEEP_AFTER", String(Int(after))), ("JETLINK_SLEEP_UNTIL_SEEN", String(Int(untilSeen))),
        ]
        return lines
      }
    }

    /// Rewrites the state file when what it says has changed.
    func publish() {
      let text = state().map { "\($0.0)=\($0.1)\n" }.joined()
      let changed = lock.withLock {
        defer { published = text }
        return published != text
      }
      guard changed else { return }
      let path = root.path(Sleeper.stateFile)
      do {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
      } catch {
        log.debug("cannot write \(path): \(error)")
      }
    }

    /// No sleeper on this server: a state file left by an earlier one would
    /// say a suspend is coming that never will.
    public static func removeState(_ root: HostRoot = .system) {
      try? FileManager.default.removeItem(atPath: root.path(stateFile))
    }

    /// Creates the hold-awake lock for `jetlink caffeinate`, world-readable
    /// so a holder needs no sudo. Throws when it cannot (not root).
    public static func createAwakeLock(_ path: String = Sleeper.awakeLock) throws(KernelError) {
      let fd = open(path, O_RDONLY | O_CREAT | O_CLOEXEC, 0o644)
      guard fd >= 0 else { throw KernelError(what: path, errno: errno) }
      // The umask may have taken bits off.
      fchmod(fd, 0o644)
      close(fd)
    }

    /// Whether a `jetlink caffeinate` holds the lock. A holder that died let
    /// go with its descriptor, so a stale one never counts.
    func heldAwake() -> Bool {
      let fd = open(lockPath, O_RDONLY | O_CLOEXEC)
      guard fd >= 0 else { return false }
      defer { close(fd) }
      if flock(fd, LOCK_EX | LOCK_NB) == 0 {
        flock(fd, LOCK_UN)
        return false
      }
      return errno == EWOULDBLOCK
    }

    // MARK: the suspend

    /// Whether the box slept. Only an edge wakes it: USB, or the button.
    private func suspend() -> Bool {
      guard selectDeep() else {
        lock.withLock { enabled = false }
        publish()
        return false
      }
      let power = root.path("/sys/power")
      let successes = Sysfs.readInt("\(power)/suspend_stats/success") ?? -1
      // Writing sysfs bypasses systemd-sleep. Run only our optional hook,
      // with the same arguments, including post on a failed suspend.
      let hook = "/usr/lib/systemd/system-sleep/jetlink"
      let installed = root.exists(hook)
      func notify(_ phase: String) {
        guard installed else { return }
        let result = runner.run([root.path(hook), phase, "suspend"], timeout: 5)
        if result.status != 0 { log.warning("sleep hook \(phase) failed (\(result.status)): \(result.output)") }
      }
      notify("pre")
      defer { notify("post") }
      // CLOCK_BOOTTIME keeps counting while asleep
      let start = Sleeper.now(CLOCK_BOOTTIME)
      log.info("no gadget for \(Int(after)) s, suspending")
      armHubWakeup()
      do throws(KernelError) {
        try write("\(power)/state", "mem")
      } catch {
        if [EACCES, EPERM, EROFS, ENOENT].contains(error.errno) {
          // Configuration, not weather: nothing will change by the next try.
          log.error("cannot write \(power)/state (\(error)); sleep disabled")
          lock.withLock { enabled = false }
          publish()
        } else {
          // EBUSY is the freezer giving up, EINVAL a mode the platform
          // refused: both are worth another try later.
          log.warning("suspend failed: \(error) (\(failure()))")
        }
        return false
      }
      let asleep = Sleeper.now(CLOCK_BOOTTIME) - start
      if successes >= 0 && (Sysfs.readInt("\(power)/suspend_stats/success") ?? -1) <= successes {
        // A clean return with the counter unmoved: a wake edge landed during
        // the freeze and the box never left.
        log.warning("suspend returned after \(String(format: "%.1f", asleep)) s without sleeping (\(failure()))")
        return false
      }
      log.info("resumed after \(Int(asleep.rounded())) s asleep")
      return true
    }

    /// Deep suspend: s2idle keeps the CPUs in idle states and saves nothing
    /// worth having. False when deep is not to be had.
    private func selectDeep() -> Bool {
      let path = root.path("/sys/power/mem_sleep")
      // No mem_sleep at all: "mem" means whatever the platform does.
      guard let modes = Sysfs.read(path), !modes.isEmpty else { return true }
      if modes.contains("[deep]") { return true }
      guard modes.split(separator: " ").contains("deep") else {
        log.error("deep suspend is not available (mem_sleep: \(modes)), not sleeping")
        return false
      }
      do {
        try write(path, "deep")
      } catch {
        log.error("could not select deep suspend: \(error)")
        return false
      }
      return true
    }

    /// Arms remote wakeup on every hub, and says so loudly when it cannot.
    /// The comma hangs off the carrier's Realtek hub, which has to signal a
    /// connect up before the root hub hears about it and which ships
    /// disarmed: disarmed, a sleeping Jetson answered a bind with a bus reset
    /// and needed its button; armed, it resumed 4 s after the bind. Which hub
    /// carries the gadget depends on the negotiated speed, so all of them.
    @discardableResult
    func armHubWakeup() -> [String] {
      let devices = "/sys/bus/usb/devices"
      var disarmed: [String] = []
      for device in root.list(devices) {
        // Interfaces ("2-1:1.0") have no bDeviceClass and are skipped here.
        guard Sysfs.read(root.path("\(devices)/\(device)/bDeviceClass")) == "09" else { continue }
        let wakeup = root.path("\(devices)/\(device)/power/wakeup")
        guard Sysfs.read(wakeup) == "disabled" else { continue }
        do {
          try write(wakeup, "enabled\n")
        } catch {
          disarmed.append(device)
        }
      }
      if !disarmed.isEmpty {
        log.error(
          "hub(s) \(disarmed.joined(separator: ", ")) could not be armed for remote wakeup: the comma presenting its gadget may not wake this box"
        )
      }
      return disarmed
    }

    private func failure() -> String {
      let stats = root.path("/sys/power/suspend_stats")
      let step = Sysfs.read("\(stats)/last_failed_step").flatMap { $0.isEmpty ? nil : $0 } ?? "?"
      let device = Sysfs.read("\(stats)/last_failed_dev") ?? ""
      return "last failed step \(step)" + (device.isEmpty ? "" : " in \(device)")
    }
  }
#endif
