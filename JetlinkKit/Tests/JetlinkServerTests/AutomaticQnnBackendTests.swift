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

  @Test("Missing parallel preparation or CPU reference is an explicit unqualified normal fallback", arguments: [false, true])
  func unavailableCandidate(reference: Bool) throws {
    let test = try Harness(behavior: Behavior(candidateBuildFails: !reference, referenceFails: reference))
    try test.build()
    let meta = Artifact.sidecar(test.artifact)
    #expect(meta["automatic_route"] as? String == "htp-whole")
    let admission = try #require(meta["admission"] as? [String: Any])
    #expect(admission["status"] as? String == "not-evaluated")
    #expect(admission["candidate_parity_passed"] == nil)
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

  @Test("Unavailable generic preparation or CPU reference keeps ordinary behavior without a qualification claim", arguments: [false, true])
  func unavailableCandidateOrReference(referenceUnavailable: Bool) throws {
    let behavior = Behavior(candidateBuildFails: !referenceUnavailable, referenceFails: referenceUnavailable)
    let test = try Harness(behavior: behavior)
    try test.build()
    let meta = Artifact.sidecar(test.artifact)
    #expect(meta["automatic_route"] as? String == "htp-whole")
    let admission = try #require(meta["admission"] as? [String: Any])
    #expect(admission["status"] as? String == "not-evaluated")
    #expect(admission["baseline_parity_passed"] == nil)
    #expect(test.state.captures.isEmpty)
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
  var candidateValue: Float = 1
  var candidateTime: UInt64 = 15_000_000
  var candidateBuildFails = false
  var referenceFails = false
}

private final class Harness {
  let directory: TemporaryDirectory
  let model: URL
  let artifact: URL
  let state = Lifetimes()
  let behavior: Behavior
  lazy var backend = makeBackend()

  init(behavior: Behavior = Behavior()) throws {
    directory = try TemporaryDirectory()
    model = try directory.file("arbitrary-future-model.onnx", "source")
    artifact = directory.url.appending(path: "model.ortcache")
    self.behavior = behavior
  }

  func makeBackend(identity: String? = nil, runtimeBank: String = String(repeating: "a", count: 64)) -> AutomaticQnnBackend {
    let normal = FakeBackend(id: "normal", state: state)
    let proposed = FakeBackend(id: "candidate", state: state, fails: behavior.candidateBuildFails)
    let reference = FakeBackend(id: "reference", state: state, fails: behavior.referenceFails)
    let behavior = behavior, state = state
    return AutomaticQnnBackend(
      preparer: FakePreparer(), baseline: normal, candidate: proposed, reference: reference, deviceIdentity: identity, runtimeBankIdentity: runtimeBank,
      probe: { engine, spec in
        guard let engine = engine as? FakeEngine else { throw HostError.failed("test expected a fake staged engine") }
        state.capture(engine.id)
        let value = engine.id == "normal" ? behavior.normalValue : (engine.id == "candidate" ? behavior.candidateValue : 1)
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
  var live: Int { lock.withLock { active } }
  var maximumLive: Int { lock.withLock { maximum } }
  var captures: [String] { lock.withLock { seen } }
  func open() {
    lock.withLock {
      active += 1; maximum = max(maximum, active)
    }
  }
  func close() { lock.withLock { active -= 1 } }
  func capture(_ id: String) { lock.withLock { seen.append(id) } }
}

private final class FakeBackend: EngineBackend {
  let name = "ort"
  let suffix = ".ortcache"
  let runtimeVersion = "test-runtime"
  let id: String
  let state: Lifetimes
  let fails: Bool
  init(id: String, state: Lifetimes, fails: Bool = false) { self.id = id; self.state = state; self.fails = fails }
  func deviceTag() -> String { "fake-\(id)" }
  func deriveSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    try FakePreparer().readSpec(model: model, sha256: sha256, nbytes: nbytes, frameSkip: frameSkip)
  }
  func build(model: URL, artifact: URL, report: @escaping ProgressFn, metaExtra: [String: Any]) throws {
    if fails { throw HostError.failed("\(id) unavailable") }
    try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
    try Data(id.utf8).write(to: artifact.appending(path: "graph.bin"))
    try Artifact.writeSidecar(artifact, ["prepare": 1, "device": deviceTag(), "providers": [id]])
  }
  func load(artifact: URL, report: @escaping ProgressFn) throws -> any Engine {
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
  override func close() {
    guard !isClosed else { return }
    state.close()
    super.close()
  }
  deinit { close() }
}
