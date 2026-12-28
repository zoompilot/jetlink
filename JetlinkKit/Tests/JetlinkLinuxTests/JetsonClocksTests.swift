#if os(Linux)
  import Foundation
  import JetlinkTestSupport
  import Testing

  @testable import JetlinkLinux

  /// The clocks in a tree of their own: an Orin Nano Super's GPU steps and
  /// two of its modes, no memory or CPU nodes.
  @Suite("A Jetson's clocks")
  struct JetsonClocksTests {
    static func tree() -> Tree {
      let tree = Tree()
      let gpu = "/sys/class/devfreq/17000000.gpu"
      tree.write("\(gpu)/available_frequencies", "306000000 408000000 510000000 612000000 714000000 816000000 918000000 1020000000\n")
      tree.write("\(gpu)/min_freq", "306000000\n")
      tree.write("\(gpu)/max_freq", "1020000000\n")
      tree.write(
        "/etc/nvpmodel.conf",
        """
        < POWER_MODEL ID=0 NAME=15W >
        GPU MAX_FREQ 612000000
        < POWER_MODEL ID=2 NAME=MAXN_SUPER >
        GPU MAX_FREQ -1

        """)
      return tree
    }

    @Test("A GPU cap lowers the GPU's top inside the mode, and never lifts it")
    func gpuCap() throws {
      let tree = Self.tree()
      let top = { (mode: String, cap: Int?) in JetsonClocks(modeName: mode, gpuMax: cap, root: tree.root)?.nodes.first?.clock.top }
      #expect(top("MAXN_SUPER", nil) == 1_020_000_000)
      #expect(top("MAXN_SUPER", 510_000_000) == 510_000_000)
      // the mode's own limit stands when it is lower
      #expect(top("15W", 816_000_000) == 612_000_000)
      // under the slowest step: the slowest
      #expect(top("MAXN_SUPER", 100_000_000) == 306_000_000)
    }

    @Test("Released, the GPU's highest is the capped top and its lowest the bottom")
    func written() throws {
      let tree = Self.tree()
      let clocks = try #require(JetsonClocks(modeName: "MAXN_SUPER", gpuMax: 408_000_000, root: tree.root))
      clocks.release()
      #expect(eventually { tree.read("/sys/class/devfreq/17000000.gpu/max_freq") == "408000000" })
      #expect(tree.read("/sys/class/devfreq/17000000.gpu/min_freq") == "306000000")
    }

    @Test("Quiet Mode's limit holds the GPU at one of its steps, inside the mode and the cap, and goes with the hold")
    func limited() throws {
      let tree = Self.tree()
      let gpu = "/sys/class/devfreq/17000000.gpu"
      func now() -> [Int?] { ["min_freq", "max_freq"].map { Sysfs.readInt(tree.path("\(gpu)/\($0)")).map { $0 / 1_000_000 } } }
      let clocks = try #require(JetsonClocks(modeName: "MAXN_SUPER", gpuMax: 918_000_000, root: tree.root))
      #expect(clocks.mode == "MAXN_SUPER" && clocks.steps.map { $0 / 1_000_000 } == [306, 408, 510, 612, 714, 816, 918])
      // nothing is held yet, so nothing is written, but the limit is kept
      clocks.limit(612_000_000, wait: true)
      #expect(now() == [306, 1020])
      clocks.hold(true)
      #expect(now() == [612, 612])
      clocks.limit(510_000_000, wait: true)
      #expect(now() == [510, 510])
      clocks.limit(816_000_000, wait: true)
      #expect(now() == [816, 816])
      clocks.limit(nil, wait: true)
      #expect(now() == [918, 918])
      clocks.limit(1_020_000_000, wait: true)
      #expect(now() == [918, 918])
      clocks.limit(510_000_000, wait: false)
      #expect(eventually { now() == [510, 510] })
      clocks.release()
      #expect(eventually { now() == [306, 510] })
    }
  }
#endif
