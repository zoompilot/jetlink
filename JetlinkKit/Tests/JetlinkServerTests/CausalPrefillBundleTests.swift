import Foundation

import JetlinkTestSupport

import Testing

@testable import JetlinkServer

@Suite("Hash-bound causal bundle", .serialized)
struct CausalPrefillBundleTests {
  @Test("Missing bundles and substituted sources fail before any part is copied")
  func sourceIdentity() throws {
    let temporary = try TemporaryDirectory()
    let bundle = temporary.url.appending(path: "bundle")
    let staged = temporary.url.appending(path: "staged")
    try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
    let source = Fixture.url("tiny_stateful.onnx")
    #expect(throws: HostError.self) { _ = try CausalPrefillBundle.prepare(model: source, into: staged, bundle: nil) }
    try FileManager.default.copyItem(at: Fixture.url("causal_prefill_manifest.json"), to: bundle.appending(path: "manifest.json"))
    #expect(throws: HostError.self) { _ = try CausalPrefillBundle.prepare(model: source, into: staged, bundle: bundle) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: staged.path).isEmpty)
    try Data("{}".utf8).write(to: bundle.appending(path: "manifest.json"))
    #expect(throws: HostError.self) { _ = try CausalPrefillBundle.prepare(model: source, into: staged, bundle: bundle) }
  }

  @Test("Raw HTP parts remain hash-bound; compiled contexts do not load unused raw sources", arguments: [false, true])
  func retainedHTPSource(raw: Bool) throws {
    let temporary = try TemporaryDirectory()
    // Restore the exact manifest bytes even on a CRLF Git checkout.
    let manifest = try String(contentsOf: Fixture.url("causal_prefill_manifest.json"), encoding: .utf8)
      .replacingOccurrences(of: "\r\n", with: "\n")
    try Data(manifest.utf8).write(to: temporary.url.appending(path: "causal-prefill.json"))
    try Data("substituted graph".utf8).write(to: temporary.url.appending(path: "vision.onnx"))
    do {
      try CausalPrefillBundle.verifyRetainedParts(
        in: temporary.url, models: [raw ? "vision.onnx" : "vision_ctx.onnx", "history.onnx", "decode_ctx.onnx", "join.onnx"])
      Issue.record("a substituted or missing source graph was accepted")
    } catch let error as ArtifactInvalid {
      // The compiled route skips vision.onnx and reaches the absent history graph.
      let part = raw ? "vision" : "history"
      #expect(error.description == "causal-prefill retained part \(part) differs")
    }
  }
}
