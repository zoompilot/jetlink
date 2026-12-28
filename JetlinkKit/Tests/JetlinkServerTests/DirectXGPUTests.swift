import Foundation
import Testing

@testable import JetlinkLiteRT
@testable import JetlinkServer

/// The GPU LiteRT gets on a Windows PC: chosen from what Windows lists, and
/// named in the artifact's tag.
struct DirectXGPUTests {
  static let radeon = DirectXGPU(name: "AMD Radeon RX 7800 XT", vendorID: 0x1002, deviceID: 0x747e, driver: "32.0.12033.1030")
  static let arc = DirectXGPU(name: "Intel(R) Arc(TM) B580 Graphics", vendorID: 0x8086, deviceID: 0xe20b, driver: "32.0.101.6078")
  /// Windows' own renderer, which does not always say it is software.
  static let basic = DirectXGPU(name: "Microsoft Basic Render Driver", vendorID: 0x1414, deviceID: 0x8c, driver: "10.0.26100.1")

  @Test("The first GPU Windows lists; its own renderer never unless allowed")
  func picks() throws {
    #expect(try DirectXGPU.forLiteRT(list: { [Self.basic, Self.radeon, Self.arc] }, environment: [:]) == Self.radeon)
    #expect(try DirectXGPU.forLiteRT(list: { [Self.basic] }, environment: ["JETLINK_LITERT_SOFTWARE_GPU": "1"]) == Self.basic)
    #expect {
      try DirectXGPU.forLiteRT(list: { [Self.basic] }, environment: [:])
    } throws: {
      "\($0)".contains("no graphics card with a driver")
    }
  }

  @Test("Another card or a driver update is another artifact")
  func tagFollowsTheDriver() {
    func tag(_ gpu: DirectXGPU) -> String { LiteRtBackend(profile: .gpu, preparer: ONNXPreparer(), directX: gpu).deviceTag() }
    #expect(tag(Self.radeon) == "gpu-AMD_Radeon_RX_7800_XT_32.0.12033.1030")
    #expect(tag(Self.arc) == "gpu-Intel_Arc_B580_Graphics_32.0.101.6078")
    #expect(Self.arc.summary == "Intel(R) Arc(TM) B580 Graphics, 8086:e20b, driver 32.0.101.6078")
  }

  #if os(Windows)
    @Test("Windows lists its own renderer on every PC")
    func realWindows() throws {
      let gpus = try DirectXGPU.all()
      let basic = try #require(gpus.first { $0.name == "Microsoft Basic Render Driver" }, "\(gpus)")
      #expect(basic.isRenderer && basic.driver != "0.0.0.0")
    }
  #endif
}
