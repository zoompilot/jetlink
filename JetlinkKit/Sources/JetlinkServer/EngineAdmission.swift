import Foundation

/// A bounded, deterministic comparison run on an unpublished engine. The caller
/// holds it exclusively and closes it before loading the next engine; this
/// helper neither publishes a result nor changes the artifact or host's engine.
package enum EngineAdmission {
  package struct Capture: Sendable {
    package let outputs: [[Float]]
    package let slices: [(name: String, range: Range<Int>)]
    /// Wall time around engine.run(), excluding input generation and staging.
    package let runNanoseconds: [UInt64]
    /// Staging, run, output conversion, finite check and feedback retention.
    package let totalNanoseconds: [UInt64]
  }

  /// Frame indices and noise restart at zero for every capture. A reset occurs
  /// before the named frame without restarting the deterministic input stream.
  /// Timings include the first run; the caller must treat cold-start cost and
  /// sustained device qualification separately from this admission sample.
  package static func capture(
    engine: any Engine, spec: ModelSpec, frames: Int, resetAt: [Int] = [],
    progress: ((Int, Int) -> Void)? = nil
  ) throws -> Capture {
    guard frames > 0, frames <= 128,
      resetAt.allSatisfy({ (0..<frames).contains($0) })
    else { throw HostError.failed("engine admission needs 1...128 frames and reset indices within the run") }
    guard spec.warpedShape.count == 4, spec.warpedShape.allSatisfy({ $0 > 0 }),
      spec.packedCount > 0, spec.outputCount > 0
    else { throw HostError.failed("engine admission requires a fixed image, packed input and driving output") }
    try checkShapes(engine, spec: spec)
    // StateLoop binds each next-state output to its input's allocation. Counts
    // alone are insufficient: a different type or shape may overrun that buffer
    // or change the recurrent contract before a comparison can reject it.
    for pair in spec.statePairs {
      guard let input = engine.inputs[pair.input], let output = engine.outputs[pair.output],
        input.type == output.type, input.shape == output.shape, input.byteCount == output.byteCount
      else { throw HostError.failed("incompatible admission state feedback \(pair.input) <- \(pair.output)") }
    }
    guard let output = engine.outputs[ModelConstants.drivingOutput],
      output.type == .float || output.type == .float16,
      let pointer = engine.output(ModelConstants.drivingOutput)
    else { throw HostError.failed("the admission engine's driving output is not available as float") }
    let staging = try Staging.forModel(spec, engine: engine)
    staging.reset()
    // Admission changes the temporary engine's state. Leave it reset on every
    // exit, including a failed run or a nonfinite output, never partly advanced.
    defer { staging.reset() }
    let resets = Set(resetAt)
    var noise = SplitMix(seed: 0)
    var outputs: [[Float]] = []
    var runNanoseconds: [UInt64] = [], totalNanoseconds: [UInt64] = []
    outputs.reserveCapacity(frames)
    runNanoseconds.reserveCapacity(frames)
    totalNanoseconds.reserveCapacity(frames)
    progress?(0, frames)
    for i in 0..<frames {
      try Task.checkCancellation()
      if resets.contains(i) { staging.reset() }
      let warped = ProbeFrames.warped(spec, frame: i, noise: &noise)
      let packed = ProbeFrames.packed(spec, frame: i)
      var converted = [Float](repeating: 0, count: spec.outputCount)
      let started = DispatchTime.now().uptimeNanoseconds
      try warped.withUnsafeBytes { image in
        try packed.withUnsafeBytes { scalars in
          try staging.stage(warped: image.baseAddress!, packed: scalars.baseAddress!)
        }
      }
      let runStarted = DispatchTime.now().uptimeNanoseconds
      try engine.run()
      let runTime = DispatchTime.now().uptimeNanoseconds - runStarted
      converted.withUnsafeMutableBytes { destination in
        if output.type == .float16 {
          Convert.f16ToF32(pointer, destination.baseAddress!, count: spec.outputCount)
        } else {
          destination.baseAddress!.copyMemory(from: pointer, byteCount: spec.outputCount * 4)
        }
      }
      guard converted.allSatisfy(\.isFinite) else {
        throw HostError.failed("frame \(i) of engine admission was not finite")
      }
      staging.keep(outputs: pointer, type: output.type)
      totalNanoseconds.append(DispatchTime.now().uptimeNanoseconds - started)
      runNanoseconds.append(runTime)
      outputs.append(converted)
      progress?(i + 1, frames)
    }
    return Capture(
      outputs: outputs, slices: spec.outputSlices.map { ($0.name, $0.range(in: spec.outputCount)) },
      runNanoseconds: runNanoseconds, totalNanoseconds: totalNanoseconds)
  }
}
