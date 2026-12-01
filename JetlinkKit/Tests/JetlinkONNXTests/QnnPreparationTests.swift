import Foundation
import JetlinkTestSupport
import Testing

@testable import JetlinkONNX

@Suite struct QnnPreparationTests {
  @Test("Prescaling retains a native normalization and its original learned parameters")
  func nativeNormalization() throws {
    var builder = OnnxGraphBuilder()
    builder.input("x", DataType.float16, [1, 2])
    builder.fp16("scale", [2], [1, 2])
    builder.fp16("bias", [2], [0.25, -0.5])
    builder.node("LayerNormalization", ["x", "scale", "bias"], ["y"], [.float("epsilon", 1e-4)])
    builder.output("y", DataType.float16, [1, 2])
    let weights = builder.graph.initializers
    var graph = builder.graph
    #expect(try QnnPreparation.fusedLayerNorms(&graph) == 1)
    #expect(graph.nodes.map(\.op) == ["Mul", "LayerNormalization"])
    #expect(graph.nodes[1].inputs.dropFirst() == ["scale", "bias"])
    #expect(graph.nodes[1].outputs == ["y"])
    #expect(graph.nodes[1].attribute("epsilon")?.f == Float(1e-4) / 16)
    #expect(graph.initializers.prefix(weights.count).map(\.key) == weights.map(\.key))
    let raw: (Tensor) -> [UInt8]? = { tensor in
      guard case .owned(let bytes)? = tensor.raw else { return nil }
      return bytes
    }
    #expect(graph.initializers.prefix(weights.count).map(raw) == weights.map(raw))
    #expect(graph.initializers.last?.key == "__qnn_fused_norm_scale4")
    // A second transformation must not silently apply another factor of four.
    #expect(throws: OnnxError.self) { _ = try QnnPreparation.fusedLayerNorms(&graph) }
  }

  @Test("Optional normalization statistics are rejected rather than changing their meaning")
  func optionalStatistics() {
    var builder = OnnxGraphBuilder()
    builder.input("x", DataType.float16, [1, 2])
    builder.node("LayerNormalization", ["x", "scale"], ["y", "mean"])
    var graph = builder.graph
    #expect(throws: OnnxError.self) { _ = try QnnPreparation.fusedLayerNorms(&graph) }
    #expect(graph.nodes.map(\.op) == ["LayerNormalization"])
  }

  @Test("A custom-domain operation is not treated as standard ONNX normalization")
  func customDomain() throws {
    var b = OnnxGraphBuilder()
    b.input("x", DataType.float16, [1, 2])
    b.node("LayerNormalization", ["x", "scale"], ["out"], [.float("epsilon", 1e-4)])
    b.graph.nodes[0].domain = "vendor.normalization"
    var graph = b.graph
    #expect(try QnnPreparation.fusedLayerNorms(&graph) == 0)
    #expect(graph.nodes.count == 1 && graph.nodes[0].inputs == ["x", "scale"])
    #expect(graph.nodes[0].domainName == "vendor.normalization")
    #expect(graph.nodes[0].attribute("epsilon")?.f == Float(1e-4))
    #expect(graph.initializers.isEmpty && graph.valueInfo.isEmpty)
  }

  @Test("Reserved tensor and scalar names cannot alias existing graph inputs", arguments: ["__qnn_fused_norm_0", "__qnn_fused_norm_scale4"])
  func nameCollisions(name: String) {
    var b = OnnxGraphBuilder()
    b.input("x", DataType.float16, [1, 2])
    b.input(name, DataType.float16, [1, 2])
    b.node("LayerNormalization", ["x", "scale"], ["out"])
    var graph = b.graph
    #expect(throws: OnnxError.self) { _ = try QnnPreparation.fusedLayerNorms(&graph) }
    #expect(graph.nodes.map(\.op) == ["LayerNormalization"])
    #expect(graph.initializers.isEmpty && graph.valueInfo.isEmpty)
  }

  @Test("Whole, split and independent QNN preparation preserve native norms and learned payloads", arguments: ["whole", "split", "independent"])
  func preparedLayouts(route: String) throws {
    var b = OnnxGraphBuilder()
    b.input("img", DataType.float16, [1, 32])
    b.input("past", DataType.float16, [1, 32])
    b.fp16("weight", [32, 32], (0..<1024).map { Float($0 % 17) / 32 })
    b.fp16("projection_bias", [32], (0..<32).map { Float($0) / 64 })
    b.fp16("scale", [32], (0..<32).map { 0.5 + Float($0) / 64 })
    b.fp16("bias", [32], (0..<32).map { -0.25 + Float($0) / 128 })
    b.node("MatMul", ["img", "weight"], ["projected"])
    b.node("Add", ["projected", "projection_bias"], ["features"])
    let attributes: [Attribute] = [.int("axis", -1), .int("stash_type", 1), .float("epsilon", 1e-4)]
    b.node("LayerNormalization", ["features", "scale", "bias"], ["vision_norm"], attributes)
    b.node("LayerNormalization", ["past", "scale", "bias"], ["history_norm"], attributes)
    b.node("Add", ["vision_norm", "history_norm"], ["answer"])
    b.node("Identity", ["past"], ["next_past"])
    for name in ["projected", "features", "vision_norm", "history_norm"] { b.valueInfo(name, DataType.float16, [1, 32]) }
    b.output("answer", DataType.float16, [1, 32])
    b.output("next_past", DataType.float16, [1, 32])
    let temporary = try TemporaryDirectory()
    let source = temporary.url.appending(path: "source.onnx")
    try Data(b.bytes).write(to: source)
    // This fixture must exercise the CoreML rewrite we deliberately avoid.
    let apple = try CoreMLPreparation.prepare(
      source: source, into: temporary.url.appending(path: "apple"), layout: .whole, cacheKey: { $0 })
    #expect(apple.gemms == 1)

    let directory = temporary.url.appending(path: "qnn")
    let parts: [CoreMLPreparation.Part]
    if route == "independent" {
      parts = try IndependentPreparation.prepare(source: source, into: directory, cacheKey: { "qnn-" + $0 })
      #expect(parts.map(\.name) == ["vision", "history", "policy"])
    } else {
      let report = try CoreMLPreparation.prepare(
        source: source, into: directory, layout: route == "whole" ? .qnnPrefillBase : .qnnSplit,
        policyOnNeuralEngine: true, cacheKey: { "qnn-" + $0 })
      #expect(report.norms == 2 && report.gemms == 0 && report.heads == 0)
      #expect(report.masks == 0 && report.folds == 0 && report.slices == 0 && report.halved == 0)
      #expect(report.parts.map(\.name) == (route == "whole" ? ["model"] : ["vision", "policy"]))
      parts = report.parts
    }
    let original = Dictionary(uniqueKeysWithValues: b.graph.initializers.map { ($0.key, $0) })
    var retained = Set<String>()
    var normCount = 0
    for part in parts {
      let data = try Data(contentsOf: part.url)
      try data.withUnsafeBytes { bytes in
        let mapped = Source(bytes: bytes)
        let parsed = try Decode.model(mapped)
        let graph = try #require(parsed.graph)
        #expect(!graph.nodes.contains { $0.op == "Gemm" })
        #expect(!graph.initializers.contains { $0.key.contains("__fp32") || $0.key.hasPrefix("__layernorm_prescale_") })
        for node in graph.nodes where node.op == "LayerNormalization" {
          normCount += 1
          #expect(node.inputs.dropFirst() == ["scale", "bias"])
          #expect(node.attribute("epsilon")?.f == Float(1e-4) / 16)
          #expect(node.attribute("axis")?.i == -1 && node.attribute("stash_type")?.i == 1)
        }
        for weight in graph.initializers {
          if let before = original[weight.key] {
            retained.insert(weight.key)
            #expect(weight.dims == before.dims && weight.elementType == before.elementType)
            guard case .owned(let raw)? = before.raw else { throw OnnxError("test weight has no owned payload") }
            #expect(try Elements.littleEndian(weight, mapped) == raw)
          }
          if weight.key == "__qnn_fused_norm_scale4" {
            #expect(try Elements.littleEndian(weight, mapped) == Elements.encode([0.25], as: DataType.float16))
          }
        }
      }
    }
    #expect(normCount == 2 && retained == Set(original.keys))
  }
}
