import Foundation
import JetlinkTestSupport
import Testing

@testable import JetlinkServer

@Suite("Unpublished engine admission", .serialized)
struct EngineAdmissionTests {
  @Test("Captures stage deterministic frames, retain queued feedback and reset before the requested frame", arguments: [ElementType.float, .float16])
  func deterministicCapture(type: ElementType) throws {
    let spec = try ModelSpec.from(TinyModel.spec(TinyModel.queued))
    let first = try AdmissionEngine(spec: spec, type: type)
    let second = try AdmissionEngine(spec: spec, type: type)
    defer { first.close(); second.close() }
    let a = try EngineAdmission.capture(engine: first, spec: spec, frames: 12, resetAt: [6])
    let b = try EngineAdmission.capture(engine: second, spec: spec, frames: 12, resetAt: [6])
    #expect(a.outputs == b.outputs)
    #expect(a.outputs.count == 12 && a.outputs.allSatisfy { $0.count == spec.outputCount })
    #expect(a.outputs[0][1] == 0)
    #expect(a.outputs[5][1] > 0)
    #expect(a.outputs[6][1] == 0)
    #expect(a.outputs[10][1] > 0)
    #expect(a.slices.map(\.name) == spec.outputSlices.map(\.name))
    #expect(a.runNanoseconds.count == 12 && a.totalNanoseconds.count == 12)
    #expect(zip(a.runNanoseconds, a.totalNanoseconds).allSatisfy { $0.0 <= $0.1 })
  }

  @Test("A failed run propagates and nonfinite output refuses the whole capture")
  func rejectsFailure() throws {
    let spec = try ModelSpec.from(TinyModel.spec(TinyModel.queued))
    let failure = try AdmissionEngine(spec: spec, type: .float, failAt: 2)
    let nonfinite = try AdmissionEngine(spec: spec, type: .float16, nonfiniteAt: 2)
    defer { failure.close(); nonfinite.close() }
    #expect(throws: AdmissionFailure.expected) {
      _ = try EngineAdmission.capture(engine: failure, spec: spec, frames: 12)
    }
    #expect(throws: HostError.self) {
      _ = try EngineAdmission.capture(engine: nonfinite, spec: spec, frames: 12)
    }
    #expect(failure.runs == 2 && nonfinite.runs == 2)
  }

  @Test("Preparation reports completed frames and cancellation stops before another run")
  func progressAndCancellation() async throws {
    let spec = try ModelSpec.from(TinyModel.spec(TinyModel.queued))
    let engine = try AdmissionEngine(spec: spec, type: .float)
    defer { engine.close() }
    let work = Task {
      var completed: [Int] = []
      var totals: [Int] = []
      withUnsafeCurrentTask { current in
        current?.cancel()
      }
      do {
        _ = try EngineAdmission.capture(engine: engine, spec: spec, frames: 12) { done, total in
          completed.append(done)
          totals.append(total)
        }
        Issue.record("cancelled preparation ran")
      } catch is CancellationError {
        #expect(completed == [0] && totals == [12])
      } catch {
        Issue.record("unexpected cancellation error: \(error)")
      }
    }
    await work.value
    #expect(engine.runs == 0)
    let midRun = Task {
      var completed: [Int] = []
      do {
        _ = try EngineAdmission.capture(engine: engine, spec: spec, frames: 12) { done, _ in
          completed.append(done)
          if done == 1 { withUnsafeCurrentTask { $0?.cancel() } }
        }
        Issue.record("cancelled preparation continued")
      } catch is CancellationError {
        #expect(completed == [0, 1])
      } catch {
        Issue.record("unexpected mid-run cancellation error: \(error)")
      }
    }
    await midRun.value
    #expect(engine.runs == 1)
    var completed: [Int] = []
    _ = try EngineAdmission.capture(engine: engine, spec: spec, frames: 3) { done, total in
      completed.append(done)
      #expect(total == 3)
    }
    #expect(completed == [0, 1, 2, 3])
  }

  @Test("Invalid capture bounds fail without executing the engine")
  func rejectsInvalidBounds() throws {
    let spec = try ModelSpec.from(TinyModel.spec(TinyModel.queued))
    let engine = try AdmissionEngine(spec: spec, type: .float)
    defer { engine.close() }
    for (frames, resets) in [(0, [Int]()), (129, []), (12, [-1]), (12, [12])] {
      #expect(throws: HostError.self) {
        _ = try EngineAdmission.capture(engine: engine, spec: spec, frames: frames, resetAt: resets)
      }
    }
    #expect(engine.runs == 0)
  }

  @Test("Incompatible recurrent types and equal-count shapes fail before state binding", arguments: [false, true])
  func rejectsStateMismatch(typeMismatch: Bool) throws {
    let spec = try ModelSpec.from(TinyModel.spec(TinyModel.stateful))
    let engine = try AdmissionStateEngine(spec: spec, typeMismatch: typeMismatch)
    defer { engine.close() }
    let pair = try #require(spec.statePairs.last)
    do {
      _ = try EngineAdmission.capture(engine: engine, spec: spec, frames: 12)
      Issue.record("incompatible state feedback was accepted")
    } catch let error as HostError {
      #expect(error.description == "incompatible admission state feedback \(pair.input) <- \(pair.output)")
    }
    #expect(engine.loopCalls == 0 && engine.runs == 0)
  }
}

private enum AdmissionFailure: Error, Equatable { case expected }

/// A real EngineCore allocation exercised through the production queue staging.
/// Its hidden-state slice is one, so the next frames reveal queue feedback.
private final class AdmissionEngine: EngineCore, @unchecked Sendable {
  private let spec: ModelSpec
  private let type: ElementType
  private let failAt: Int?
  private let nonfiniteAt: Int?
  private(set) var runs = 0

  init(spec: ModelSpec, type: ElementType, failAt: Int? = nil, nonfiniteAt: Int? = nil) throws {
    self.spec = spec
    self.type = type
    self.failAt = failAt
    self.nonfiniteAt = nonfiniteAt
    let inputs = spec.inputShapes.map { TensorSpec(name: $0.name, type: .float16, shape: $0.shape) }
    let output = TensorSpec(name: ModelConstants.drivingOutput, type: type, shape: [1, spec.outputCount])
    try super.init(inputs: Dictionary(uniqueKeysWithValues: inputs.map { ($0.name, $0) }), outputs: [output.name: output])
  }

  override func execute() throws {
    runs += 1
    if runs == failAt { throw AdmissionFailure.expected }
    var values = [Float](repeating: 1, count: spec.outputCount)
    let image = hostInput("img")!.assumingMemoryBound(to: UInt16.self)
    values[0] = Float(Float16(bitPattern: image[inputs["img"]!.count - 1]))
    let history = hostInput("features_buffer")!.assumingMemoryBound(to: UInt16.self)
    values[1] = (0..<inputs["features_buffer"]!.count).reduce(Float(0)) {
      $0 + Float(Float16(bitPattern: history[$1]))
    }
    if runs == nonfiniteAt { values[0] = .nan }
    let destination = buffer(ModelConstants.drivingOutput, parity: parity)!
    values.withUnsafeBytes { Stage.store(f32: $0.baseAddress!, count: values.count, into: destination, as: type) }
  }
}

private final class AdmissionStateEngine: EngineCore, @unchecked Sendable {
  private(set) var loopCalls = 0
  private(set) var runs = 0

  init(spec: ModelSpec, typeMismatch: Bool) throws {
    let target = spec.statePairs.last!.output
    let inputs = spec.inputShapes.map { TensorSpec(name: $0.name, type: .float, shape: $0.shape) }
    let outputs = spec.outputShapes.map { entry in
      let changed = entry.name == target
      return TensorSpec(
        name: entry.name, type: changed && typeMismatch ? .float16 : .float,
        shape: changed && !typeMismatch ? [entry.count] : entry.shape)
    }
    try super.init(
      inputs: Dictionary(uniqueKeysWithValues: inputs.map { ($0.name, $0) }),
      outputs: Dictionary(uniqueKeysWithValues: outputs.map { ($0.name, $0) }))
  }

  override func bindLoop(_ pairs: [(input: String, output: String)]) throws {
    loopCalls += 1
    try super.bindLoop(pairs)
  }

  override func execute() throws { runs += 1 }
}
