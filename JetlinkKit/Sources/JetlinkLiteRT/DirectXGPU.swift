import CLiteRt
import Foundation

/// A GPU Windows lists. LiteRT's GPU accelerator on Windows is WebGPU's, Dawn,
/// which runs on Direct3D 12, whoever made the GPU.
public struct DirectXGPU: Sendable, Equatable {
  public let name: String
  public let vendorID: UInt32
  public let deviceID: UInt32
  /// "32.0.101.6078", as Device Manager shows it.
  public let driver: String
  /// Windows' CPU renderer, WARP: it can say it is hardware, but not hide its IDs.
  public let isRenderer: Bool

  public init(name: String, vendorID: UInt32, deviceID: UInt32, driver: String, software: Bool = false) {
    self.name = name
    self.vendorID = vendorID
    self.deviceID = deviceID
    self.driver = driver
    isRenderer = software || (vendorID, deviceID) == (0x1414, 0x8c)
  }

  /// What the GPU's compiled programs are good for, the chip in a LiteRT
  /// artifact's tag: another card or a driver update compiles the model again.
  public var chip: String {
    "\(name.replacingOccurrences(of: #"\((R|TM)\)"#, with: "", options: .regularExpression)) \(driver)"
  }

  /// For the log: "AMD Radeon RX 7800 XT, 1002:747e, driver 32.0.12033.1030".
  public var summary: String { "\(name), \(String(format: "%04x:%04x", vendorID, deviceID)), driver \(driver)" }

  /// Every GPU Windows lists, fastest first by its own reckoning, which puts a
  /// graphics card before an integrated GPU.
  public static func all() throws -> [DirectXGPU] {
    var gpus = [jl_dxgi_gpu](repeating: jl_dxgi_gpu(), count: 16)
    var count = 0
    try LiteRtError.check(jl_dxgi_gpus(&gpus, gpus.count, &count))
    return gpus.prefix(count).map { gpu in
      DirectXGPU(
        name: withUnsafeBytes(of: gpu.name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) },
        vendorID: gpu.vendor_id, deviceID: gpu.device_id,
        driver: [48, 32, 16, 0].map { String(gpu.driver_version >> $0 & 0xffff) }.joined(separator: "."), software: gpu.software != 0)
    }
  }

  /// The GPU LiteRT will run on, or why there is none. Windows' CPU renderer
  /// only for the tests, with $JETLINK_LITERT_SOFTWARE_GPU.
  public static func forLiteRT(
    list: () throws -> [DirectXGPU] = all, environment: [String: String] = ProcessInfo.processInfo.environment
  ) throws -> DirectXGPU {
    let software = !(environment[VulkanGPU.softwareVariable] ?? "").isEmpty
    guard let gpu = try list().first(where: { software || !$0.isRenderer }) else {
      throw LiteRtError("Windows has no graphics card with a driver: install the one its maker offers")
    }
    return gpu
  }
}
