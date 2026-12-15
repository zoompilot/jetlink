#if os(Linux)
  import Foundation
  import JetlinkKit

  /// An AMD or Intel GPU's sensors from the kernel's DRM and hwmon sysfs, in
  /// NVML's keys (`NvmlTelemetry`): what a PC that runs LiteRT on Vulkan
  /// reports, since NVML is NVIDIA's alone. The card is the one whose PCI IDs
  /// are the Vulkan GPU's.
  ///
  /// amdgpu gives all of it: temperature, power and its cap, load, the shader
  /// clock, and the fan's PWM. Intel's xe and i915 give the package
  /// temperature where the kernel has it (xe from 6.15), power as an energy
  /// counter, the power limit and the actual clock; no load, no fan. What a
  /// driver does not give reads 0, as a refused NVML query does.
  public final class DrmTelemetry: @unchecked Sendable {
    /// The card's directory, /sys/class/drm/card1/device.
    let device: String
    /// "amdgpu", "xe" or "i915": where the clock is, and how to read it.
    let driver: String
    let temp: String?
    let memoryTemp: String?
    /// µW now (amdgpu), or a µJ counter to divide by time (xe, i915).
    let power: String?
    let energy: String?
    let powerLimit: String?
    let clockFile: String?
    let pwm: String?
    public let name: String
    private let lock = NSLock()
    private var lastEnergy: (microjoules: Int, at: TimeInterval)?
    private var lastWatts = 0.0
    private let clockSource: @Sendable () -> TimeInterval

    /// The card with these PCI IDs, or nil when sysfs has none: a GPU the
    /// kernel does not drive through DRM, or a test's llvmpipe.
    public convenience init?(vendorID: UInt32, deviceID: UInt32, name: String, root: HostRoot = .system) {
      self.init(vendorID: vendorID, deviceID: deviceID, name: name, root: root, clock: { ProcessInfo.processInfo.systemUptime })
    }

    init?(vendorID: UInt32, deviceID: UInt32, name: String, root: HostRoot, clock: @escaping @Sendable () -> TimeInterval) {
      let ids = (String(format: "0x%04x", vendorID), String(format: "0x%04x", deviceID))
      let cards = root.list("/sys/class/drm").filter { $0.hasPrefix("card") && Int($0.dropFirst(4)) != nil }
      guard
        let card = cards.first(where: { card in
          let device = root.path("/sys/class/drm/\(card)/device")
          return Sysfs.read("\(device)/vendor") == ids.0 && Sysfs.read("\(device)/device") == ids.1
        })
      else { return nil }
      let device = root.path("/sys/class/drm/\(card)/device")
      self.device = device
      self.name = name
      clockSource = clock
      driver =
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "\(device)/driver")).map { URL(fileURLWithPath: $0).lastPathComponent }
        ?? ""
      let hwmon = (try? FileManager.default.contentsOfDirectory(atPath: "\(device)/hwmon"))?.sorted().first.map { "\(device)/hwmon/\($0)" }

      // temperatures by their labels: amdgpu's edge, junction and mem; xe's
      // pkg and vram. The edge (or package) is what NVML's GPU temperature is
      // nearest to, and what the thermal states are set against.
      var labeled: [String: String] = [:]
      if let hwmon {
        for file in ((try? FileManager.default.contentsOfDirectory(atPath: hwmon)) ?? []).sorted() where file.hasSuffix("_label") {
          if let label = Sysfs.read("\(hwmon)/\(file)") {
            labeled[label] = "\(hwmon)/\(file.dropLast("_label".count))_input"
          }
        }
      }
      func present(_ path: String?) -> String? { path.flatMap { Sysfs.read($0) != nil ? $0 : nil } }
      temp = present(labeled["edge"]) ?? present(labeled["pkg"]) ?? present(hwmon.map { "\($0)/temp1_input" })
      memoryTemp = present(labeled["mem"]) ?? present(labeled["vram"])
      power = present(hwmon.map { "\($0)/power1_average" }) ?? present(hwmon.map { "\($0)/power1_input" })
      energy = power == nil ? present(hwmon.map { "\($0)/energy1_input" }) : nil
      powerLimit = present(hwmon.map { "\($0)/power1_cap" }) ?? present(hwmon.map { "\($0)/power1_max" })
      pwm = present(hwmon.map { "\($0)/pwm1" })
      switch driver {
      case "amdgpu": clockFile = present("\(device)/pp_dpm_sclk")
      case "xe": clockFile = present("\(device)/tile0/gt0/freq0/act_freq")
      default: clockFile = present(root.path("/sys/class/drm/\(card)/gt_act_freq_mhz"))
      }
    }

    public func read() -> [String: Any] {
      [
        "temp_c": pythonRound(Double(temp.flatMap(Sysfs.readInt) ?? 0) / 1000, 1),
        "memory_temp_c": pythonRound(Double(memoryTemp.flatMap(Sysfs.readInt) ?? 0) / 1000, 1),
        "power_w": pythonRound(watts(), 2),
        "power_limit_w": pythonRound(Double(powerLimit.flatMap(Sysfs.readInt) ?? 0) / 1e6, 1),
        "gpu_load_pct": driver == "amdgpu" ? min(100, Sysfs.readInt("\(device)/gpu_busy_percent") ?? 0) : 0,
        "gpu_clock_mhz": clockMHz(),
        "fan_pct": pwm.flatMap(Sysfs.readInt).map { min(100, $0 * 100 / 255) } ?? 0,
      ]
    }

    /// amdgpu's average power; else the energy counter's rate since the last
    /// read, which the sampler's period (`TelemetrySampler`) keeps short.
    private func watts() -> Double {
      if let power { return Double(Sysfs.readInt(power) ?? 0) / 1e6 }
      guard let energy, let now = Sysfs.readInt(energy) else { return 0 }
      let at = clockSource()
      lock.lock()
      defer { lock.unlock() }
      if let last = lastEnergy, at > last.at, now >= last.microjoules {
        lastWatts = Double(now - last.microjoules) / 1e6 / (at - last.at)
      }
      lastEnergy = (now, at)
      return lastWatts
    }

    /// amdgpu lists its shader clock's levels with the one now marked
    /// ("1: 2482Mhz *"); xe and i915 give the actual clock in MHz.
    private func clockMHz() -> Int {
      guard let clock = clockFile else { return 0 }
      guard driver == "amdgpu" else { return Sysfs.readInt(clock) ?? 0 }
      guard let levels = Sysfs.read(clock), let now = levels.split(separator: "\n").first(where: { $0.hasSuffix("*") }) else { return 0 }
      let words = now.split(separator: " ")
      guard words.count >= 2 else { return 0 }
      return Int(words[1].lowercased().replacingOccurrences(of: "mhz", with: "")) ?? 0
    }
  }
#endif
