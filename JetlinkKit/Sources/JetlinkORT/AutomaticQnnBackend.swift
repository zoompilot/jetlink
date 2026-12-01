import Foundation
import JetlinkKit
import JetlinkONNX
import JetlinkRegistry
import JetlinkServer

/// Tries a model-derived independent-branch split while preparing offroad.
/// A candidate is never substituted during a frame or merely because it compiled.
public final class AutomaticQnnBackend: EngineBackend {
  static let format = 1
  static let frames = 128
  static let resets = [64]
  typealias Probe = @Sendable (any Engine, ModelSpec) throws -> EngineAdmission.Capture

  public let name = "ort"
  public let suffix = ".ortcache"
  public var runtimeVersion: String { baseline.runtimeVersion }
  private let baseline: any EngineBackend
  private let candidate: any EngineBackend
  private let reference: any EngineBackend
  private let pinned: (any EngineBackend)?
  private let preparer: any ModelPreparer
  private let chip: String
  private let identity: String?
  private let runtimeBank: String?
  private let device: String
  private let probe: Probe
  private let log = ServerLog(category: "ort-auto")

  public init(
    preparer: any ModelPreparer, keepAlive: Bool = true, keepCPUWarm: Bool = true,
    chip: String? = nil, qnn: QnnPolicy = .init(), causalBundle: URL? = nil, deviceIdentity: String? = nil,
    runtimeBankIdentity: String? = nil
  ) {
    let strict = QnnPolicy(
      sharedIO: qnn.sharedIO, strict: true, disableAdvancedActivationFusion: qnn.disableAdvancedActivationFusion,
      libraryDirectory: qnn.libraryDirectory, runtimeIdentity: qnn.runtimeIdentity)
    let normal = OrtBackend(
      profile: .htpWhole, preparer: preparer, keepAlive: keepAlive, keepCPUWarm: keepCPUWarm, chip: chip, qnn: strict)
    self.baseline = normal
    self.candidate = IndependentQnnBackend(options: normal, preparer: preparer)
    self.reference = OrtBackend(
      profile: .cpu, preparer: PlainReferencePreparer(base: preparer), keepAlive: false, keepCPUWarm: false, chip: chip)
    self.pinned = causalBundle.flatMap { bundle -> OrtBackend? in
      guard FileManager.default.fileExists(atPath: bundle.appending(path: "manifest.json").path) else { return nil }
      return OrtBackend(
        profile: .htpParallel, preparer: preparer, keepAlive: keepAlive, keepCPUWarm: keepCPUWarm,
        chip: chip, qnn: strict, causalBundle: bundle)
    }
    self.preparer = preparer
    self.chip = HostChip.resolve(chip)
    self.identity = deviceIdentity
    self.runtimeBank = runtimeBankIdentity ?? qnn.runtimeIdentity
    self.device = sanitize(
      "htp-auto-v1-\(HostChip.resolve(chip))\(strict.cacheSuffix)-fw\(deviceIdentity.map { String($0.prefix(12)) } ?? "unknown")-bank\((runtimeBankIdentity ?? qnn.runtimeIdentity).map { String($0.prefix(12)) } ?? "unknown")-keepalive\(keepAlive ? 1 : 0)-cpuwarm\(keepCPUWarm ? 1 : 0)"
    )
    self.probe = { try EngineAdmission.capture(engine: $0, spec: $1, frames: Self.frames, resetAt: Self.resets) }
  }

  /// Injected staged backends make admission and publication testable without QNN.
  init(
    preparer: any ModelPreparer, baseline: any EngineBackend, candidate: any EngineBackend,
    reference: any EngineBackend, pinned: (any EngineBackend)? = nil, device: String = "htp-auto-test",
    deviceIdentity: String? = nil, runtimeBankIdentity: String = String(repeating: "a", count: 64), probe: @escaping Probe
  ) {
    self.preparer = preparer
    self.baseline = baseline
    self.candidate = candidate
    self.reference = reference
    self.pinned = pinned
    self.chip = "test"
    self.identity = deviceIdentity
    self.runtimeBank = runtimeBankIdentity
    self.device = device
    self.probe = probe
  }

  public func deviceTag() -> String { device }

  public func storageNeed(modelBytes: Int64) -> StorageNeed? {
    guard modelBytes >= 0, modelBytes <= Int64.max / 16 else { return nil }
    // At most one resident engine; three staged representations may coexist on disk.
    return StorageNeed(model: modelBytes, prepared: modelBytes * 4, buildScratch: modelBytes * 2, neuralEngine: 0, headroom: 512_000_000)
  }

  public func isStale(artifactMeta meta: [String: Any]) -> Bool {
    guard meta["automatic_chip"] as? String == chip else { return false }
    return (meta["automatic_format"] as? NSNumber)?.intValue != Self.format
      || meta["automatic_tag"] as? String != tag()
      || meta["device_identity"] as? String != identity
      || meta["runtime_bank_identity"] as? String != runtimeBank
  }

  public func deriveSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    try preparer.readSpec(model: model, sha256: sha256, nbytes: nbytes, frameSkip: frameSkip)
  }

  public func build(model: URL, artifact: URL, report: @escaping ProgressFn, metaExtra: [String: Any]) throws {
    if let identity, !CacheLayout.isSHA256(identity) { throw HostError.invalid("device identity must be a SHA-256 digest") }
    guard let runtimeBank, CacheLayout.isSHA256(runtimeBank) else {
      throw HostError.invalid("automatic QNN preparation needs the actual runtime library bank SHA-256")
    }
    let (source, bytes) = try Registry.hashFile(model)
    let supplied = try (metaExtra["spec"] as? [String: Any]).map(ModelSpec.from)
    if let supplied, supplied.sha256 != source || supplied.nbytes != bytes {
      throw HostError.invalid("automatic preparation source differs from its model spec")
    }
    let spec = try deriveSpec(
      model: model, sha256: source, nbytes: bytes, frameSkip: supplied?.frameSkip ?? ModelConstants.defaultFrameSkip)
    guard spec.sha256 == source, spec.nbytes == bytes, spec.frameSkip > 0 else {
      throw HostError.invalid("automatic preparation received an inconsistent model spec")
    }
    let started = Date()
    // EngineHost's computed spec is the only external metadata needed here.
    // Reserved route/admission facts cannot be overwritten by caller metadata.
    try Artifact.build(artifact, metaExtra: ["spec": spec.dictionary()], report: report) { staged in
      let fm = FileManager.default
      try fm.createDirectory(at: staged, withIntermediateDirectories: true)
      let selected = staged.appending(path: "engine.ortcache")
      let chosen = staged.appending(path: "chosen.ortcache")
      let selection: Selection
      var rejectedPinned: String?
      if source == CausalPrefillBundle.sourceSHA, let pinned {
        do {
          try pinned.build(model: model, artifact: chosen, report: report, metaExtra: ["spec": spec.dictionary()])
          selection = Selection(
            route: .causal, artifact: chosen,
            decision: ["status": "pinned-contract", "reason": "existing exact CTV3 causal bundle; not a new automatic qualification"])
        } catch {
          if (error as? any FatalEngineError)?.isFatal == true { throw error }
          rejectedPinned = String(describing: error)
          try? fm.removeItem(at: chosen)
          try? fm.removeItem(at: Artifact.sidecarURL(chosen))
          selection = try prepareAutomatic(model: model, directory: staged, spec: spec, report: report)
        }
      } else {
        selection = try prepareAutomatic(model: model, directory: staged, spec: spec, report: report)
      }
      let route = selection.route
      var decision = selection.decision
      if let rejectedPinned { decision["pinned_rejected_reason"] = rejectedPinned }
      try fm.moveItem(at: selection.artifact, to: selected)
      try fm.moveItem(at: Artifact.sidecarURL(selection.artifact), to: Artifact.sidecarURL(selected))
      let inventory = try Self.inventory(selected)
      let selectedMeta = Self.stableMetadata(Artifact.sidecar(selected))
      guard !selectedMeta.isEmpty else { throw ArtifactInvalid("selected automatic engine has no metadata") }
      log.info("automatic route \(route.rawValue): \(decision["reason"] ?? decision["status"] ?? "")")
      var meta = Artifact.meta(self, runtimeKey: "onnxruntime", model: model, started: started)
      meta["prepare"] = Self.format
      meta["automatic_format"] = Self.format
      meta["automatic_tag"] = tag()
      meta["automatic_chip"] = chip
      meta["device_identity"] = identity ?? NSNull()
      meta["runtime_bank_identity"] = runtimeBank
      meta["source_sha256"] = source
      meta["source_nbytes"] = bytes
      meta["automatic_route"] = route.rawValue
      meta["admission"] = decision
      meta["selected_metadata"] = selectedMeta
      meta["selected_files"] = inventory
      meta["artifact_bytes"] = Files.size(of: staged)
      return meta
    }
  }

  private enum Route: String { case causal = "causal-prefill-v1", independent = "independent-branches-v1", normal = "htp-whole" }
  private struct Selection {
    let route: Route
    let artifact: URL
    let decision: [String: Any]
  }

  private func prepareAutomatic(model: URL, directory: URL, spec: ModelSpec, report: @escaping ProgressFn) throws -> Selection {
    let fm = FileManager.default
    let proposed = directory.appending(path: "candidate.ortcache")
    let ordinary = directory.appending(path: "normal.ortcache")
    let original = directory.appending(path: "reference.ortcache")
    // Only the chosen artifact survives. All paths are fixed children of this
    // invocation's unpublished staging directory, never an existing cache.
    defer {
      for path in [proposed, ordinary, original] {
        try? fm.removeItem(at: path)
        try? fm.removeItem(at: Artifact.sidecarURL(path))
      }
    }
    func buildNormal() throws {
      try baseline.build(model: model, artifact: ordinary, report: report, metaExtra: ["spec": spec.dictionary()])
    }
    func choose(_ route: Route, _ path: URL, _ decision: [String: Any]) throws -> Selection {
      let keep = directory.appending(path: "chosen.ortcache")
      try fm.moveItem(at: path, to: keep)
      try fm.moveItem(at: Artifact.sidecarURL(path), to: Artifact.sidecarURL(keep))
      return Selection(route: route, artifact: keep, decision: decision)
    }
    report("admit", 0, "looking for independent image and history work")
    do {
      try candidate.build(model: model, artifact: proposed, report: report, metaExtra: ["spec": spec.dictionary()])
    } catch {
      if (error as? any FatalEngineError)?.isFatal == true { throw error }
      try buildNormal()
      return try choose(.normal, ordinary, ["status": "not-evaluated", "reason": "parallel preparation unavailable: \(error)"])
    }
    try buildNormal()
    let cpu: EngineAdmission.Capture
    do {
      report("admit", 0.1, "checking the original-equivalent CPU reference")
      try reference.build(model: model, artifact: original, report: report, metaExtra: ["spec": spec.dictionary()])
      cpu = try capture(reference, artifact: original, spec: spec, report: report)
    } catch {
      if (error as? any FatalEngineError)?.isFatal == true { throw error }
      return try choose(.normal, ordinary, ["status": "not-evaluated", "reason": "reference unavailable: \(error)"])
    }
    let baseA = try capture(baseline, artifact: ordinary, spec: spec, report: report)
    guard parity(baseA, cpu).passed else {
      throw HostError.failed("ordinary NPU engine failed the original-reference accuracy gates; no automatic engine was published")
    }
    var tested: [String: Any] = ["frames": Self.frames, "reset_before": Self.resets, "baseline_parity_passed": true]
    let candidateB: EngineAdmission.Capture
    let candidateC: EngineAdmission.Capture
    do {
      report("admit", 0.4, "checking the parallel candidate and timing A/B/B/A")
      candidateB = try capture(candidate, artifact: proposed, spec: spec, report: report)
      guard parity(candidateB, cpu).passed else { throw HostError.failed("parallel output or recurrent state differs from the original reference") }
      candidateC = try capture(candidate, artifact: proposed, spec: spec, report: report)
      guard parity(candidateC, cpu).passed else { throw HostError.failed("reloaded parallel output differs from the original reference") }
    } catch {
      if (error as? any FatalEngineError)?.isFatal == true { throw error }
      tested["status"] = "rejected"
      tested["reason"] = "parallel qualification failed: \(error)"
      return try choose(.normal, ordinary, tested)
    }
    let baseD = try capture(baseline, artifact: ordinary, spec: spec, report: report)
    guard parity(baseD, cpu).passed else {
      throw HostError.failed("reloaded ordinary engine failed the original-reference accuracy gates; no automatic engine was published")
    }
    let baseTimes = baseA.totalNanoseconds + baseD.totalNanoseconds
    let candidateTimes = candidateB.totalNanoseconds + candidateC.totalNanoseconds
    let faster = Self.isWorthwhile(candidate: candidateTimes, baseline: baseTimes)
    tested["candidate_parity_passed"] = true
    tested["baseline"] = Self.statistics(baseTimes)
    tested["candidate"] = Self.statistics(candidateTimes)
    tested["status"] = faster ? "accepted" : "rejected"
    tested["reason"] =
      faster ? "passed original-reference/reset/reload gates and the sampled timing margin" : "parallel sample did not improve mean by 10% and P99 by 5%"
    tested["sustained_device_qualified"] = false
    return try choose(faster ? .independent : .normal, faster ? proposed : ordinary, tested)
  }

  private func capture(_ backend: any EngineBackend, artifact: URL, spec: ModelSpec, report: @escaping ProgressFn) throws -> EngineAdmission.Capture {
    let engine = try backend.load(artifact: artifact, report: report)
    defer { engine.close() }
    let result = try probe(engine, spec)
    guard result.outputs.count == Self.frames, result.outputs.allSatisfy({ $0.count == spec.outputCount && $0.allSatisfy(\.isFinite) }),
      result.runNanoseconds.count == Self.frames, result.totalNanoseconds.count == Self.frames,
      result.runNanoseconds.allSatisfy({ $0 > 0 }), result.totalNanoseconds.allSatisfy({ $0 > 0 })
    else { throw HostError.failed("incomplete automatic admission capture") }
    let expectedSlices = spec.outputSlices.map { ($0.name, $0.range(in: spec.outputCount)) }
    guard result.slices.count == expectedSlices.count,
      zip(result.slices, expectedSlices).allSatisfy({ actual, expected in actual.name == expected.0 && actual.range == expected.1 })
    else { throw HostError.failed("automatic admission capture has different output slices") }
    return result
  }

  private func parity(_ candidate: EngineAdmission.Capture, _ reference: EngineAdmission.Capture) -> OutputParity.Result {
    OutputParity.compare(candidate: candidate.outputs, reference: reference.outputs, slices: reference.slices)
  }

  static func isWorthwhile(candidate: [UInt64], baseline: [UInt64]) -> Bool {
    guard candidate.count == frames * 2, baseline.count == candidate.count,
      candidate.allSatisfy({ $0 > 0 }), baseline.allSatisfy({ $0 > 0 })
    else { return false }
    let a = statistics(candidate), b = statistics(baseline)
    return a["mean_ms"]! <= b["mean_ms"]! * 0.90 && a["p99_ms"]! <= b["p99_ms"]! * 0.95
  }

  private static func statistics(_ values: [UInt64]) -> [String: Double] {
    guard !values.isEmpty else { return [:] }
    let ordered = values.sorted()
    return [
      "mean_ms": values.reduce(0.0) { $0 + Double($1) } / Double(values.count) / 1e6,
      "p99_ms": Double(ordered[Int(ceil(Double(ordered.count) * 0.99)) - 1]) / 1e6,
    ]
  }

  public func load(artifact: URL, report: @escaping ProgressFn) throws -> any Engine {
    let meta = Artifact.sidecar(artifact)
    guard (meta["automatic_format"] as? NSNumber)?.intValue == Self.format,
      meta["automatic_tag"] as? String == tag(), meta["device_identity"] as? String == identity,
      let runtimeBank, CacheLayout.isSHA256(runtimeBank), meta["runtime_bank_identity"] as? String == runtimeBank,
      let source = meta["source_sha256"] as? String, CacheLayout.isSHA256(source),
      let rawSpec = meta["spec"] as? [String: Any], let spec = try? ModelSpec.from(rawSpec), spec.sha256 == source,
      (meta["source_nbytes"] as? NSNumber)?.int64Value == spec.nbytes,
      let route = (meta["automatic_route"] as? String).flatMap(Route.init(rawValue:)),
      let expected = meta["selected_files"] as? [String: String],
      let stable = meta["selected_metadata"] as? [String: Any]
    else { throw ArtifactInvalid("automatic artifact source, route, runtime or device identity differs") }
    let selected = artifact.appending(path: "engine.ortcache")
    do {
      guard try Self.inventory(selected) == expected,
        try Self.metadataData(Self.stableMetadata(Artifact.sidecar(selected))) == Self.metadataData(stable)
      else { throw ArtifactInvalid("automatic selected engine or provider metadata differs") }
    } catch let error as ArtifactInvalid {
      throw error
    } catch {
      throw ArtifactInvalid("automatic selected engine could not be verified: \(error)")
    }
    let backend: any EngineBackend
    switch route {
    case .causal:
      guard source == CausalPrefillBundle.sourceSHA, let pinned else { throw ArtifactInvalid("causal automatic route has no matching CTV3 contract") }
      backend = pinned
    case .independent:
      guard let admission = meta["admission"] as? [String: Any], admission["status"] as? String == "accepted",
        admission["baseline_parity_passed"] as? Bool == true, admission["candidate_parity_passed"] as? Bool == true
      else { throw ArtifactInvalid("parallel automatic artifact has no passing admission") }
      backend = candidate
    case .normal: backend = baseline
    }
    return try backend.load(artifact: selected, report: report)
  }

  private static func stableMetadata(_ meta: [String: Any]) -> [String: Any] {
    meta.filter { $0.key != "load_seconds" }
  }

  private static func metadataData(_ meta: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys, .withoutEscapingSlashes])
  }

  private static func inventory(_ root: URL) throws -> [String: String] {
    let fm = FileManager.default
    let properties = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard properties.isDirectory == true, properties.isSymbolicLink != true else {
      throw ArtifactInvalid("automatic selected engine is not an ordinary directory")
    }
    guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
      throw ArtifactInvalid("automatic selected engine is missing")
    }
    var files: [String: String] = [:]
    let prefix = root.standardizedFileURL.path + "/"
    for case let file as URL in walker {
      let entry = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard entry.isSymbolicLink != true else { throw ArtifactInvalid("automatic selected engine contains a symbolic link") }
      guard entry.isRegularFile == true else { continue }
      let absolute = file.standardizedFileURL.path
      guard absolute.hasPrefix(prefix), files.count < 4096 else { throw ArtifactInvalid("automatic selected engine file inventory is invalid") }
      let relative = String(absolute.dropFirst(prefix.count))
      guard !relative.isEmpty else { throw ArtifactInvalid("automatic selected engine file inventory is invalid") }
      files[relative] = try Registry.hashFile(file).0
    }
    guard !files.isEmpty else { throw ArtifactInvalid("automatic selected engine has no files") }
    return files
  }

}

/// The generic split has a source-derived contract, rather than a model whitelist.
private final class IndependentQnnBackend: EngineBackend {
  let name = "ort"
  let suffix = ".ortcache"
  var runtimeVersion: String { options.runtimeVersion }
  private let options: OrtBackend
  private let preparer: any ModelPreparer
  init(options: OrtBackend, preparer: any ModelPreparer) { self.options = options; self.preparer = preparer }
  func deviceTag() -> String { "independent-branches-v1-\(options.deviceTag())" }
  func deriveSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    try preparer.readSpec(model: model, sha256: sha256, nbytes: nbytes, frameSkip: frameSkip)
  }
  func build(model: URL, artifact: URL, report: @escaping ProgressFn, metaExtra: [String: Any]) throws {
    try options.qnn.validate()
    let started = Date()
    try Artifact.build(artifact, metaExtra: metaExtra, report: report) { staged in
      try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
      let parts = try IndependentPreparation.prepare(source: model, into: staged, cacheKey: { "independent-v1-\($0)" })
      guard parts.map(\.name) == ["vision", "history", "policy"] else { throw HostError.invalid("unexpected independent-branch plan") }
      var manifest: [[String: Any]] = []
      for part in parts {
        let unit: OrtUnit = part.name == "vision" ? .htp : .qnnGPU
        let file =
          unit == .htp
          ? try options.compileContext(part.name, file: part.url.lastPathComponent, in: staged, took: 0, report: report) : part.url.lastPathComponent
        manifest.append(unit.entry(model: file, session: part.name))
      }
      try OrtArtifact.writeManifest(manifest, in: staged)
      let engine = try engine(staged, manifest)
      defer { engine.close() }
      try engine.run()
      var meta = Artifact.meta(self, runtimeKey: "onnxruntime", model: model, started: started)
      meta["prepare"] = 1
      meta["sessions"] = manifest
      meta["providers"] = engine.providers
      return meta
    }
  }
  private func engine(_ artifact: URL, _ manifest: [[String: Any]]) throws -> OrtEngine {
    let plans = manifest.map { entry -> SessionPlan in
      let unit = OrtUnit(entry: entry)!
      let plan = options.plan(unit, model: artifact.appending(path: entry["model"] as! String), cache: nil)
      return SessionPlan(
        model: plan.model, provider: plan.provider, options: plan.options, config: options.qnn.sessionConfig,
        threads: plan.threads, label: plan.label, usesGPU: plan.usesGPU, usesNeuralEngine: plan.usesNeuralEngine)
    }
    return try OrtEngine(
      plans: plans, device: deviceTag(), keepAlive: options.keepAlive, keepCPUWarm: options.keepCPUWarm,
      dataflow: true, accelerator: "NPU + GPU")
  }
  func load(artifact: URL, report: @escaping ProgressFn) throws -> any Engine {
    let (manifest, _) = try OrtArtifact.open(artifact, version: 1)
    guard manifest.count == 3, manifest.compactMap(OrtUnit.init(entry:)) == [.htp, .qnnGPU, .qnnGPU],
      ["vision.onnx", "vision_ctx.onnx"].contains(manifest[0]["model"] as? String ?? ""),
      manifest[1]["model"] as? String == "history.onnx", manifest[2]["model"] as? String == "policy_remaining.onnx"
    else { throw ArtifactInvalid("independent-branch session contract differs") }
    return try engine(artifact, manifest)
  }
}

private struct PlainReferencePreparer: ModelPreparer {
  let base: any ModelPreparer
  func readSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    try base.readSpec(model: model, sha256: sha256, nbytes: nbytes, frameSkip: frameSkip)
  }
  func prepare(
    model: URL, into directory: URL, layout: CoreMLPreparation.Layout, policyOnNeuralEngine: Bool,
    visionWeightLimit: Int64?, cacheKey: @escaping (String) -> String
  ) throws -> PreparedModel {
    let report = try CoreMLPreparation.prepare(source: model, into: directory, layout: .plain, cacheKey: cacheKey)
    return PreparedModel(
      parts: report.parts.map { .init(name: $0.name, file: $0.url.lastPathComponent, weightBytes: $0.weightBytes) },
      summary: "original-equivalent CPU reference; no accelerator normalization or attention rewrite")
  }
}
