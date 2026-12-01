import Foundation
import JetlinkKit
import JetlinkONNX
import JetlinkRegistry
/// Tries a model-derived independent-branch split while preparing offroad.
/// A candidate is never substituted during a frame or merely because it compiled.
import JetlinkServer

/// The generic split has a source-derived contract, rather than a model whitelist.

public final class AutomaticQnnBackend: EngineBackend {
  static let format = 5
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
  private let compatibility: (any EngineBackend)?
  private let compatibilityIdentity: String?
  private let preparer: any ModelPreparer
  private let chip: String
  private let identity: String?
  private let runtimeBank: String?
  private let device: String
  private let probe: Probe?
  private let log = ServerLog(category: "ort-auto")

  public init(
    preparer: any ModelPreparer, keepAlive: Bool = true, keepCPUWarm: Bool = true,
    chip: String? = nil, qnn: QnnPolicy = .init(), causalBundle: URL? = nil, deviceIdentity: String? = nil,
    runtimeBankIdentity: String? = nil, fallback: (any EngineBackend)? = nil
  ) {
    let strict = QnnPolicy(
      sharedIO: qnn.sharedIO, strict: true, disableAdvancedActivationFusion: qnn.disableAdvancedActivationFusion,
      libraryDirectory: qnn.libraryDirectory, runtimeIdentity: qnn.runtimeIdentity)
    let normal = OrtBackend(
      profile: .htpWhole, preparer: preparer, keepAlive: keepAlive, keepCPUWarm: keepCPUWarm, chip: chip, qnn: strict)
    self.baseline = normal
    self.compatibility = fallback
    self.compatibilityIdentity = fallback.map(Self.backendIdentity)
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
    let fallbackHint = fallback.map { "-compat" + Self.identityHint(Self.backendIdentity($0)) } ?? ""
    self.device = sanitize(
      "htp-auto-v5-\(HostChip.resolve(chip))\(strict.cacheSuffix)-fw\(deviceIdentity.map { String($0.prefix(12)) } ?? "unknown")-bank\((runtimeBankIdentity ?? qnn.runtimeIdentity).map { String($0.prefix(12)) } ?? "unknown")-keepalive\(keepAlive ? 1 : 0)-cpuwarm\(keepCPUWarm ? 1 : 0)\(fallbackHint)"
    )
    self.probe = nil
  }

  /// Injected staged backends make admission and publication testable without QNN.
  init(
    preparer: any ModelPreparer, baseline: any EngineBackend, candidate: any EngineBackend,
    reference: any EngineBackend, pinned: (any EngineBackend)? = nil, device: String = "htp-auto-test",
    deviceIdentity: String? = nil, runtimeBankIdentity: String = String(repeating: "a", count: 64),
    fallback: (any EngineBackend)? = nil, probe: @escaping Probe
  ) {
    self.preparer = preparer
    self.baseline = baseline
    self.candidate = candidate
    self.reference = reference
    self.pinned = pinned
    self.compatibility = fallback
    self.compatibilityIdentity = fallback.map(Self.backendIdentity)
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
      || meta["fallback_backend_identity"] as? String != compatibilityIdentity
  }

  public func deriveSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    try preparer.readSpec(model: model, sha256: sha256, nbytes: nbytes, frameSkip: frameSkip)
  }

  public func build(model: URL, artifact: URL, report: @escaping ProgressFn, metaExtra: [String: Any]) throws {
    try Task.checkCancellation()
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
      let chosen = staged.appending(path: "chosen.ortcache")
      let context = PreparationContext()
      var pendingSelection: Selection?
      var rejectedPinned: String?
      do {
        if source == CausalPrefillBundle.sourceSHA, let pinned {
          do {
            try pinned.build(model: model, artifact: chosen, report: report, metaExtra: ["spec": spec.dictionary()])
            pendingSelection = Selection(
              route: .causal, artifact: chosen,
              decision: ["status": "pinned-contract", "reason": "existing exact CTV3 causal bundle; not a new automatic qualification"])
          } catch {
            if Self.mustPropagate(error) { throw error }
            rejectedPinned = Self.bounded(String(describing: error))
            recordRefusal("pinned preparation", error: error, context: context)
            try? fm.removeItem(at: chosen)
            try? fm.removeItem(at: Artifact.sidecarURL(chosen))
            pendingSelection = try prepareAutomatic(model: model, directory: staged, spec: spec, context: context, report: report)
          }
        } else {
          pendingSelection = try prepareAutomatic(model: model, directory: staged, spec: spec, context: context, report: report)
        }
      } catch {
        if Self.mustPropagate(error) { throw error }
        recordRefusal("NPU selection", error: error, context: context)
        guard compatibility != nil, !context.compatibilityAttempted else { throw error }
        pendingSelection = try prepareCompatibility(model: model, directory: staged, spec: spec, context: context, reason: error, report: report)
      }
      guard let selection = pendingSelection else { throw HostError.failed("automatic preparation selected no engine") }
      let route = selection.route
      let selectedPath = try selectedPath(for: route)
      let selected = staged.appending(path: selectedPath)
      var decision = selection.decision
      decision["diagnostics"] = context.diagnostics
      if let rejectedPinned { decision["pinned_rejected_reason"] = rejectedPinned }
      if selection.artifact.standardizedFileURL != selected.standardizedFileURL {
        try fm.moveItem(at: selection.artifact, to: selected)
        try fm.moveItem(at: Artifact.sidecarURL(selection.artifact), to: Artifact.sidecarURL(selected))
      }
      let inventory = try Self.inventory(selected, mutableGPUCache: route == .compatibility)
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
      meta["fallback_backend_identity"] = compatibilityIdentity ?? NSNull()
      meta["selected_backend_tag"] = try selectedBackend(for: route, source: source).tag()
      meta["selected_path"] = selectedPath
      meta["source_sha256"] = source
      meta["source_nbytes"] = bytes
      meta["automatic_route"] = route.rawValue
      meta["admission"] = decision
      meta["selected_metadata"] = selectedMeta
      meta["selected_files"] = inventory
      meta["artifact_bytes"] = Files.size(of: staged)
      try Task.checkCancellation()
      return meta
    }
  }

  private enum Route: String {
    case causal = "causal-prefill-v1", independent = "independent-branches-v1", normal = "htp-whole", compatibility = "compatibility"
  }
  private final class PreparationContext {
    var reference: EngineAdmission.Capture?
    var referenceUnavailable = false
    var compatibilityAttempted = false
    var diagnostics: [String: String] = [:]
  }
  private struct Selection {
    let route: Route
    let artifact: URL
    let decision: [String: Any]
  }

  private func prepareAutomatic(
    model: URL, directory: URL, spec: ModelSpec, context: PreparationContext, report: @escaping ProgressFn
  ) throws -> Selection {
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
    var proposalAvailable = true
    do {
      try candidate.build(model: model, artifact: proposed, report: report, metaExtra: ["spec": spec.dictionary()])
    } catch {
      if Self.mustPropagate(error) { throw error }
      recordRefusal("parallel preparation", error: error, context: context)
      proposalAvailable = false
    }
    var ordinaryFailure: (any Error)?
    do { try buildNormal() } catch {
      if Self.mustPropagate(error) { throw error }
      ordinaryFailure = error
      recordRefusal("NPU preparation", error: error, context: context)
    }
    let cpu: EngineAdmission.Capture
    do {
      report("admit", 0.1, "checking the original-equivalent CPU reference")
      try reference.build(model: model, artifact: original, report: report, metaExtra: ["spec": spec.dictionary()])
      cpu = try capture(reference, artifact: original, spec: spec, phase: "CPU reference", report: report)
      context.reference = cpu
    } catch {
      if Self.mustPropagate(error) { throw error }
      context.referenceUnavailable = true
      recordRefusal("CPU reference", error: error, context: context)
      throw HostError.failed("custom NPU qualification needs the original CPU reference: \(Self.bounded(String(describing: error)))")
    }
    var measuredA: EngineAdmission.Capture?
    if ordinaryFailure == nil {
      do {
        let measured = try capture(baseline, artifact: ordinary, spec: spec, phase: "NPU A", report: report)
        if parity(measured, cpu, phase: "NPU A", context: context).passed {
          measuredA = measured
        } else {
          ordinaryFailure = HostError.failed(
            "ordinary NPU engine failed the original-reference accuracy gates: \(context.diagnostics["NPU A"] ?? "")")
        }
      } catch {
        if Self.mustPropagate(error) { throw error }
        ordinaryFailure = error
      }
    }
    if let ordinaryFailure {
      recordRefusal("NPU selection", error: ordinaryFailure, context: context)
      guard proposalAvailable, compatibility != nil else { throw ordinaryFailure }
      // The unfit whole-NPU graph and CPU representation are no longer needed.
      // Keep only the CPU outputs and the still-unqualified split while the
      // exact stock route is converted, with at most one live engine.
      for path in [ordinary, original] {
        try? fm.removeItem(at: path)
        try? fm.removeItem(at: Artifact.sidecarURL(path))
      }
      let selection = try prepareCompatibility(
        model: model, directory: directory, spec: spec, context: context, reason: ordinaryFailure,
        proposed: proposed, report: report)
      if selection.route == .independent {
        try fm.removeItem(at: directory.appending(path: "compatibility"))
        return try choose(.independent, proposed, selection.decision)
      }
      return selection
    }
    guard let baseA = measuredA else { throw HostError.failed("ordinary NPU comparison produced no capture") }
    var tested: [String: Any] = [
      "frames": Self.frames, "reset_before": Self.resets, "baseline_parity_passed": true, "comparator_kind": "htp-whole",
    ]
    guard proposalAvailable else {
      let reloaded = try capture(baseline, artifact: ordinary, spec: spec, phase: "NPU reload", report: report)
      guard parity(reloaded, cpu, phase: "NPU reload", context: context).passed else {
        throw HostError.failed("reloaded ordinary engine failed the original-reference accuracy gates: \(context.diagnostics["NPU reload"] ?? "")")
      }
      tested["status"] = "rejected"
      tested["reason"] = "parallel preparation unavailable; ordinary NPU passed original-reference/reset/reload gates"
      tested["sustained_device_qualified"] = false
      return try choose(.normal, ordinary, tested)
    }
    let candidateB: EngineAdmission.Capture
    let candidateC: EngineAdmission.Capture
    do {
      report("admit", 0.4, "checking the parallel candidate and timing A/B/B/A")
      candidateB = try capture(candidate, artifact: proposed, spec: spec, phase: "parallel B", report: report)
      guard parity(candidateB, cpu, phase: "parallel B", context: context).passed else {
        throw HostError.failed("parallel driving outputs failed the original-reference/reset gates: \(context.diagnostics["parallel B"] ?? "")")
      }
      candidateC = try capture(candidate, artifact: proposed, spec: spec, phase: "parallel C reload", report: report)
      guard parity(candidateC, cpu, phase: "parallel C reload", context: context).passed else {
        throw HostError.failed("reloaded parallel driving outputs failed the original-reference/reset gates: \(context.diagnostics["parallel C reload"] ?? "")")
      }
    } catch {
      if Self.mustPropagate(error) { throw error }
      recordRefusal("parallel qualification", error: error, context: context)
      let reloaded = try capture(baseline, artifact: ordinary, spec: spec, phase: "NPU reload", report: report)
      guard parity(reloaded, cpu, phase: "NPU reload", context: context).passed else {
        throw HostError.failed("reloaded ordinary engine failed the original-reference accuracy gates: \(context.diagnostics["NPU reload"] ?? "")")
      }
      tested["status"] = "rejected"
      tested["reason"] = "parallel qualification failed: \(Self.bounded(String(describing: error)))"
      return try choose(.normal, ordinary, tested)
    }
    let baseD = try capture(baseline, artifact: ordinary, spec: spec, phase: "NPU D reload", report: report)
    guard parity(baseD, cpu, phase: "NPU D reload", context: context).passed else {
      throw HostError.failed(
        "reloaded ordinary engine failed the original-reference accuracy gates: \(context.diagnostics["NPU D reload"] ?? ""); no automatic engine was published"
      )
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

  private func prepareCompatibility(
    model: URL, directory: URL, spec: ModelSpec, context: PreparationContext, reason: any Error, proposed: URL? = nil, report: @escaping ProgressFn
  ) throws -> Selection {
    guard let compatibility else { throw reason }
    context.compatibilityAttempted = true
    let fm = FileManager.default
    let folder = directory.appending(path: "compatibility")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    // The basename is part of LiteRT's GPU cache key. Build, probe and load the
    // same name; only the outer staging directory moves at publication.
    let path = directory.appending(path: try selectedPath(for: .compatibility))
    let original = folder.appending(path: "reference.ortcache")
    defer {
      try? fm.removeItem(at: original)
      try? fm.removeItem(at: Artifact.sidecarURL(original))
    }
    if context.reference == nil, !context.referenceUnavailable {
      do {
        try reference.build(model: model, artifact: original, report: report, metaExtra: ["spec": spec.dictionary()])
        context.reference = try capture(reference, artifact: original, spec: spec, phase: "CPU reference", report: report)
      } catch {
        if Self.mustPropagate(error) { throw error }
        context.referenceUnavailable = true
        recordRefusal("CPU reference", error: error, context: context)
      }
      // Do not retain the CPU representation while converting the stock route.
      try? fm.removeItem(at: original)
      try? fm.removeItem(at: Artifact.sidecarURL(original))
    }
    report("admit", 0, "preparing the normal compatibility engine")
    do {
      try compatibility.build(model: model, artifact: path, report: report, metaExtra: ["spec": spec.dictionary()])
    } catch {
      if Self.mustPropagate(error) { throw error }
      recordRefusal("normal compatibility preparation", error: error, context: context)
      throw HostError.failed(
        "normal compatibility preparation failed: \(Self.bounded(String(describing: error))); preceding NPU refusal: \(Self.bounded(String(describing: reason)))"
      )
    }
    var decision: [String: Any] = [
      "status": "stock-fallback", "reason": "normal compatibility engine after: \(Self.bounded(String(describing: reason)))",
      "reference_evaluated": false, "custom_qualification": false, "sustained_device_qualified": false,
      "frames": Self.frames, "reset_before": Self.resets,
    ]
    do {
      let result = try capture(compatibility, artifact: path, spec: spec, phase: "normal compatibility GPU", report: report)
      decision["finite_probe_passed"] = true
      if let cpu = context.reference {
        let comparison = parity(result, cpu, phase: "normal compatibility GPU", context: context)
        decision["reference_evaluated"] = true
        decision["reference_parity_passed"] = comparison.passed
        if !comparison.passed {
          // This is the caller's exact stock engine, not a custom transformed
          // graph. Preserve its ordinary compatibility semantics, but record
          // the discrepancy and never call it custom-qualified or accelerated.
          decision["warning"] = "stock engine differs from the original CPU reference: \(context.diagnostics["normal compatibility GPU"] ?? "")"
        }
      }
      var parallelSamples: (EngineAdmission.Capture, EngineAdmission.Capture)?
      if let proposed, let cpu = context.reference {
        do {
          // If whole-NPU is unfit, the exact stock route is the comparator:
          // stock A / split B / reloaded split C / reloaded stock D.
          let b = try capture(candidate, artifact: proposed, spec: spec, phase: "parallel B", report: report)
          guard parity(b, cpu, phase: "parallel B", context: context).passed else {
            throw HostError.failed("parallel driving outputs failed the original-reference/reset gates: \(context.diagnostics["parallel B"] ?? "")")
          }
          let c = try capture(candidate, artifact: proposed, spec: spec, phase: "parallel C reload", report: report)
          guard parity(c, cpu, phase: "parallel C reload", context: context).passed else {
            throw HostError.failed(
              "reloaded parallel driving outputs failed the original-reference/reset gates: \(context.diagnostics["parallel C reload"] ?? "")")
          }
          parallelSamples = (b, c)
        } catch {
          if Self.mustPropagate(error) { throw error }
          recordRefusal("parallel qualification", error: error, context: context)
          decision["parallel_rejected_reason"] = Self.bounded(String(describing: error))
        }
      }
      let reloaded = try capture(compatibility, artifact: path, spec: spec, phase: "normal compatibility GPU reload", report: report)
      guard parity(reloaded, result, phase: "normal compatibility GPU reload", context: context).passed else {
        throw HostError.failed("normal compatibility engine was not stable after reload: \(context.diagnostics["normal compatibility GPU reload"] ?? "")")
      }
      decision["reload_parity_passed"] = true
      if let (b, c) = parallelSamples, let proposed {
        let stockTimes = result.totalNanoseconds + reloaded.totalNanoseconds
        let parallelTimes = b.totalNanoseconds + c.totalNanoseconds
        let faster = Self.isWorthwhile(candidate: parallelTimes, baseline: stockTimes)
        if faster {
          var admitted: [String: Any] = [
            "status": "accepted", "reason": "split passed original-reference/reset/reload gates and the sampled timing margin against the exact stock engine",
            "frames": Self.frames, "reset_before": Self.resets, "candidate_parity_passed": true,
            "baseline_parity_passed": false, "comparator_kind": "stock-fallback",
            "comparator_backend_tag": compatibility.tag(), "comparator_finite_probe_passed": true,
            "comparator_reload_parity_passed": true, "comparator_reference_parity_passed": decision["reference_parity_passed"] ?? false,
            "baseline": Self.statistics(stockTimes), "candidate": Self.statistics(parallelTimes),
            "baseline_unusable_reason": Self.bounded(String(describing: reason)), "sustained_device_qualified": false,
          ]
          if let warning = decision["warning"] { admitted["comparator_warning"] = warning }
          try Task.checkCancellation()
          return Selection(route: .independent, artifact: proposed, decision: admitted)
        }
        decision["parallel_rejected_reason"] = "parallel sample did not improve mean by 10% and P99 by 5% against the exact stock engine"
        decision["baseline"] = Self.statistics(stockTimes)
        decision["candidate"] = Self.statistics(parallelTimes)
      }
    } catch {
      if Self.mustPropagate(error) { throw error }
      recordRefusal("normal compatibility admission", error: error, context: context)
      throw HostError.failed(
        "normal compatibility admission failed: \(Self.bounded(String(describing: error))); preceding NPU refusal: \(Self.bounded(String(describing: reason))); no replacement was published"
      )
    }
    try Task.checkCancellation()
    return Selection(route: .compatibility, artifact: path, decision: decision)
  }

  private static func mustPropagate(_ error: any Error) -> Bool {
    if error is CancellationError || Task.isCancelled || (error as? any FatalEngineError)?.isFatal == true { return true }
    let cocoa = error as NSError
    return (cocoa.domain == NSURLErrorDomain && cocoa.code == URLError.cancelled.rawValue)
      || (cocoa.domain == NSCocoaErrorDomain && cocoa.code == CocoaError.userCancelled.rawValue)
  }

  private static func backendIdentity(_ backend: any EngineBackend) -> String {
    "\(backend.tag())|suffix=\(backend.suffix)"
  }

  /// A filename hint only; the full identity is always checked in the sidecar.
  private static func identityHint(_ value: String) -> String {
    let hash = value.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    return String(hash, radix: 16)
  }

  private func selectedPath(for route: Route) throws -> String {
    guard route == .compatibility else { return "engine.ortcache" }
    guard let compatibility, compatibility.suffix.first == ".", compatibility.suffix.count < 64,
      compatibility.suffix.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) })
    else { throw ArtifactInvalid("normal compatibility backend has no safe artifact suffix") }
    return "compatibility/engine\(compatibility.suffix)"
  }

  private func selectedBackend(for route: Route, source: String) throws -> any EngineBackend {
    switch route {
    case .causal:
      guard source == CausalPrefillBundle.sourceSHA, let pinned else { throw ArtifactInvalid("causal automatic route has no matching CTV3 contract") }
      return pinned
    case .independent: return candidate
    case .normal: return baseline
    case .compatibility:
      guard let compatibility else { throw ArtifactInvalid("normal compatibility backend is unavailable") }
      return compatibility
    }
  }

  private func capture(
    _ backend: any EngineBackend, artifact: URL, spec: ModelSpec, phase: String, report: @escaping ProgressFn
  ) throws -> EngineAdmission.Capture {
    let started = Date()
    log.info("admission \(phase) loading: \(Self.bounded(backend.tag(), limit: 256))")
    report("admit", 0, "loading \(phase)")
    do {
      let engine = try backend.load(artifact: artifact, report: report)
      defer { engine.close() }
      let stateTypes = spec.statePairs.prefix(8).map { pair in
        "\(pair.input):\(engine.inputs[pair.input]?.type.name ?? "missing")"
      }.joined(separator: ",")
      log.info(
        "admission \(phase) started: \(Self.frames) frames; reset before \(Self.resets); frameSkip \(spec.frameSkip); image \(engine.inputs[spec.stateful ? ModelConstants.statefulFrame : "img"]?.type.name ?? "unknown"); state \(Self.bounded(stateTypes, limit: 512))"
      )
      let result: EngineAdmission.Capture
      if let probe {
        result = try probe(engine, spec)
      } else {
        result = try EngineAdmission.capture(
          engine: engine, spec: spec, frames: Self.frames, resetAt: Self.resets,
          progress: { completed, total in
            if completed % 8 == 0 || completed == total {
              report("admit", Double(completed) / Double(total), "\(phase): \(completed)/\(total) frames")
            }
          })
      }
      guard result.outputs.count == Self.frames, result.outputs.allSatisfy({ $0.count == spec.outputCount && $0.allSatisfy(\.isFinite) }),
        result.runNanoseconds.count == Self.frames, result.totalNanoseconds.count == Self.frames,
        result.runNanoseconds.allSatisfy({ $0 > 0 }), result.totalNanoseconds.allSatisfy({ $0 > 0 })
      else { throw HostError.failed("incomplete automatic admission capture for \(phase)") }
      let expectedSlices = spec.outputSlices.map { ($0.name, $0.range(in: spec.outputCount)) }
      guard result.slices.count == expectedSlices.count,
        zip(result.slices, expectedSlices).allSatisfy({ actual, expected in actual.name == expected.0 && actual.range == expected.1 })
      else { throw HostError.failed("automatic admission capture has different output slices for \(phase)") }
      log.info(
        "admission \(phase) completed in \(String(format: "%.1f", Date().timeIntervalSince(started)))s; \(Self.frames) finite frames; run mean \(String(format: "%.3f", Self.statistics(result.runNanoseconds)["mean_ms"] ?? 0))ms"
      )
      return result
    } catch {
      log.error("admission \(phase) failed after \(String(format: "%.1f", Date().timeIntervalSince(started)))s: \(Self.bounded(String(describing: error)))")
      throw error
    }
  }

  /// Diagnostics only: the admission decision remains OutputParity.passed.
  /// Frame errors around the reset distinguish immediate drift from feedback
  /// accumulation without retaining or logging model outputs.
  private func parity(
    _ candidate: EngineAdmission.Capture, _ reference: EngineAdmission.Capture, phase: String, context: PreparationContext
  ) -> OutputParity.Result {
    let result = OutputParity.compare(candidate: candidate.outputs, reference: reference.outputs, slices: reference.slices)
    let failed = result.slices.filter { !$0.passed }
    let header = "\(result.passed ? "PASS" : "FAIL") \(result.slices.count - failed.count)/\(result.slices.count) slices"
    let details = failed.prefix(4).map { slice -> String in
      var text = "\(Self.bounded(slice.name, limit: 80)): \(Self.bounded(slice.detail, limit: 320))"
      if let range = reference.slices.first(where: { $0.name == slice.name })?.range {
        let errors = [0, 63, 64, 127].compactMap { frame -> String? in
          guard candidate.outputs.indices.contains(frame), reference.outputs.indices.contains(frame), !range.isEmpty,
            range.lowerBound >= 0, range.upperBound <= candidate.outputs[frame].count, range.upperBound <= reference.outputs[frame].count
          else { return nil }
          let error = range.reduce(0.0) { max($0, abs(Double(candidate.outputs[frame][$1]) - Double(reference.outputs[frame][$1]))) }
          return "f\(frame)=\(String(format: "%.4g", error))"
        }
        text += "; maxAbs " + errors.joined(separator: ",")
      }
      return text
    }.joined(separator: "; ")
    let omitted = failed.count > 4 ? "; +\(failed.count - 4) failed slices" : ""
    let summary = Self.bounded(header + (details.isEmpty ? "" : "; " + details) + omitted, limit: 2200)
    context.diagnostics[phase] = summary
    if result.passed { log.info("accuracy \(phase): \(summary)") } else { log.warning("accuracy \(phase): \(summary)") }
    return result
  }

  private func recordRefusal(_ phase: String, error: any Error, context: PreparationContext) {
    let detail = Self.bounded(String(describing: error))
    context.diagnostics[phase] = detail
    log.warning("automatic refusal \(phase): \(detail)")
  }

  private static func bounded(_ value: String, limit: Int = 1400) -> String {
    let line = value.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
    return line.count <= limit ? line : String(line.prefix(limit)) + "..."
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
      meta["fallback_backend_identity"] as? String == compatibilityIdentity,
      let source = meta["source_sha256"] as? String, CacheLayout.isSHA256(source),
      let rawSpec = meta["spec"] as? [String: Any], let spec = try? ModelSpec.from(rawSpec), spec.sha256 == source,
      (meta["source_nbytes"] as? NSNumber)?.int64Value == spec.nbytes,
      let route = (meta["automatic_route"] as? String).flatMap(Route.init(rawValue:)),
      let expected = meta["selected_files"] as? [String: String],
      let stable = meta["selected_metadata"] as? [String: Any]
    else { throw ArtifactInvalid("automatic artifact source, route, runtime or device identity differs") }
    let relative = try selectedPath(for: route)
    guard meta["selected_path"] as? String == relative else { throw ArtifactInvalid("automatic selected path differs") }
    let backend = try selectedBackend(for: route, source: source)
    guard meta["selected_backend_tag"] as? String == backend.tag() else { throw ArtifactInvalid("automatic selected backend identity differs") }
    let selected = artifact.appending(path: relative)
    do {
      if route == .compatibility {
        let folder = try artifact.appending(path: "compatibility").resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard folder.isDirectory == true, folder.isSymbolicLink != true else { throw ArtifactInvalid("compatibility artifact container differs") }
      }
      guard try Self.inventory(selected, mutableGPUCache: route == .compatibility) == expected,
        try Self.metadataData(Self.stableMetadata(Artifact.sidecar(selected))) == Self.metadataData(stable)
      else { throw ArtifactInvalid("automatic selected engine or provider metadata differs") }
    } catch let error as ArtifactInvalid {
      throw error
    } catch {
      throw ArtifactInvalid("automatic selected engine could not be verified: \(error)")
    }
    switch route {
    case .independent:
      guard let admission = meta["admission"] as? [String: Any], admission["status"] as? String == "accepted",
        admission["candidate_parity_passed"] as? Bool == true
      else { throw ArtifactInvalid("parallel automatic artifact has no passing candidate admission") }
      switch admission["comparator_kind"] as? String {
      case "htp-whole":
        guard admission["baseline_parity_passed"] as? Bool == true
        else { throw ArtifactInvalid("parallel automatic artifact has no passing original-reference baseline") }
      case "stock-fallback":
        guard let compatibility, admission["baseline_parity_passed"] as? Bool == false,
          admission["comparator_backend_tag"] as? String == compatibility.tag(),
          admission["comparator_finite_probe_passed"] as? Bool == true, admission["comparator_reload_parity_passed"] as? Bool == true
        else { throw ArtifactInvalid("parallel automatic artifact has no stable exact-stock comparator") }
      default: throw ArtifactInvalid("parallel automatic artifact has an unknown comparator")
      }
    case .normal:
      guard let admission = meta["admission"] as? [String: Any], admission["baseline_parity_passed"] as? Bool == true
      else { throw ArtifactInvalid("ordinary NPU automatic artifact has no passing original-reference admission") }
    case .compatibility:
      guard let admission = meta["admission"] as? [String: Any], admission["status"] as? String == "stock-fallback",
        admission["finite_probe_passed"] as? Bool == true, admission["reload_parity_passed"] as? Bool == true,
        admission["custom_qualification"] as? Bool == false
      else { throw ArtifactInvalid("stock fallback artifact has no finite/reset/reload admission") }
    case .causal: break
    }
    return try backend.load(artifact: selected, report: report)
  }

  private static func stableMetadata(_ meta: [String: Any]) -> [String: Any] {
    meta.filter { $0.key != "load_seconds" }
  }

  private static func metadataData(_ meta: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys, .withoutEscapingSlashes])
  }

  private static func inventory(_ root: URL, mutableGPUCache: Bool = false) throws -> [String: String] {
    let fm = FileManager.default
    let properties = try root.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
    if properties.isRegularFile == true, properties.isSymbolicLink != true { return ["$artifact": try Registry.hashFile(root).0] }
    guard properties.isDirectory == true, properties.isSymbolicLink != true else {
      throw ArtifactInvalid("automatic selected engine is not an ordinary directory")
    }
    guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]) else {
      throw ArtifactInvalid("automatic selected engine is missing")
    }
    var files: [String: String] = [:]
    let prefix = root.standardizedFileURL.path + "/"
    for case let file as URL in walker {
      let entry = try file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
      guard entry.isSymbolicLink != true else { throw ArtifactInvalid("automatic selected engine contains a symbolic link") }
      let absolute = file.standardizedFileURL.path
      guard absolute.hasPrefix(prefix), files.count < 4096 else { throw ArtifactInvalid("automatic selected engine file inventory is invalid") }
      let relative = String(absolute.dropFirst(prefix.count))
      guard !relative.isEmpty else { throw ArtifactInvalid("automatic selected engine file inventory is invalid") }
      if mutableGPUCache, relative == "gpu-cache" {
        guard entry.isDirectory == true else { throw ArtifactInvalid("compatibility GPU cache is not a directory") }
        continue
      }
      if mutableGPUCache, relative.hasPrefix("gpu-cache/") { continue }
      guard entry.isRegularFile == true else { continue }
      files[relative] = try Registry.hashFile(file).0
    }
    guard !files.isEmpty else { throw ArtifactInvalid("automatic selected engine has no files") }
    return files
  }

}
private final class IndependentQnnBackend: EngineBackend {
  let name = "ort"
  let suffix = ".ortcache"
  var runtimeVersion: String { options.runtimeVersion }
  private let options: OrtBackend
  private let preparer: any ModelPreparer
  init(options: OrtBackend, preparer: any ModelPreparer) { self.options = options; self.preparer = preparer }
  func deviceTag() -> String { "independent-branches-v2-\(options.deviceTag())" }
  func deriveSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    try preparer.readSpec(model: model, sha256: sha256, nbytes: nbytes, frameSkip: frameSkip)
  }
  func build(model: URL, artifact: URL, report: @escaping ProgressFn, metaExtra: [String: Any]) throws {
    try options.qnn.validate()
    let started = Date()
    try Artifact.build(artifact, metaExtra: metaExtra, report: report) { staged in
      try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
      let parts = try IndependentPreparation.prepare(source: model, into: staged, cacheKey: { "independent-v2-\($0)" })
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
      meta["prepare"] = 2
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
    let (manifest, _) = try OrtArtifact.open(artifact, version: 2)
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
