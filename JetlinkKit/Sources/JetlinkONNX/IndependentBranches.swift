import Foundation

/// A conservative, node-level split of a policy into work independent of its
/// vision inputs and the remainder. No tensor slicing or arithmetic rewrite is
/// involved. This is a candidate plan, not a numerical or performance approval.
enum IndependentBranches {
  struct Plan {
    let prefix: Model
    let remainder: Model
    let handoff: [String]
    let handoffBytes: Int
  }

  static func splitPolicy(
    _ model: Model, visionInputs: Set<String>, maximumHandoffBytes: Int = 32 << 20,
    maximumDuplicatedInitializerBytes: Int = 64 << 20
  ) throws -> Plan? {
    guard let graph = model.graph else { throw OnnxError("the policy has no graph") }
    guard maximumHandoffBytes > 0, maximumDuplicatedInitializerBytes >= 0 else {
      throw OnnxError("invalid independent-branch resource limit")
    }
    let inputNames = graph.inputs.map(\.key)
    let outputNames = graph.outputs.map(\.key)
    let inputs = Set(inputNames)
    guard !visionInputs.isEmpty, visionInputs.isSubset(of: inputs), visionInputs != inputs,
      inputs.count == inputNames.count, Set(outputNames).count == outputNames.count,
      !inputs.contains(""), !outputNames.contains("")
    else { throw OnnxError("independent policy requires distinct vision and other inputs") }
    let initializerNames = graph.initializers.map(\.key)
    let initializers = Set(initializerNames)
    guard initializers.count == initializerNames.count, !initializers.contains(""), initializers.isDisjoint(with: inputs) else {
      throw OnnxError("independent policy requires unambiguous constant initializers")
    }
    // A same-name graph input/output is an in-place interface the session DAG
    // cannot distinguish from a handoff produced by another session.
    guard inputs.isDisjoint(with: outputNames), initializers.isDisjoint(with: outputNames) else {
      throw OnnxError("independent policy does not support direct input or initializer outputs")
    }
    guard graph.sparseInitializers == 0, graph.quantizationAnnotations == 0 else {
      throw OnnxError("independent policy does not support sparse or annotated initializers")
    }
    try validateFunctions(model)
    for info in graph.inputs + graph.outputs { _ = try byteCount(info) }
    // Missing internal value_info is allowed unless it is a cut boundary;
    // explicitly dynamic shapes are never treated as static.
    for info in graph.valueInfo {
      if let shape = info.shape, shape.dims.contains(where: { $0.value == nil || $0.param != nil || ($0.value ?? 0) <= 0 }) {
        throw OnnxError("independent policy has a dynamic shape for \(info.key)")
      }
    }

    // Bit 1: the vision frontier; bit 2: the other policy inputs. Constants
    // have no dependency bits and can be copied into either extracted part.
    var dependencies = Dictionary(uniqueKeysWithValues: initializerNames.map { ($0, UInt8(0)) })
    for name in inputNames { dependencies[name] = visionInputs.contains(name) ? 1 : 2 }
    var prefixNodes = Set<Int>()
    var producers = Set(inputNames + initializerNames)
    for (index, node) in graph.nodes.enumerated() {
      try validateNode(node, functions: model.functions)
      var bits: UInt8 = 0
      for input in node.inputs where !input.isEmpty {
        guard let inputBits = dependencies[input] else {
          throw OnnxError("independent policy input \(input) is unknown or not topologically ordered")
        }
        bits |= inputBits
      }
      for output in node.outputs where !output.isEmpty {
        guard producers.insert(output).inserted else { throw OnnxError("independent policy has multiple writers for \(output)") }
        dependencies[output] = bits
      }
      if bits == 2 { prefixNodes.insert(index) }
    }
    guard outputNames.allSatisfy({ dependencies[$0] != nil }) else { throw OnnxError("independent policy has an unknown output") }
    guard !prefixNodes.isEmpty else { return nil }
    var valueInfo: [String: ValueInfo] = [:]
    for info in graph.valueInfo + graph.inputs + graph.outputs { valueInfo[info.key] = info }
    moveBoundarySlices(graph, prefixNodes: &prefixNodes, initializers: initializers, valueInfo: valueInfo)
    let made = Set(prefixNodes.flatMap { graph.nodes[$0].outputs }.filter { !$0.isEmpty })
    let remainderReads = Set(graph.nodes.enumerated().filter { !prefixNodes.contains($0.offset) }.flatMap { $0.element.inputs })
    let handoffSet = made.intersection(remainderReads)
    let handoff = graph.nodes.flatMap(\.outputs).filter(handoffSet.contains)
    guard !handoff.isEmpty else { return nil }
    // OrtEngine currently exposes terminal DAG outputs only. A source output
    // read again in the other part would disappear from that host interface.
    guard handoffSet.isDisjoint(with: outputNames) else {
      throw OnnxError("independent policy cannot expose an output that also crosses the cut")
    }

    var handoffBytes = 0
    for name in handoff {
      guard let info = valueInfo[name] else { throw OnnxError("independent policy records no shape for handoff \(name)") }
      let bytes = try byteCount(info)
      let sum = handoffBytes.addingReportingOverflow(bytes)
      guard !sum.overflow, sum.partialValue <= maximumHandoffBytes else {
        throw OnnxError("independent policy handoff exceeds \(maximumHandoffBytes) bytes")
      }
      handoffBytes = sum.partialValue
    }
    let prefixOutputs = handoff + outputNames.filter { made.contains($0) && !handoffSet.contains($0) }
    let remainderOutputs = outputNames.filter { !made.contains($0) }
    guard !remainderOutputs.isEmpty else { return nil }
    let extractor = try Extractor(model)
    var prefix = try extractor.extract(inputs: inputNames.filter { !visionInputs.contains($0) }, outputs: prefixOutputs)
    var remainder = try extractor.extract(inputs: inputNames + handoff, outputs: remainderOutputs)
    trimUnusedInputs(&prefix)
    trimUnusedInputs(&remainder)
    // A candidate must actually leave vision-dependent work in the suffix.
    guard let suffix = remainder.graph,
      suffix.nodes.contains(where: { node in node.outputs.contains { (dependencies[$0] ?? 0) & 1 != 0 } })
    else { return nil }
    let shared = Set(suffix.initializers.map(\.key))
    var duplicatedBytes = 0
    for tensor in prefix.graph!.initializers where shared.contains(tensor.key) {
      let bytes = try initializerBytes(tensor)
      let sum = duplicatedBytes.addingReportingOverflow(bytes)
      guard !sum.overflow, sum.partialValue <= maximumDuplicatedInitializerBytes else {
        throw OnnxError("independent policy duplicates more than \(maximumDuplicatedInitializerBytes) initializer bytes")
      }
      duplicatedBytes = sum.partialValue
    }
    return Plan(prefix: prefix, remainder: remainder, handoff: handoff, handoffBytes: handoffBytes)
  }

  /// A queue Slice need not be published by the history session if only the
  /// remainder reads it. Move the unchanged node, never a learned operation,
  /// only when both the handoff and a fixed session-I/O estimate get smaller.
  private static func moveBoundarySlices(
    _ graph: Graph, prefixNodes: inout Set<Int>, initializers: Set<String>, valueInfo: [String: ValueInfo]
  ) {
    func boundary(_ prefix: Set<Int>) -> Set<String> {
      let made = Set(prefix.flatMap { graph.nodes[$0].outputs }.filter { !$0.isEmpty })
      let read = Set(graph.nodes.enumerated().filter { !prefix.contains($0.offset) }.flatMap { $0.element.inputs })
      return made.intersection(read)
    }
    func footprint(_ names: Set<String>) throws -> Int {
      try names.reduce(0) { total, name in
        guard let info = valueInfo[name] else { throw OnnxError("no fixed handoff shape") }
        let sum = total.addingReportingOverflow(try byteCount(info))
        guard !sum.overflow else { throw OnnxError("handoff size overflows") }
        return sum.partialValue
      }
    }
    for (index, node) in graph.nodes.enumerated() where prefixNodes.contains(index) {
      guard node.op == "Slice", node.domainName.isEmpty || node.domainName == "ai.onnx",
        (3...5).contains(node.inputs.count), node.outputs.count == 1,
        let data = node.inputs.first, let source = graph.inputs.first(where: { $0.key == data }),
        node.inputs.dropFirst().filter({ !$0.isEmpty }).allSatisfy(initializers.contains),
        !node.inputs[1].isEmpty, !node.inputs[2].isEmpty,
        let output = node.outputs.first, let result = valueInfo[output], source.elemType == result.elemType,
        graph.valueInfo.filter({ $0.key == data }).allSatisfy({
          $0.elemType == source.elemType && $0.shape?.dims.map(\.value) == source.shape?.dims.map(\.value)
        })
      else { continue }
      let remaining = prefixNodes.subtracting([index])
      guard !remaining.contains(where: { graph.nodes[$0].inputs.contains(output) }) else { continue }
      let before = boundary(prefixNodes), after = boundary(remaining)
      guard before.contains(output), let beforeBytes = try? footprint(before), let afterBytes = try? footprint(after), afterBytes < beforeBytes
      else { continue }
      let remainderReads = Set(graph.nodes.enumerated().filter { !prefixNodes.contains($0.offset) }.flatMap { $0.element.inputs })
      let newInputBytes: Int
      if remainderReads.contains(data) {
        newInputBytes = 0
      } else {
        guard let bytes = try? byteCount(source) else { continue }
        newInputBytes = bytes
      }
      // A handoff is an output from one session and an input to another. A new
      // source-input read costs its full declared footprint instead. These are
      // logical boundary bytes, not measured DMA, DRAM traffic or latency.
      let saved = (beforeBytes - afterBytes).multipliedReportingOverflow(by: 2)
      guard !saved.overflow, saved.partialValue > newInputBytes else { continue }
      prefixNodes = remaining
    }
  }

  private static func trimUnusedInputs(_ model: inout Model) {
    guard var graph = model.graph else { return }
    let read = Set(graph.nodes.flatMap(\.inputs) + graph.outputs.map(\.key))
    graph.inputs.removeAll { !read.contains($0.key) }
    model.graph = graph
  }

  /// Splitting a tied initializer can make two accelerator copies. Bound its
  /// declared tensor footprint as well as its stored raw bytes, without trusting
  /// a truncated or typed-field encoding to report a smaller allocation.
  private static func initializerBytes(_ tensor: Tensor) throws -> Int {
    guard let bytes = DataType.size(tensor.elementType) else {
      throw OnnxError("independent policy cannot size shared initializer \(tensor.key)")
    }
    var count = bytes
    for dim in tensor.dims {
      guard dim >= 0, let width = Int(exactly: dim) else {
        throw OnnxError("independent policy cannot size shared initializer \(tensor.key)")
      }
      let product = count.multipliedReportingOverflow(by: width)
      guard !product.overflow else { throw OnnxError("independent policy initializer size overflows for \(tensor.key)") }
      count = product.partialValue
    }
    return max(count, tensor.raw?.count ?? 0)
  }

  private static func byteCount(_ info: ValueInfo) throws -> Int {
    guard let bytes = DataType.size(info.elemType), let shape = info.shape else {
      throw OnnxError("independent policy records no fixed tensor type/shape for \(info.key)")
    }
    var count = bytes
    for dim in shape.dims {
      guard let value = dim.value, dim.param == nil, value > 0, let width = Int(exactly: value) else {
        throw OnnxError("independent policy records a dynamic shape for \(info.key)")
      }
      let product = count.multipliedReportingOverflow(by: width)
      guard !product.overflow else { throw OnnxError("independent policy tensor size overflows for \(info.key)") }
      count = product.partialValue
    }
    return count
  }

  private static let forbiddenOperations: Set<String> = [
    "If", "Loop", "Scan", "SequenceMap", "Dropout", "Bernoulli", "Multinomial",
    "RandomNormal", "RandomNormalLike", "RandomUniform", "RandomUniformLike",
  ]

  private static func validateNode(_ node: Node, functions: [LocalFunction]) throws {
    guard !node.op.isEmpty, !forbiddenOperations.contains(node.op),
      !node.attributes.contains(where: { $0.type == 0 || $0.type == 5 || $0.type == 10 })
    else { throw OnnxError("independent policy cannot prove dependencies of \(node.op)") }
    guard
      node.domainName.isEmpty || node.domainName == "ai.onnx"
        || functions.contains(where: { $0.name == node.op && $0.domain == node.domainName })
    else { throw OnnxError("independent policy has an opaque custom operator \(node.domainName)::\(node.op)") }
  }

  private static func validateFunctions(_ model: Model) throws {
    // Local functions retain their exact source bytes through Extractor. A
    // function that calls control flow, randomness or an opaque custom op is
    // rejected rather than assuming its body has ordinary data dependencies.
    for function in model.functions {
      for call in function.calls {
        try validateNode(Node(opType: call.opType, domain: call.domain), functions: model.functions)
      }
    }
  }
}

/// On-phone preparation for a generic independent-branch candidate. Device
/// compilation, numerical checks and performance admission belong to the backend.
public enum IndependentPreparation {
  public static func prepare(
    source: URL, into directory: URL, cacheKey: (String) -> String
  ) throws -> [CoreMLPreparation.Part] {
    let fm = FileManager.default
    let historyURL = directory.appendingPathComponent("history.onnx")
    let remainderURL = directory.appendingPathComponent("policy_remaining.onnx")
    guard !fm.fileExists(atPath: historyURL.path), !fm.fileExists(atPath: remainderURL.path) else {
      throw OnnxError("independent policy output files already exist")
    }
    let prepared = try CoreMLPreparation.prepare(source: source, into: directory, layout: .qnnSplit, cacheKey: cacheKey)
    guard prepared.parts.count == 2, let vision = prepared.parts.first(where: { $0.name == "vision" }),
      let policy = prepared.parts.first(where: { $0.name == "policy" })
    else { throw OnnxError("independent preparation requires a QNN vision/policy split") }
    let parts = try preparePolicy(policy.url, vision: vision, historyURL: historyURL, remainderURL: remainderURL, cacheKey: cacheKey)
    // All source mappings and ranges owned by preparePolicy are out of scope.
    try fm.removeItem(at: policy.url)
    return parts
  }

  private static func preparePolicy(
    _ policy: URL, vision: CoreMLPreparation.Part, historyURL: URL, remainderURL: URL, cacheKey: (String) -> String
  ) throws -> [CoreMLPreparation.Part] {
    let fm = FileManager.default
    let visionOutputs = Set(try OnnxMeta.read(contentsOf: vision.url).outputs.map(\.name))
    let data = try Data(contentsOf: policy, options: .alwaysMapped)
    return try data.withUnsafeBytes { bytes in
      let mapped = Source(bytes: bytes)
      let model = try Decode.model(mapped)
      let inputs = Set(model.graph?.inputs.map(\.key) ?? [])
      guard let plan = try IndependentBranches.splitPolicy(model, visionInputs: visionOutputs.intersection(inputs)) else {
        throw OnnxError("the model has no independent non-vision policy prefix")
      }
      var history = plan.prefix, remainder = plan.remainder
      history.props.append(Prop(raw: nil, key: "COREML_CACHE_KEY", value: cacheKey("history")))
      remainder.props.append(Prop(raw: nil, key: "COREML_CACHE_KEY", value: cacheKey("policy_remaining")))
      do {
        try PartWriter.write(Encode.model(history, mapped), mapped, to: historyURL, onWrite: { _ in })
        try PartWriter.write(Encode.model(remainder, mapped), mapped, to: remainderURL, onWrite: { _ in })
      } catch {
        try? fm.removeItem(at: historyURL)
        try? fm.removeItem(at: remainderURL)
        throw error
      }
      func weightBytes(_ model: Model) -> Int64 {
        model.graph!.initializers.reduce(0) { $0 + Int64($1.raw?.count ?? 0) }
      }
      return [
        vision,
        CoreMLPreparation.Part(name: "history", url: historyURL, weightBytes: weightBytes(history)),
        CoreMLPreparation.Part(name: "policy", url: remainderURL, weightBytes: weightBytes(remainder)),
      ]
    }
  }
}
