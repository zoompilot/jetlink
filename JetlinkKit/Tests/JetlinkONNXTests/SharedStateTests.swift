#if canImport(CoreML)
  import Foundation
  import JetlinkORT
  import JetlinkServer
  import JetlinkTestSupport
  import Testing

  @testable import JetlinkONNX

  /// A model whose vision trunk writes a state the policy reads, in fp32,
  /// prepared for `ane-both` and run: the policy's fp16 edges
  /// (Patches.floatEdgesAsFP16) must not reach the tensors the two share.
  @Suite struct SharedStateTests {
    static let f16 = DataType.float16
    static let f32 = DataType.float
    static let pairs = [(input: "state_feat", output: "next_state_feat"), (input: "state_q", output: "next_state_q")]

    /// The trunk's features are last frame's `state_feat` in the policy, which
    /// queues them 4 deep and adds the oldest to this frame's: an error in the
    /// state shows from the sixth frame on. `handoff` is the type of the
    /// features the trunk hands over directly. Weights in quarters and pixels
    /// of 0 to 6 keep every sum exact in fp16, whatever the order.
    static func model(handoff: Int32) -> OnnxGraphBuilder {
      var random = SeededValues(seed: 7)
      var b = OnnxGraphBuilder()
      b.input("new_img", DataType.uint8, [1, 2, 4, 4])
      b.input("state_feat", f32, [1, 8])
      b.input("state_q", f32, [4, 8])
      b.fp16("weight", [32, 8], random(256).map { ($0 * 4).rounded() / 4 })
      b.int64("flat", [1, 32])
      for (name, value) in [("zero", 0), ("one", 1), ("four", 4)] as [(String, Int64)] { b.int64(name, [value]) }
      b.node("Cast", ["new_img"], ["img16"], [.int("to", Int64(f16))])
      b.node("Reshape", ["img16", "flat"], ["row"])
      b.node("MatMul", ["row", "weight"], ["made"])
      b.node("Cast", ["made"], ["feat"], [.int("to", Int64(handoff))])
      b.node("Cast", ["feat"], ["next_state_feat"], [.int("to", Int64(f32))])
      b.node("Slice", ["state_q", "one", "four", "zero"], ["kept"])
      b.node("Concat", ["kept", "state_feat"], ["next_state_q"], [.int("axis", 0)])
      b.node("Slice", ["state_q", "zero", "one", "zero"], ["oldest"])
      b.node("Cast", ["oldest"], ["added"], [.int("to", Int64(handoff))])
      b.node("Add", ["feat", "added"], ["sum"])
      b.node("Cast", ["sum"], ["outputs"], [.int("to", Int64(f32))])
      b.valueInfo("img16", f16, [1, 2, 4, 4])
      b.valueInfo("row", f16, [1, 32])
      b.valueInfo("made", f16, [1, 8])
      b.valueInfo("feat", handoff, [1, 8])
      b.valueInfo("kept", f32, [3, 8])
      b.valueInfo("oldest", f32, [1, 8])
      b.valueInfo("added", handoff, [1, 8])
      b.valueInfo("sum", handoff, [1, 8])
      b.output("outputs", f32, [1, 8])
      b.output("next_state_feat", f32, [1, 8])
      b.output("next_state_q", f32, [4, 8])
      return b
    }

    /// 12 frames of `outputs`, the state looped by the engine.
    static func frames(_ plans: [SessionPlan]) throws -> [[Float]] {
      let engine = try OrtEngine(plans: plans, device: "test", keepAlive: false, keepCPUWarm: false)
      defer { engine.close() }
      try engine.loopState(pairs)
      var random = SeededValues(seed: 3)
      return try (0..<12).map { _ in
        let image = try #require(engine.hostInput("new_img"))
        #expect(engine.inputs["new_img"]?.type == .float16)
        for (i, value) in random(32).enumerated() {
          image.storeBytes(of: Float16(((value + 1) * 3.5).rounded(.down)), toByteOffset: i * 2, as: Float16.self)
        }
        try engine.run()
        let out = try #require(engine.output("outputs"))
        switch try #require(engine.outputs["outputs"]).type {
        case .float16: return (0..<8).map { Float(out.load(fromByteOffset: $0 * 2, as: Float16.self)) }
        default: return (0..<8).map { out.load(fromByteOffset: $0 * 4, as: Float.self) }
        }
      }
    }

    @Test(arguments: [DataType.float16, DataType.float], ["cpu", "CPUAndNeuralEngine"])
    func thePolicyReadsWhatTheTrunkWrote(handoff: Int32, units: String) throws {
      let tmp = try TemporaryDirectory()
      let source = tmp.url.appending(path: "model.onnx")
      try Data(Self.model(handoff: handoff).bytes).write(to: source)
      func plans(_ layout: CoreMLPreparation.Layout, both: Bool, units: String) throws -> [SessionPlan] {
        let directory = tmp.url.appending(path: "\(layout)", directoryHint: .isDirectory)
        let report = try CoreMLPreparation.prepare(
          source: source, into: directory, layout: layout, policyOnNeuralEngine: both, cacheKey: { "shared\(layout)\($0)" })
        if both {
          #expect(report.halved == 3)
          let trunk = try OnnxMeta.read(contentsOf: report.parts[0].url)
          #expect(trunk.outputs.first { $0.name == "feat" }?.elemType == handoff)
        }
        return try report.parts.map { part in
          guard units != "cpu" else { return SessionPlan(model: part.url, provider: nil, label: "CPU") }
          let cache = directory.appending(path: "coreml-\(part.name)", directoryHint: .isDirectory)
          try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
          return SessionPlan(model: part.url, computeUnits: units, cacheDirectory: cache)
        }
      }
      let want = try Self.frames(plans(.whole, both: false, units: "cpu"))
      let got = try Self.frames(plans(.split, both: true, units: units))
      #expect(want.allSatisfy { $0.contains { abs($0) > 1 } })
      for (k, (a, b)) in zip(want, got).enumerated() {
        #expect(a == b, "frame \(k + 1)")
      }
    }
  }
#endif
