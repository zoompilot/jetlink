#if os(Linux)
  import Foundation
  import JetlinkServer

  /// A Jetson's GPU, memory and CPU clocks, set live inside the limits of
  /// the power mode the installer named: held at its top while a comma is
  /// connected or an engine builds (`--clocks on`), and left to NVIDIA's
  /// scaling otherwise. Each clock is a lowest and a highest in sysfs (the
  /// GPU's and memory's devfreq nodes, cpufreq's policies); held is both at
  /// the top. The limits come from nvpmodel's configuration, so they hold
  /// where nvpmodel could not switch to the mode without a restart. A GPU
  /// cap (`--gpu-max`) lowers the GPU's top further, inside the mode: a
  /// lower peak draw for each frame, and so less coil whine. Quiet Mode lowers
  /// it again, to what each model needs (`GPUSpeed`).
  public final class JetsonClocks: GPUSpeed, @unchecked Sendable {
    /// After the comma leaves, how long the clocks stay up: a handover or a
    /// cable's blip reconnects within it.
    static let dropAfter: TimeInterval = 5

    struct Node {
      let name: String
      let minFile: String
      let maxFile: String
      var clock: JetsonPower.Clock
    }

    let root: HostRoot
    public let mode: String
    /// The GPU's, inside the mode and the cap.
    private let gpu: JetsonPower.Clock
    /// The GPU's first, with Quiet Mode's limit in it as well.
    private(set) var nodes: [Node]
    private let log = ServerLog(category: "clocks")
    /// Everything below runs on it, off the threads that report events.
    private let queue = DispatchQueue(label: "io.zoompilot.jetlink.clocks")
    private var connected = false
    private var building = false
    private var tuning = false
    private var held: Bool?
    private var drop: DispatchWorkItem?

    /// nil off a Jetson (no GPU devfreq node): the clocks stay as they are.
    /// `gpuMax` in hertz, nil for the mode's own limit.
    public init?(modeName: String, gpuMax: Int? = nil, root: HostRoot = .system) {
      guard let devfreq = gpuDevfreq(root) else { return nil }
      let limits = (JetsonPower.limits(Sysfs.read(root.path("/etc/nvpmodel.conf")) ?? "", mode: modeName) ?? JetsonPower.ModeLimits()).gpu(max: gpuMax)
      var found = [
        JetsonClocks.node(root, "GPU", devfreq, steps: "available_frequencies", min: "min_freq", max: "max_freq", cap: limits.gpu),
        JetsonClocks.node(
          root, "memory", root.path("/sys/class/devfreq/bwmgr"), steps: "available_frequencies", min: "min_freq", max: "max_freq", cap: limits.memory),
      ]
      for policy in root.list("/sys/devices/system/cpu/cpufreq") where policy.hasPrefix("policy") {
        found.append(
          JetsonClocks.node(
            root, "CPU", root.path("/sys/devices/system/cpu/cpufreq/\(policy)"), steps: "scaling_available_frequencies", min: "scaling_min_freq",
            max: "scaling_max_freq", cap: limits.cpu))
      }
      guard let gpuNode = found[0] else { return nil }
      self.root = root
      mode = modeName
      gpu = gpuNode.clock
      nodes = [gpuNode] + found.dropFirst().compactMap { $0 }
      let capped = gpuMax == nil ? "" : ", the GPU at \(gpuNode.clock.top / 1_000_000) MHz or less"
      log.info("clocks inside power mode \(modeName)\(capped)")
    }

    /// Off: NVIDIA's scaling, once, for clocks an earlier run held.
    public func release() {
      queue.async { self.apply(false) }
    }

    /// On: follows the comma and the builds from the host's events.
    public func follow(_ host: EngineHost) {
      release()
      host.subscribe { [self] event in
        switch event {
        case .link(let link):
          queue.async {
            self.connected = link.state == .connected; self.update()
          }
        case .engine(let engine):
          queue.async {
            self.building = engine.state == .building; self.update()
          }
        default: break
        }
      }
    }

    // MARK: Quiet Mode

    public var steps: [Int] { gpu.steps.filter { $0 <= gpu.top } }

    public func limit(_ hertz: Int?, wait: Bool) {
      let set: @Sendable () -> Void = { [self] in
        let before = nodes[0].clock.top
        nodes[0].clock = JetsonPower.Clock(steps: gpu.steps, cap: min(gpu.top, hertz ?? gpu.top))
        let top = nodes[0].clock.top
        guard let held, top != before else { return }
        do throws(KernelError) {
          try write(nodes[0], hold: held, rising: held && top > before)
        } catch {
          log.warning("cannot set the GPU's clock: \(error)")
        }
      }
      if wait { queue.sync(execute: set) } else { queue.async(execute: set) }
    }

    public func hold(_ on: Bool) {
      queue.sync {
        tuning = on
        update()
      }
    }

    /// Up at once; down only once nothing has wanted them for `dropAfter`.
    private func update() {
      if connected || building || tuning {
        drop?.cancel()
        drop = nil
        apply(true)
      } else if held == true, drop == nil {
        let item = DispatchWorkItem { [self] in
          drop = nil
          if !(connected || building || tuning) { apply(false) }
        }
        drop = item
        queue.asyncAfter(deadline: .now() + JetsonClocks.dropAfter, execute: item)
      }
    }

    /// Every clock keeps the mode's top as its highest, written each time:
    /// nvpmodel at boot or a `jetson_clocks` by hand rewrites it, and would
    /// otherwise lift a GPU cap until the server restarts. Held raises its
    /// lowest to that top, free puts it back at the bottom.
    private func apply(_ hold: Bool) {
      guard hold != held else { return }
      var failed: [String] = []
      for node in nodes {
        do throws(KernelError) {
          try write(node, hold: hold)
        } catch {
          failed.append("\(node.name): \(error)")
        }
      }
      held = hold
      log.info(hold ? "clocks held at the power mode's top" : "clocks left to NVIDIA's scaling")
      if !failed.isEmpty { log.warning("cannot set every clock: \(failed.joined(separator: "; "))") }
    }

    /// `rising` while held, a drive's frames are waiting for it: straight up,
    /// with no moment at the bottom between. Else down first, so the top is
    /// never under the lowest.
    private func write(_ node: Node, hold: Bool, rising: Bool = false) throws(KernelError) {
      if !rising { try Sysfs.write(node.minFile, "\(node.clock.bottom)") }
      try Sysfs.write(node.maxFile, "\(node.clock.top)")
      if hold { try Sysfs.write(node.minFile, "\(node.clock.top)") }
    }

    /// `directory` is a full path; cpufreq without a table names only its ends.
    static func node(_ root: HostRoot, _ name: String, _ directory: String, steps: String, min: String, max: String, cap: Int?) -> Node? {
      var found = (Sysfs.read("\(directory)/\(steps)") ?? "").split(separator: " ").compactMap { Int($0) }
      if found.isEmpty { found = ["cpuinfo_min_freq", "cpuinfo_max_freq"].compactMap { Sysfs.readInt("\(directory)/\($0)") } }
      guard !found.isEmpty else { return nil }
      return Node(name: name, minFile: "\(directory)/\(min)", maxFile: "\(directory)/\(max)", clock: JetsonPower.Clock(steps: found, cap: cap))
    }
  }
#endif
