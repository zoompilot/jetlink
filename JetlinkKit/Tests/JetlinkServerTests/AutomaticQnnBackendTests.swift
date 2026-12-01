import Foundation
import JetlinkKit
import JetlinkONNX
import JetlinkTestSupport
import Testing

@testable import JetlinkORT
@testable import JetlinkServer

@Suite("Automatic QNN candidate admission", .serialized)
struct AutomaticQnnBackendTests {
  @Test("A passing faster candidate is published only after sequential CPU/A/B/B/A captures")
  func acceptsFaster() throws {
    let test = try Harness()
    try test.build()
    let meta = Artifact.sidecar(test.artifact)
    #expect(meta["automatic_route"] as? String == "independent-branches-v1")
    let admission = try #require(meta["admission"] as? [String: Any])
    #expect(admission["status"] as? String == "accepted")
    #expect(admission["sustained_device_qualified"] as? Bool == false)
    #expect(test.state.captures == ["reference", "normal", "candidate", "candidate", "normal"])
    #expect(test.state.maximumLive == 1 && test.state.live == 0)
    #expect(test.directory.names().filter { $0.hasPrefix("tmp") }.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: test.artifact.path).sorted() == ["engine.json", "engine.ortcache"])
    // A loader may update only load_seconds without invalidating the static identity.
    for _ in 0..<2 { try test.backend.load(artifact: test.artifact, report: noProgress).close() }
    #expect(test.state.live == 0)
  }

  @Test("Slow or numerically wrong candidates select the checked normal engine", arguments: [false, true])
  func rejectsCandidate(inaccurate: Bool) throws {
    let test = try Harness(behavior: Behavior(candidateValue: inaccurate ? 2 : 1, candidateTime: inaccurate ? 15_000_000 : 19_000_000))
    try test.build()
    let meta = Artifact.sidecar(test.artifact)
    #expect(meta["automatic_route"] as? String == "htp-whole")
    let admission = try #require(meta["admission"] as? [String: Any])
    #expect(admission["status"] as? String == "rejected")
    #expect(admission["baseline_parity_passed"] as? Bool == true)
    #expect(test.state.live == 0 && test.state.maximumLive == 1)
  }

  @Test("Missing parallel preparation still checks NPU; an unavailable CPU reference uses only stock fallback", arguments: [false, true])
  func unavailableCandidate(reference: Bool) throws {
    let test = try Harness(behavior: Behavior(candidateBuildFails: !reference, referenceFails: reference), includeFallback: reference)
    try test.build()
    let meta = Artifact.sidecar(test.artifact)
    #expect(meta["automatic_route"] as? String == (reference ? "compatibility" : "htp-whole"))
    let admission = try #require(meta["admission"] as? [String: Any])
    #expect(admission["status"] as? String == (reference ? "stock-fallback" : "rejected"))
    #expect(admission["candidate_parity_passed"] == nil)
    if !reference {
      #expect(admission["baseline_parity_passed"] as? Bool == true)
      #expect(test.state.captures == ["reference", "normal", "normal"])
    }
    #expect(test.state.live == 0)
  }

  @Test("A baseline known to fail the original reference never replaces an existing artifact")
  func wrongBaselineIsNotPublished() throws {
    let test = try Harness(behavior: Behavior(normalValue: 2))
    try FileManager.default.createDirectory(at: test.artifact, withIntermediateDirectories: true)
    let sentinel = test.artifact.appending(path: "old.txt")
    try Data("preserved".utf8).write(to: sentinel)
    #expect(throws: HostError.self) { try test.build() }
    #expect(try String(contentsOf: sentinel, encoding: .utf8) == "preserved")
    #expect(test.state.live == 0 && test.state.maximumLive == 1)
  }

  @Test("Changed source metadata, graph bytes, provider metadata or firmware invalidate the cache", arguments: ["source", "graph", "provider", "firmware"])
  func rejectsChangedCache(change: String) throws {
    let test = try Harness()
    try test.build()
    switch change {
    case "source":
      var meta = Artifact.sidecar(test.artifact)
      meta["source_sha256"] = String(repeating: "a", count: 64)
      try Artifact.writeSidecar(test.artifact, meta)
    case "graph":
      try Data("substituted".utf8).write(to: test.artifact.appending(path: "engine.ortcache/graph.bin"))
    case "provider":
      let inner = test.artifact.appending(path: "engine.ortcache")
      var meta = Artifact.sidecar(inner)
      meta["providers"] = ["CPU"]
      try Artifact.writeSidecar(inner, meta)
    default:
      let different = test.makeBackend(identity: String(repeating: "b", count: 64))
      #expect(throws: ArtifactInvalid.self) { _ = try different.load(artifact: test.artifact, report: noProgress) }
      return
    }
    #expect(throws: ArtifactInvalid.self) { _ = try test.backend.load(artifact: test.artifact, report: noProgress) }
  }

  @Test("An unavailable CPU reference never publishes an unverified custom NPU graph")
  func unavailableReferenceWithoutStock() throws {
    let test = try Harness(behavior: Behavior(referenceFails: true))
    #expect(throws: HostError.self) { try test.build() }
    #expect(!FileManager.default.fileExists(atPath: test.artifact.path))
    #expect(test.state.captures.isEmpty && test.state.live == 0)
  }

  @Test("A discovered ordinary-engine accuracy failure never replaces an existing artifact")
  func badBaselineDoesNotPublish() throws {
    let test = try Harness(behavior: Behavior(normalValue: 2))
    try FileManager.default.createDirectory(at: test.artifact, withIntermediateDirectories: true)
    let sentinel = test.artifact.appending(path: "previous-engine")
    try Data("preserved".utf8).write(to: sentinel)
    #expect(throws: (any Error).self) { try test.build() }
    #expect(try String(contentsOf: sentinel, encoding: .utf8) == "preserved")
    #expect(Artifact.sidecar(test.artifact).isEmpty)
    #expect(test.state.live == 0)
  }

  @Test("A different runtime library bank invalidates automatic admission")
  func runtimeBankChanged() throws {
    let test = try Harness()
    try test.build()
    let different = test.makeBackend(runtimeBank: String(repeating: "b", count: 64))
    #expect(different.isStale(artifactMeta: Artifact.sidecar(test.artifact)))
    #expect(throws: ArtifactInvalid.self) { _ = try different.load(artifact: test.artifact, report: noProgress) }
  }

  @Test("A wrong requested source identity is rejected before staged work")
  func sourceMismatch() throws {
    let test = try Harness()
    let bad = ModelSpec(
      sha256: String(repeating: "a", count: 64), nbytes: 4, frameSkip: 4,
      inputShapes: [], outputShapes: [], outputSlices: [], checkpoint: nil)
    #expect(throws: HostError.self) {
      try test.backend.build(model: test.model, artifact: test.artifact, report: noProgress, metaExtra: ["spec": bad.dictionary()])
    }
    #expect(!FileManager.default.fileExists(atPath: test.artifact.path))
    #expect(test.state.captures.isEmpty)
  }

  @Test("Clock settings identify an automatic admission without changing child compile-cache tags")
  func clockSettingsIdentity() {
    var automaticTags = Set<String>()
    var compileTags = Set<String>()
    for alive in [false, true] {
      for cpuWarm in [false, true] {
        let backend = AutomaticQnnBackend(
          preparer: FakePreparer(), keepAlive: alive, keepCPUWarm: cpuWarm, chip: "example",
          deviceIdentity: String(repeating: "a", count: 64), runtimeBankIdentity: String(repeating: "b", count: 64))
        automaticTags.insert(backend.deviceTag())
        let child = OrtBackend(
          profile: .htpWhole, preparer: FakePreparer(), keepAlive: alive, keepCPUWarm: cpuWarm, chip: "example")
        compileTags.insert(child.deviceTag())
      }
    }
    #expect(automaticTags.count == 4)
    #expect(compileTags.count == 1)
  }

  @Test("Recoverable whole-NPU build, load or accuracy failures use the normal GPU backend", arguments: ["build", "load", "accuracy"])
  func compatibilityFallback(failure: String) throws {
    var behavior = Behavior(candidateValue: 2)
    if failure == "build" { behavior.normalBuildFailure = .ordinary }
    if failure == "load" { behavior.normalLoadFailure = .ordinary }
    if failure == "accuracy" { behavior.normalValue = 2 }
    let test = try Harness(behavior: behavior, includeFallback: true)
    try test.build()
    let meta = Artifact.sidecar(test.artifact)
    #expect(meta["automatic_route"] as? String == "compatibility")
    #expect(meta["selected_path"] as? String == "compatibility/engine.litertcache")
    let admission = try #require(meta["admission"] as? [String: Any])
    #expect(admission["status"] as? String == "stock-fallback")
    #expect(admission["custom_qualification"] as? Bool == false)
    #expect(admission["reload_parity_passed"] as? Bool == true)
    #expect(admission["reference_parity_passed"] as? Bool == true)
    #expect(test.state.captures.filter { $0 == "reference" }.count == 1)
    #expect(test.state.maximumLive == 1 && test.state.live == 0)
    for _ in 0..<2 {
      let engine = try test.backend.load(artifact: test.artifact, report: noProgress)
      #expect(engine.accelerator == "GPU(fp16)")
      engine.close()
    }
    let inner = test.artifact.appending(path: "compatibility/engine.litertcache")
    #expect(Artifact.sidecar(inner)["backend"] as? String == "litert")
    #expect(try String(contentsOf: inner.appending(path: "basename.txt"), encoding: .utf8) == "engine")
  }

  @Test("A bad or unavailable whole-NPU engine does not veto an accurate faster split", arguments: ["accuracy", "build", "load"])
  func splitAgainstStock(failure: String) throws {
    var behavior = Behavior(normalValue: 2, fallbackValue: 2)
    if failure == "build" { behavior.normalBuildFailure = .ordinary }
    if failure == "load" { behavior.normalLoadFailure = .ordinary }
    let test = try Harness(behavior: behavior, includeFallback: true)
    try test.build()
    let meta = Artifact.sidecar(test.artifact)
    #expect(meta["automatic_route"] as? String == "independent-branches-v1")
    let admission = try #require(meta["admission"] as? [String: Any])
    #expect(admission["status"] as? String == "accepted")
    #expect(admission["candidate_parity_passed"] as? Bool == true)
    #expect(admission["baseline_parity_passed"] as? Bool == false)
    #expect(admission["comparator_kind"] as? String == "stock-fallback")
    #expect(admission["comparator_reference_parity_passed"] as? Bool == false)
    #expect(admission["comparator_finite_probe_passed"] as? Bool == true)
    #expect(admission["comparator_reload_parity_passed"] as? Bool == true)
    #expect((admission["comparator_warning"] as? String)?.contains("test: by error") == true)
    #expect(Array(test.state.captures.suffix(4)) == ["compatibility", "candidate", "candidate", "compatibility"])
    #expect(test.state.maximumLive == 1 && test.state.live == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: test.artifact.path).sorted() == ["engine.json", "engine.ortcache"])
    try test.backend.load(artifact: test.artifact, report: noProgress).close()
  }

  @Test("A CPU-correct split with insufficient gain keeps exact stock fallback")
  func slowSplitAgainstStock() throws {
    let test = try Harness(behavior: Behavior(normalValue: 2, candidateTime: 19_000_000, fallbackValue: 2), includeFallback: true)
    try test.build()
    #expect(Artifact.sidecar(test.artifact)["automatic_route"] as? String == "compatibility")
    let admission = try #require(Artifact.sidecar(test.artifact)["admission"] as? [String: Any])
    #expect(admission["status"] as? String == "stock-fallback")
    #expect(admission["custom_qualification"] as? Bool == false)
    #expect((admission["parallel_rejected_reason"] as? String)?.contains("10%") == true)
    #expect(Array(test.state.captures.suffix(4)) == ["compatibility", "candidate", "candidate", "compatibility"])
    try test.backend.load(artifact: test.artifact, report: noProgress).close()
  }

  @Test("Either split CPU comparison can refuse admission against stock", arguments: [false, true])
  func splitCpuFailureAgainstStock(reload: Bool) throws {
    let test = try Harness(
      behavior: Behavior(normalValue: 2, candidateValue: reload ? 1 : 2, candidateReloadValue: reload ? 2 : nil), includeFallback: true)
    try test.build()
    #expect(Artifact.sidecar(test.artifact)["automatic_route"] as? String == "compatibility")
    let admission = try #require(Artifact.sidecar(test.artifact)["admission"] as? [String: Any])
    #expect(admission["reload_parity_passed"] as? Bool == true)
    #expect((admission["parallel_rejected_reason"] as? String)?.contains("original-reference/reset") == true)
    #expect(test.state.captures.filter { $0 == "candidate" }.count == (reload ? 2 : 1))
    #expect(test.state.live == 0)
  }

  @Test("A split cache using stock timing requires its exact stable comparator proof", arguments: ["kind", "baseline", "backend", "finite", "reload"])
  func stockComparatorCacheAdmission(change: String) throws {
    let test = try Harness(behavior: Behavior(normalValue: 2), includeFallback: true)
    try test.build()
    var meta = Artifact.sidecar(test.artifact)
    var admission = try #require(meta["admission"] as? [String: Any])
    switch change {
    case "kind": admission.removeValue(forKey: "comparator_kind")
    case "baseline": admission["baseline_parity_passed"] = true
    case "backend": admission["comparator_backend_tag"] = "different-stock-backend"
    case "finite": admission.removeValue(forKey: "comparator_finite_probe_passed")
    default: admission["comparator_reload_parity_passed"] = false
    }
    meta["admission"] = admission
    try Artifact.writeSidecar(test.artifact, meta)
    #expect(throws: ArtifactInvalid.self) { _ = try test.backend.load(artifact: test.artifact, report: noProgress) }
    #expect(test.state.live == 0)
  }

  @Test("Stock GPU fallback remains explicitly unqualified when CPU reference is unavailable")
  func compatibilityWithoutReference() throws {
    let test = try Harness(behavior: Behavior(referenceFails: true, normalBuildFailure: .ordinary), includeFallback: true)
    try test.build()
    let admission = try #require(Artifact.sidecar(test.artifact)["admission"] as? [String: Any])
    #expect(admission["status"] as? String == "stock-fallback")
    #expect(admission["reference_evaluated"] as? Bool == false)
    #expect(admission["finite_probe_passed"] as? Bool == true)
    #expect(admission["reference_parity_passed"] == nil)
    #expect(test.state.captures == ["compatibility", "compatibility"])
  }

  @Test("A working fast path does not open an unavailable fallback runtime")
  func lazyCompatibility() throws {
    let test = try Harness(behavior: Behavior(fallbackUnavailable: true), includeFallback: true)
    try test.build()
    #expect(Artifact.sidecar(test.artifact)["automatic_route"] as? String == "independent-branches-v1")
    #expect(!test.state.builds.contains("compatibility"))
  }

  @Test("Fatal errors and cancellation do not become GPU fallback", arguments: [Failure.cancel, .fatal])
  private func abortIsNotFallback(failure: Failure) throws {
    let test = try Harness(behavior: Behavior(candidateFailure: failure), includeFallback: true)
    #expect(throws: (any Error).self) { try test.build() }
    #expect(!test.state.builds.contains("normal"))
    #expect(!test.state.builds.contains("compatibility"))
    #expect(!FileManager.default.fileExists(atPath: test.artifact.path))
  }

  @Test("Missing GPU libraries or an unstable stock reload do not publish", arguments: [false, true])
  func compatibilityFailure(unstable: Bool) throws {
    let test = try Harness(
      behavior: Behavior(normalBuildFailure: .ordinary, fallbackUnavailable: !unstable, fallbackReloadValue: unstable ? 2 : nil), includeFallback: true)
    #expect(throws: (any Error).self) { try test.build() }
    #expect(!FileManager.default.fileExists(atPath: test.artifact.path))
    #expect(test.state.live == 0)
  }

  @Test("A stable stock fallback preserves CPU discrepancy metrics without qualifying custom NPU")
  func stockDiscrepancyIsExplicit() throws {
    let test = try Harness(behavior: Behavior(normalValue: 2, candidateValue: 2, fallbackValue: 2), includeFallback: true)
    try test.build()
    let meta = Artifact.sidecar(test.artifact)
    #expect(meta["automatic_route"] as? String == "compatibility")
    let admission = try #require(meta["admission"] as? [String: Any])
    #expect(admission["status"] as? String == "stock-fallback")
    #expect(admission["reference_evaluated"] as? Bool == true)
    #expect(admission["reference_parity_passed"] as? Bool == false)
    #expect(admission["reload_parity_passed"] as? Bool == true)
    #expect(admission["custom_qualification"] as? Bool == false)
    let diagnostics = try #require(admission["diagnostics"] as? [String: String])
    #expect(diagnostics["NPU A"]?.contains("test: by error, max 1 > 0.1") == true)
    #expect(diagnostics["normal compatibility GPU"]?.contains("f0=1,f63=1,f64=1,f127=1") == true)
    #expect(diagnostics["normal compatibility GPU reload"]?.hasPrefix("PASS") == true)
    #expect((admission["warning"] as? String)?.contains("test: by error") == true)
    #expect(test.state.captures == ["reference", "normal", "compatibility", "candidate", "compatibility"])
    #expect(test.state.maximumLive == 1 && test.state.live == 0)
    try test.backend.load(artifact: test.artifact, report: noProgress).close()
  }

  @Test("A failed candidate cannot bypass the ordinary NPU reload gate", arguments: [false, true])
  func normalReloadFailure(stockAvailable: Bool) throws {
    let test = try Harness(behavior: Behavior(normalReloadValue: 2, candidateValue: 2), includeFallback: stockAvailable)
    if stockAvailable {
      try test.build()
      #expect(Artifact.sidecar(test.artifact)["automatic_route"] as? String == "compatibility")
    } else {
      #expect(throws: HostError.self) { try test.build() }
      #expect(!FileManager.default.fileExists(atPath: test.artifact.path))
    }
    #expect(Array(test.state.captures.prefix(4)) == ["reference", "normal", "candidate", "normal"])
    #expect(test.state.live == 0)
  }

  @Test("Nonfinite stock results still refuse publication")
  func nonfiniteCompatibility() throws {
    let test = try Harness(behavior: Behavior(normalBuildFailure: .ordinary, fallbackValue: .nan), includeFallback: true)
    #expect(throws: HostError.self) { try test.build() }
    #expect(!FileManager.default.fileExists(atPath: test.artifact.path))
    #expect(test.state.live == 0)
  }

  @Test("A refused custom engine reports the failed slice, numerical gate and reset-frame errors")
  func baselineFailureDiagnostics() throws {
    let test = try Harness(behavior: Behavior(normalValue: 2))
    do {
      try test.build()
      Issue.record("a known-wrong custom NPU graph was published")
    } catch {
      let message = String(describing: error)
      #expect(message.contains("test: by error, max 1 > 0.1"))
      #expect(message.contains("f0=1,f63=1,f64=1,f127=1"))
      #expect(message.count < 4096)
    }
    #expect(!FileManager.default.fileExists(atPath: test.artifact.path))
  }

  @Test(
    "Only compatibility GPU caches may mutate; model, container, backend and symlink changes fail", arguments: ["model", "container", "backend", "symlink"])
  func compatibilityCacheIntegrity(change: String) throws {
    let test = try Harness(behavior: Behavior(candidateBuildFails: true, normalBuildFailure: .ordinary), includeFallback: true)
    try test.build()
    let folder = test.artifact.appending(path: "compatibility")
    let inner = folder.appending(path: "engine.litertcache")
    // Loads write a new GPU program each time; those cache-only changes are allowed.
    for _ in 0..<2 { try test.backend.load(artifact: test.artifact, report: noProgress).close() }
    switch change {
    case "model": try Data("substituted".utf8).write(to: inner.appending(path: "model.tflite"))
    case "container": try FileManager.default.removeItem(at: folder)
    case "backend":
      let changed = test.makeBackend(fallbackID: "different-stock-backend")
      #expect(changed.isStale(artifactMeta: Artifact.sidecar(test.artifact)))
      #expect(throws: ArtifactInvalid.self) { _ = try changed.load(artifact: test.artifact, report: noProgress) }
      return
    default:
      let outside = try test.directory.file("outside", "not a cache")
      try FileManager.default.createSymbolicLink(at: inner.appending(path: "gpu-cache/link"), withDestinationURL: outside)
    }
    #expect(throws: ArtifactInvalid.self) { _ = try test.backend.load(artifact: test.artifact, report: noProgress) }
  }

  @Test("Ordinary NPU cache reload requires its original-reference proof", arguments: ["missing", "false"])
  func normalCacheAdmission(change: String) throws {
    let test = try Harness(behavior: Behavior(candidateTime: 19_000_000))
    try test.build()
    #expect(Artifact.sidecar(test.artifact)["automatic_route"] as? String == "htp-whole")
    try test.backend.load(artifact: test.artifact, report: noProgress).close()
    var meta = Artifact.sidecar(test.artifact)
    var admission = try #require(meta["admission"] as? [String: Any])
    if change == "missing" { admission.removeValue(forKey: "baseline_parity_passed") } else { admission["baseline_parity_passed"] = false }
    meta["admission"] = admission
    try Artifact.writeSidecar(test.artifact, meta)
    #expect(throws: ArtifactInvalid.self) { _ = try test.backend.load(artifact: test.artifact, report: noProgress) }
    #expect(test.state.live == 0)
  }

  @Test(
    "Stock cache reload requires finite and reload proof without custom qualification",
    arguments: [
      "status-missing", "status-wrong", "finite_probe_passed-missing", "finite_probe_passed-wrong",
      "reload_parity_passed-missing", "reload_parity_passed-wrong", "custom_qualification-missing", "custom_qualification-wrong",
    ])
  func stockCacheAdmission(change: String) throws {
    let test = try Harness(behavior: Behavior(normalValue: 2, candidateValue: 2, fallbackValue: 2), includeFallback: true)
    try test.build()
    // CPU mismatch is intentionally permitted for the exact stock route.
    try test.backend.load(artifact: test.artifact, report: noProgress).close()
    var meta = Artifact.sidecar(test.artifact)
    var admission = try #require(meta["admission"] as? [String: Any])
    let field = change.components(separatedBy: "-")[0]
    if change.hasSuffix("-missing") {
      admission.removeValue(forKey: field)
    } else if field == "status" {
      admission[field] = "accepted"
    } else {
      admission[field] = field == "custom_qualification"
    }
    meta["admission"] = admission
    try Artifact.writeSidecar(test.artifact, meta)
    #expect(throws: ArtifactInvalid.self) { _ = try test.backend.load(artifact: test.artifact, report: noProgress) }
    #expect(test.state.live == 0)
  }

  @Test("Admission requires both the mean margin and the tail margin, with complete samples")
  func timingMargins() {
    let normal = [UInt64](repeating: 20_000_000, count: 256)
    #expect(AutomaticQnnBackend.isWorthwhile(candidate: [UInt64](repeating: 15_000_000, count: 256), baseline: normal))
    #expect(!AutomaticQnnBackend.isWorthwhile(candidate: [UInt64](repeating: 19_000_000, count: 256), baseline: normal))
    var badTail = [UInt64](repeating: 15_000_000, count: 256)
    for i in 0..<3 { badTail[i] = 20_000_000 }
    #expect(!AutomaticQnnBackend.isWorthwhile(candidate: badTail, baseline: normal))
    #expect(!AutomaticQnnBackend.isWorthwhile(candidate: Array(normal.dropLast()), baseline: normal))
    #expect(!AutomaticQnnBackend.isWorthwhile(candidate: [UInt64](repeating: 0, count: 256), baseline: normal))
  }
}
private let noProgress: ProgressFn = { _, _, _ in }
private struct Behavior: Sendable {
  var normalValue: Float = 1
  var normalReloadValue: Float?
  var candidateValue: Float = 1
  var candidateReloadValue: Float?
  var candidateTime: UInt64 = 15_000_000
  var candidateBuildFails = false
  var referenceFails = false
  var normalBuildFailure: Failure = .none
  var normalLoadFailure: Failure = .none
  var candidateFailure: Failure = .none
  var fallbackUnavailable = false
  var fallbackValue: Float = 1
  var fallbackReloadValue: Float?
}
private enum Failure: Sendable { case none, ordinary, cancel, fatal }
private struct ProviderFatal: FatalEngineError, Error { var isFatal: Bool { true } }
private func fail(_ failure: Failure) throws {
  switch failure {
  case .none: return
  case .ordinary: throw HostError.failed("recoverable provider error")
  case .cancel: throw CancellationError()
  case .fatal: throw ProviderFatal()
  }
}
private final class Harness {
  let directory: TemporaryDirectory
  let model: URL
  let artifact: URL
  let state = Lifetimes()
  let behavior: Behavior
  let includeFallback: Bool
  lazy var backend = makeBackend()

  init(behavior: Behavior = Behavior(), includeFallback: Bool = false) throws {
    directory = try TemporaryDirectory()
    model = try directory.file("arbitrary-future-model.onnx", "source")
    artifact = directory.url.appending(path: "model.ortcache")
    self.behavior = behavior
    self.includeFallback = includeFallback
  }

  func makeBackend(identity: String? = nil, runtimeBank: String = String(repeating: "a", count: 64), fallbackID: String = "stock-gpu") -> AutomaticQnnBackend {
    let normal = FakeBackend(id: "normal", state: state, buildFailure: behavior.normalBuildFailure, loadFailure: behavior.normalLoadFailure)
    let proposed = FakeBackend(id: "candidate", state: state, fails: behavior.candidateBuildFails, buildFailure: behavior.candidateFailure)
    let reference = FakeBackend(id: "reference", state: state, fails: behavior.referenceFails)
    let fallback: (any EngineBackend)? =
      includeFallback ? FakeCompatibilityBackend(id: fallbackID, state: state, unavailable: behavior.fallbackUnavailable) : nil
    let behavior = behavior, state = state
    return AutomaticQnnBackend(
      preparer: FakePreparer(), baseline: normal, candidate: proposed, reference: reference, deviceIdentity: identity, runtimeBankIdentity: runtimeBank,
      fallback: fallback,
      probe: { engine, spec in
        guard let engine = engine as? FakeEngine else { throw HostError.failed("test expected a fake staged engine") }
        let isReload = state.captures.contains(engine.id)
        state.capture(engine.id)
        let value =
          engine.id == "normal"
          ? (isReload ? behavior.normalReloadValue ?? behavior.normalValue : behavior.normalValue)
          : (engine.id == "candidate"
            ? (isReload ? behavior.candidateReloadValue ?? behavior.candidateValue : behavior.candidateValue)
            : (engine.id == "compatibility" ? (isReload ? behavior.fallbackReloadValue ?? behavior.fallbackValue : behavior.fallbackValue) : 1))
        let time: UInt64 = engine.id == "candidate" ? behavior.candidateTime : 20_000_000
        return EngineAdmission.Capture(
          outputs: [[Float]](repeating: [value], count: 128), slices: spec.outputSlices.map { ($0.name, $0.range(in: spec.outputCount)) },
          runNanoseconds: [UInt64](repeating: time, count: 128), totalNanoseconds: [UInt64](repeating: time, count: 128))
      })
  }

  func build() throws { try backend.build(model: model, artifact: artifact, report: noProgress, metaExtra: [:]) }
}
private struct FakePreparer: ModelPreparer {
  func readSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    ModelSpec(
      sha256: sha256, nbytes: nbytes, frameSkip: frameSkip,
      inputShapes: [NamedShape("new_img", [2, 6, 1, 1]), NamedShape("traffic_convention", [1, 2])],
      outputShapes: [NamedShape("outputs", [1, 1])], outputSlices: [NamedSlice("test", 0..<1)], checkpoint: nil)
  }
  func prepare(
    model: URL, into directory: URL, layout: CoreMLPreparation.Layout, policyOnNeuralEngine: Bool,
    visionWeightLimit: Int64?, cacheKey: @escaping (String) -> String
  ) throws -> PreparedModel { throw HostError.failed("the injected backends do not prepare real graphs") }
}
private final class Lifetimes: @unchecked Sendable {
  private let lock = NSLock()
  private var active = 0
  private var maximum = 0
  private var seen: [String] = []
  private var built: [String] = []
  var live: Int { lock.withLock { active } }
  var maximumLive: Int { lock.withLock { maximum } }
  var captures: [String] { lock.withLock { seen } }
  var builds: [String] { lock.withLock { built } }
  func open() {
    lock.withLock {
      active += 1; maximum = max(maximum, active)
    }
  }
  func close() { lock.withLock { active -= 1 } }
  func capture(_ id: String) { lock.withLock { seen.append(id) } }
  func build(_ id: String) { lock.withLock { built.append(id) } }
}
private final class FakeBackend: EngineBackend {
  let name = "ort"
  let suffix = ".ortcache"
  let runtimeVersion = "test-runtime"
  let id: String
  let state: Lifetimes
  let fails: Bool
  let buildFailure: Failure
  let loadFailure: Failure
  init(id: String, state: Lifetimes, fails: Bool = false, buildFailure: Failure = .none, loadFailure: Failure = .none) {
    self.id = id; self.state = state; self.fails = fails; self.buildFailure = buildFailure; self.loadFailure = loadFailure
  }
  func deviceTag() -> String { "fake-\(id)" }
  func deriveSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    try FakePreparer().readSpec(model: model, sha256: sha256, nbytes: nbytes, frameSkip: frameSkip)
  }
  func build(model: URL, artifact: URL, report: @escaping ProgressFn, metaExtra: [String: Any]) throws {
    state.build(id)
    try fail(buildFailure)
    if fails { throw HostError.failed("\(id) unavailable") }
    try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
    try Data(id.utf8).write(to: artifact.appending(path: "graph.bin"))
    try Artifact.writeSidecar(artifact, ["prepare": 1, "device": deviceTag(), "providers": [id]])
  }
  func load(artifact: URL, report: @escaping ProgressFn) throws -> any Engine {
    try fail(loadFailure)
    let engine = try FakeEngine(id: id, state: state)
    var meta = Artifact.sidecar(artifact)
    meta["load_seconds"] = 0.1
    try Artifact.writeSidecar(artifact, meta)
    return engine
  }
}
private final class FakeEngine: EngineCore, @unchecked Sendable {
  let id: String
  let state: Lifetimes
  init(id: String, state: Lifetimes) throws {
    self.id = id
    self.state = state
    try super.init(inputs: [:], outputs: [:])
    state.open()
  }
  override var accelerator: String { id == "compatibility" ? "GPU(fp16)" : "NPU" }
  override func execute() {}
  override func close() {
    guard !isClosed else { return }
    state.close()
    super.close()
  }
  deinit { close() }
}
private final class FakeCompatibilityBackend: EngineBackend {
  let name = "litert"
  let suffix = ".litertcache"
  let runtimeVersion = "test-stock-runtime"
  let id: String
  let state: Lifetimes
  let unavailable: Bool
  init(id: String, state: Lifetimes, unavailable: Bool) { self.id = id; self.state = state; self.unavailable = unavailable }
  func deviceTag() -> String { "gpu-\(id)" }
  func deriveSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    try FakePreparer().readSpec(model: model, sha256: sha256, nbytes: nbytes, frameSkip: frameSkip)
  }
  func build(model: URL, artifact: URL, report: @escaping ProgressFn, metaExtra: [String: Any]) throws {
    state.build("compatibility")
    if unavailable { throw HostError.failed("stock GPU libraries unavailable") }
    #expect(!FileManager.default.fileExists(atPath: artifact.deletingLastPathComponent().deletingLastPathComponent().appending(path: "normal.ortcache").path))
    let basename = artifact.deletingPathExtension().lastPathComponent
    try FileManager.default.createDirectory(at: artifact.appending(path: "gpu-cache"), withIntermediateDirectories: true)
    try Data("original model".utf8).write(to: artifact.appending(path: "model.tflite"))
    try Data(basename.utf8).write(to: artifact.appending(path: "basename.txt"))
    try Artifact.writeSidecar(artifact, ["prepare": 1, "backend": name, "device": deviceTag(), "litert": runtimeVersion, "basename": basename])
  }
  func load(artifact: URL, report: @escaping ProgressFn) throws -> any Engine {
    let meta = Artifact.sidecar(artifact)
    guard meta["basename"] as? String == artifact.deletingPathExtension().lastPathComponent else {
      throw HostError.failed("compatibility cache basename changed")
    }
    let file = artifact.appending(path: "gpu-cache/\(UUID().uuidString).cache")
    try Data("new GPU program".utf8).write(to: file)
    return try FakeEngine(id: "compatibility", state: state)
  }
}
