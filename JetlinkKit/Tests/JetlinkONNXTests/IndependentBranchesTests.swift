import Foundation
import JetlinkTestSupport
import Testing

@testable import JetlinkONNX

@Suite("Automatic independent policy branches")
struct IndependentBranchesTests {
  private func policy(_ prefix: String = "arbitrary_") -> Model {
    var b = OnnxGraphBuilder()
    b.input(prefix + "vision", DataType.float, [1, 2])
    b.input(prefix + "past", DataType.float, [1, 2])
    b.fp32(prefix + "shared", [1, 2], [1, 2])
    b.node("Add", [prefix + "past", prefix + "shared"], [prefix + "embedded"])
    b.node("Relu", [prefix + "embedded"], [prefix + "handoff"])
    b.node("Add", [prefix + "vision", prefix + "handoff"], [prefix + "mixed"])
    b.node("Add", [prefix + "mixed", prefix + "shared"], [prefix + "answer"])
    b.node("Identity", [prefix + "past"], [prefix + "next_past"])
    b.valueInfo(prefix + "embedded", DataType.float, [1, 2])
    b.valueInfo(prefix + "handoff", DataType.float, [1, 2])
    b.valueInfo(prefix + "mixed", DataType.float, [1, 2])
    b.output(prefix + "answer", DataType.float, [1, 2])
    b.output(prefix + "next_past", DataType.float, [1, 2])
    return Model(irVersion: 8, graph: b.graph)
  }

  @Test("Renamed tensors use dependency analysis, with original arithmetic and recurrent outputs", arguments: ["arbitrary_", "future_export_"])
  func independent(prefix: String) throws {
    let model = policy(prefix)
    let split = try IndependentBranches.splitPolicy(model, visionInputs: [prefix + "vision"])
    let plan = try #require(split)
    #expect(plan.handoff == [prefix + "handoff"])
    #expect(plan.handoffBytes == 8)
    #expect(plan.prefix.graph?.nodes.map(\.op) == ["Add", "Relu", "Identity"])
    #expect(plan.remainder.graph?.nodes.map(\.op) == ["Add", "Add"])
    #expect(plan.prefix.graph?.inputs.map(\.key) == [prefix + "past"])
    #expect(plan.remainder.graph?.inputs.map(\.key) == [prefix + "vision", prefix + "handoff"])
    #expect(plan.prefix.graph?.outputs.map(\.key) == [prefix + "handoff", prefix + "next_past"])
    #expect(plan.remainder.graph?.outputs.map(\.key) == [prefix + "answer"])
    // An initializer used in both regions is retained unchanged in both.
    #expect(plan.prefix.graph?.initializers.map(\.key) == [prefix + "shared"])
    #expect(plan.remainder.graph?.initializers.map(\.key) == [prefix + "shared"])
    let initial = try #require(model.graph?.initializers.first)
    for part in [plan.prefix, plan.remainder] {
      let retained = try #require(part.graph?.initializers.first)
      #expect(retained.dims == initial.dims && retained.dataType == initial.dataType)
      guard case .owned(let old)? = initial.raw, case .owned(let new)? = retained.raw else {
        Issue.record("fixture initializer was not retained as owned bytes")
        continue
      }
      #expect(new == old)
    }
  }

  @Test("Tied initializers are admitted within the resource bound and rejected above it")
  func sharedWeightLimit() throws {
    let model = policy()
    #expect(
      try IndependentBranches.splitPolicy(
        model, visionInputs: ["arbitrary_vision"], maximumDuplicatedInitializerBytes: 8) != nil)
    #expect(throws: OnnxError.self) {
      _ = try IndependentBranches.splitPolicy(model, visionInputs: ["arbitrary_vision"], maximumDuplicatedInitializerBytes: 7)
    }
  }

  @Test("Declared tied-weight size and overflow are checked without allocating a large fixture", arguments: [false, true])
  func largeSharedWeight(overflow: Bool) throws {
    var model = policy()
    // Raw data intentionally remains eight bytes. The guard must use the
    // declared footprint too, before any provider compilation or part writing.
    model.graph?.initializers[0].dims = [overflow ? Int64.max : Int64((64 << 20) / 4 + 1)]
    #expect(throws: OnnxError.self) { _ = try IndependentBranches.splitPolicy(model, visionInputs: ["arbitrary_vision"]) }
  }

  @Test("An entirely mixed policy has no independent candidate")
  func noIndependentWork() throws {
    var b = OnnxGraphBuilder()
    b.input("a", DataType.float, [1, 2])
    b.input("b", DataType.float, [1, 2])
    b.node("Add", ["a", "b"], ["out"])
    b.output("out", DataType.float, [1, 2])
    #expect(try IndependentBranches.splitPolicy(Model(irVersion: 8, graph: b.graph), visionInputs: ["a"]) == nil)
  }

  @Test("A missing, dynamic or oversized boundary is rejected", arguments: ["missing", "dynamic", "large", "overflow"])
  func invalidBoundary(kind: String) throws {
    var model = policy()
    switch kind {
    case "missing": model.graph?.valueInfo.removeAll { $0.key == "arbitrary_handoff" }
    case "dynamic":
      model.graph?.valueInfo.removeAll { $0.key == "arbitrary_handoff" }
      model.graph?.valueInfo.append(.tensor("arbitrary_handoff", DataType.float, [-1, 2]))
    case "overflow":
      model.graph?.valueInfo.removeAll { $0.key == "arbitrary_handoff" }
      model.graph?.valueInfo.append(.tensor("arbitrary_handoff", DataType.float, [Int64.max, 2]))
    default: break
    }
    #expect(throws: OnnxError.self) {
      _ = try IndependentBranches.splitPolicy(model, visionInputs: ["arbitrary_vision"], maximumHandoffBytes: kind == "large" ? 7 : 32 << 20)
    }
  }

  @Test("Nested graph attributes, randomness and unknown data dependencies are rejected", arguments: ["graph", "random", "unknown", "custom"])
  func unsafeGraph(kind: String) throws {
    var model = policy()
    switch kind {
    case "graph":
      model.graph?.nodes[0].attributes.append(
        Attribute(
          bytes: .owned([]), name: "body", type: 5, i: 0, f: 0, ints: [], s: "", floats: [], t: nil))
    case "random": model.graph?.nodes[0].opType = "RandomUniformLike"
    case "custom": model.graph?.nodes[0].domain = "uninspected.vendor"
    default: model.graph?.nodes[0].inputs[0] = "unknown_history_value"
    }
    #expect(throws: OnnxError.self) { _ = try IndependentBranches.splitPolicy(model, visionInputs: ["arbitrary_vision"]) }
  }

  @Test("Local functions are carried with the part that calls them")
  func functions() throws {
    var model = policy()
    model.functions = [LocalFunction(raw: 0..<0, name: "Embedding", domain: "local", calls: [("Add", "")])]
    model.graph?.nodes[0].opType = "Embedding"
    model.graph?.nodes[0].domain = "local"
    let split = try IndependentBranches.splitPolicy(model, visionInputs: ["arbitrary_vision"])
    let plan = try #require(split)
    #expect(plan.prefix.functions.map(\.name) == ["Embedding"])
    #expect(plan.remainder.functions.isEmpty)
  }

  @Test("An original output also consumed across the cut is rejected")
  func intermediateOutput() throws {
    var model = policy()
    model.graph?.outputs.append(.tensor("arbitrary_handoff", DataType.float, [1, 2]))
    #expect(throws: OnnxError.self) { _ = try IndependentBranches.splitPolicy(model, visionInputs: ["arbitrary_vision"]) }
  }

  private func slicedPolicy(
    _ prefix: String = "queue_", rows: Int64 = 4, kept: Int64 = 3, derived: Bool = false,
    prefixConsumer: Bool = false, dynamicStart: Bool = false
  ) -> Model {
    var b = OnnxGraphBuilder()
    b.input(prefix + "vision", DataType.float, [1, 2])
    b.input(prefix + "past", DataType.float, [rows, 2])
    b.input(prefix + "context", DataType.float, [1, 2])
    b.fp32(prefix + "weight", [1, 2], [2, 3])
    if dynamicStart { b.input(prefix + "start", DataType.int64, [1]) } else { b.int64(prefix + "start", [rows - kept]) }
    b.int64(prefix + "end", [rows])
    b.int64(prefix + "axis", [0])
    b.node("Mul", [prefix + "context", prefix + "weight"], [prefix + "embedding"])
    if derived {
      b.node("Identity", [prefix + "past"], [prefix + "processed"])
      b.valueInfo(prefix + "processed", DataType.float, [rows, 2])
    }
    b.node("Slice", [prefix + (derived ? "processed" : "past"), prefix + "start", prefix + "end", prefix + "axis"], [prefix + "tail"])
    if prefixConsumer {
      b.node("Identity", [prefix + "tail"], [prefix + "inspect_tail"])
      b.output(prefix + "inspect_tail", DataType.float, [kept, 2])
    }
    b.node("Add", [prefix + "vision", prefix + "tail"], [prefix + "mixed"])
    b.node("Add", [prefix + "mixed", prefix + "embedding"], [prefix + "answer"])
    b.node("Identity", [prefix + "past"], [prefix + "next_past"])
    b.valueInfo(prefix + "embedding", DataType.float, [1, 2])
    b.valueInfo(prefix + "tail", DataType.float, [kept, 2])
    b.valueInfo(prefix + "mixed", DataType.float, [kept, 2])
    b.output(prefix + "answer", DataType.float, [kept, 2])
    b.output(prefix + "next_past", DataType.float, [rows, 2])
    return Model(irVersion: 8, graph: b.graph)
  }

  @Test("An unchanged constant queue Slice moves to the remainder while learned history stays parallel", arguments: ["queue_", "future_export_"])
  func smallerQueueBoundary(prefix: String) throws {
    let model = slicedPolicy(prefix)
    let plan = try #require(try IndependentBranches.splitPolicy(model, visionInputs: [prefix + "vision"]))
    #expect(plan.handoff == [prefix + "embedding"])
    #expect(plan.handoffBytes == 8)  // formerly 8 embedding + 24 sliced queue bytes
    #expect(plan.prefix.graph?.nodes.map(\.op) == ["Mul", "Identity"])
    #expect(plan.remainder.graph?.nodes.map(\.op) == ["Slice", "Add", "Add"])
    let originalSlice = try #require(model.graph?.nodes.first { $0.op == "Slice" })
    let movedSlice = try #require(plan.remainder.graph?.nodes.first { $0.op == "Slice" })
    #expect(movedSlice.name == originalSlice.name && movedSlice.inputs == originalSlice.inputs && movedSlice.outputs == originalSlice.outputs)
    #expect(plan.prefix.graph?.initializers.map(\.key) == [prefix + "weight"])
    #expect(plan.remainder.graph?.initializers.map(\.key) == [prefix + "start", prefix + "end", prefix + "axis"])
    #expect(plan.remainder.graph?.inputs.map(\.key) == [prefix + "vision", prefix + "past", prefix + "embedding"])
    #expect(plan.prefix.graph?.outputs.map(\.key) == [prefix + "embedding", prefix + "next_past"])
    #expect(plan.remainder.graph?.outputs.map(\.key) == [prefix + "answer"])
  }

  @Test("A shared prefix consumer, derived source or nonconstant Slice parameter prevents moving it", arguments: ["consumer", "derived", "parameter"])
  func retainsQueueSlice(reason: String) throws {
    let model = slicedPolicy(derived: reason == "derived", prefixConsumer: reason == "consumer", dynamicStart: reason == "parameter")
    let plan = try #require(try IndependentBranches.splitPolicy(model, visionInputs: ["queue_vision"]))
    #expect(plan.prefix.graph?.nodes.contains { $0.op == "Slice" } == true)
    #expect(plan.remainder.graph?.nodes.contains { $0.op == "Slice" } == false)
    #expect(plan.handoffBytes == 32)
  }

  @Test("Moving a tiny Slice of a larger state would increase boundary I/O, so it stays in history")
  func retainsTinyQueueSlice() throws {
    let plan = try #require(try IndependentBranches.splitPolicy(slicedPolicy(rows: 128, kept: 1), visionInputs: ["queue_vision"]))
    #expect(plan.prefix.graph?.nodes.contains { $0.op == "Slice" } == true)
    #expect(plan.handoff == ["queue_embedding", "queue_tail"])
    #expect(plan.handoffBytes == 16)
  }

  @Test("The public wrapper writes independent parts before removing the mapped policy")
  func sourcePreparation() throws {
    var b = OnnxGraphBuilder()
    b.input("img", DataType.float16, [1, 2])
    b.input("past", DataType.float16, [1, 2])
    b.fp16("weight", [1, 2], [1, 2])
    b.node("Relu", ["img"], ["feature"])
    b.node("Add", ["past", "weight"], ["embedding"])
    b.node("Add", ["feature", "embedding"], ["answer"])
    b.node("Identity", ["past"], ["next_past"])
    b.valueInfo("feature", DataType.float16, [1, 2])
    b.valueInfo("embedding", DataType.float16, [1, 2])
    b.output("answer", DataType.float16, [1, 2])
    b.output("next_past", DataType.float16, [1, 2])
    let temporary = try TemporaryDirectory()
    let source = temporary.url.appending(path: "source.onnx")
    let destination = temporary.url.appending(path: "prepared")
    try Data(b.bytes).write(to: source)
    let parts = try IndependentPreparation.prepare(source: source, into: destination, cacheKey: { "test-" + $0 })
    #expect(parts.map(\.name) == ["vision", "history", "policy"])
    #expect(parts.map { $0.url.lastPathComponent } == ["vision.onnx", "history.onnx", "policy_remaining.onnx"])
    #expect(parts.map(\.weightBytes) == [0, 4, 0])
    #expect(!FileManager.default.fileExists(atPath: destination.appending(path: "policy.onnx").path))
    let history = try OnnxMeta.read(contentsOf: parts[1].url)
    let remainder = try OnnxMeta.read(contentsOf: parts[2].url)
    #expect(history.inputs.map(\.name) == ["past"])
    #expect(history.outputs.map(\.name) == ["embedding", "next_past"])
    #expect(remainder.inputs.map(\.name) == ["feature", "embedding"])
    #expect(remainder.outputs.map(\.name) == ["answer"])
    #expect(history.prop("COREML_CACHE_KEY") == "test-history")
    #expect(remainder.prop("COREML_CACHE_KEY") == "test-policy_remaining")
  }

}
