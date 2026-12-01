import Foundation
import JetlinkTestSupport
import Testing

@testable import JetlinkONNX
@testable import JetlinkORT

/// Real CPU ORT execution of generated parts, not simulated admission results.
/// This checks graph extraction and recurrent bindings; it does not qualify QNN.
@Suite("Automatic independent-branch ORT equivalence", .serialized)
struct IndependentOrtIntegrationTests {
  @Test("Arbitrary model names retain original outputs and state through reset and reload", arguments: [false, true])
  func recurrentEquivalence(parallel: Bool) throws {
    for label in ["future_export_901", "unreleased_variant_b7"] {
      let temporary = try TemporaryDirectory()
      let source = temporary.url.appending(path: "\(label).onnx")
      let state = "state_\(label)", next = "next_\(state)"
      try writeModel(to: source, label: label, state: state, next: next)
      let parts = try IndependentPreparation.prepare(
        source: source, into: temporary.url.appending(path: "prepared"), cacheKey: { "\(label)_\($0)" })
      #expect(parts.map(\.name) == ["vision", "history", "policy"])
      // The second pass constructs fresh sessions over the saved generated
      // files, so it checks reload rather than reusing a resident engine.
      for frames in [128, 32] {
        let reference = try OrtEngine(
          plans: [SessionPlan(model: source, provider: nil, label: "CPU")], device: "test",
          keepAlive: false, keepCPUWarm: false)
        let candidate = try OrtEngine(
          plans: parts.map { SessionPlan(model: $0.url, provider: nil, label: "CPU") }, device: "test",
          keepAlive: false, keepCPUWarm: false, dataflow: true, parallel: parallel)
        defer { reference.close(); candidate.close() }
        try reference.loopState([(state, next)])
        try candidate.loopState([(state, next)])
        #expect(Set(candidate.inputs.keys) == ["img", state])
        #expect(Set(candidate.outputs.keys) == ["outputs", next])
        for frame in 0..<frames {
          if frame == frames / 2 { reference.resetState(); candidate.resetState() }
          let image = [Float(sin(Double(frame) * 0.13)) * 2, Float(cos(Double(frame) * 0.19)) * 3]
          for engine in [reference, candidate] {
            let input = try #require(engine.hostInput("img")).assumingMemoryBound(to: Float.self)
            for i in image.indices { input[i] = image[i] }
            try engine.run()
          }
          let expected = try #require(reference.output("outputs")).assumingMemoryBound(to: Float.self)
          let actual = try #require(candidate.output("outputs")).assumingMemoryBound(to: Float.self)
          // After parity advances, the state input points at the output just
          // produced. Compare it too, independently of the driving output.
          let expectedState = try #require(reference.hostInput(state)).assumingMemoryBound(to: Float.self)
          let actualState = try #require(candidate.hostInput(state)).assumingMemoryBound(to: Float.self)
          for i in 0..<2 {
            #expect(expected[i].isFinite && actual[i].isFinite)
            #expect(abs(expected[i] - actual[i]) <= 1e-6)
            #expect(abs(expectedState[i] - actualState[i]) <= 1e-6)
          }
        }
      }
    }
  }

  private func writeModel(to file: URL, label: String, state: String, next: String) throws {
    let vision = "\(label)_image_embedding", history = "\(label)_history_embedding"
    func value(_ name: String) -> ValueInfo { .tensor(name, DataType.float, [1, 2]) }
    var graph = Graph(name: label)
    graph.inputs = [value("img"), value(state)]
    graph.outputs = [value("outputs"), value(next)]
    graph.valueInfo = [value(vision), value(history)]
    graph.nodes = [
      Node(inputs: ["img"], outputs: [vision], name: "\(label)_a", opType: "Relu"),
      Node(inputs: [state], outputs: [next], name: "\(label)_b", opType: "Sigmoid"),
      Node(inputs: [next], outputs: [history], name: "\(label)_c", opType: "Relu"),
      Node(inputs: [vision, history], outputs: ["outputs"], name: "\(label)_d", opType: "Add"),
    ]
    let empty = Source(bytes: UnsafeRawBufferPointer(start: nil, count: 0))
    var encoded = Encode.model(Model(irVersion: 8, graph: graph), empty)
    var opset = Encoded()
    opset.stringField(1, "")
    opset.intField(2, 18)
    encoded.message(8, opset)
    try PartWriter.write(encoded, empty, to: file, onWrite: { _ in })
  }
}
