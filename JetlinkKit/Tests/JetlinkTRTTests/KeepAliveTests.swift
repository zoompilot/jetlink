#if JL_TRT_FAKE
  import CTrt
  import Foundation
  import JetlinkTestSupport
  import Testing

  @testable import JetlinkServer
  @testable import JetlinkTRT

  /// CudaKeepAlive's switch and knobs, and its way out on a shim with no GPU.
  /// The filler itself needs a GPU: scripts/keepalive/ptx.sh checks its PTX.
  @Suite("CUDA keep-alive")
  struct KeepAliveTests {
    @Test("Off unless JETLINK_TRT_KEEPALIVE=1")
    func off() {
      #expect(CudaKeepAlive.Settings([:]) == nil)
      #expect(CudaKeepAlive.Settings(["JETLINK_TRT_KEEPALIVE": "0"]) == nil)
      #expect(CudaKeepAlive.Settings(["JETLINK_TRT_KEEPALIVE_BLOCKS": "16"]) == nil)
    }

    @Test("The knobs, and the defaults for what is missing or out of range")
    func knobs() throws {
      let defaults = try #require(CudaKeepAlive.Settings(["JETLINK_TRT_KEEPALIVE": "1"]))
      #expect(defaults.blocks == 512 && defaults.iters == 8 && defaults.tileMB == 0)
      let set = try #require(
        CudaKeepAlive.Settings([
          "JETLINK_TRT_KEEPALIVE": "1", "JETLINK_TRT_KEEPALIVE_BLOCKS": "16", "JETLINK_TRT_KEEPALIVE_ITERS": "50",
          "JETLINK_TRT_KEEPALIVE_TILE_MB": "64",
        ]))
      #expect(set.blocks == 16 && set.iters == 50 && set.tileMB == 64)
      #expect(set.description == "16 blocks, 50 rounds, 64 MB of tiles")
      let wild = try #require(
        CudaKeepAlive.Settings([
          "JETLINK_TRT_KEEPALIVE": "1", "JETLINK_TRT_KEEPALIVE_BLOCKS": "0", "JETLINK_TRT_KEEPALIVE_ITERS": "lots",
          "JETLINK_TRT_KEEPALIVE_TILE_MB": "-1",
        ]))
      #expect(wild == defaults)
    }

    @Test("Without a filler (the fake has no GPU) it is nil, and leaves nothing live")
    func noFiller() throws {
      let trt = try fakeTensorRT()
      let settings = try #require(CudaKeepAlive.Settings(["JETLINK_TRT_KEEPALIVE": "1"]))
      #expect(CudaKeepAlive.make(trt, settings, log: ServerLog(category: "test")) == nil)
      #expect(trt.live.allSatisfy { $0 == 0 })
    }
  }
#endif
