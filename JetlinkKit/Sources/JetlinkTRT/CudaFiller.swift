import CTrt
import Foundation
import JetlinkKit
import JetlinkServer

/// The GPU's work between a 20 Hz stream's frames: it starts at `level` behind
/// one, eases down to nothing and is back up when the next is due, so a
/// Jetson's power does not step with each and its inductors stay quiet.
///
/// The frames keep their time because the two take turns, and the GPU itself
/// hands over between them, within microseconds. A frame sets the filler's
/// stop bytes on its own stream ahead of its model, and the filler, which looks
/// at them every microsecond, is gone before the model is under way. Behind
/// the model the frame clears them and records `ended`, which the filler for
/// the next gap waits for on a stream of its own. So the host adds no wait of
/// its own, and nothing polls between frames: each frame launches one filler,
/// which follows the shape by the GPU's timer and ends by itself when no frame
/// comes. A thread that filled the gap from the host would leave it tens of
/// microseconds late, and that step alone undoes most of the good.
final class CudaFiller: FrameFiller {
  /// How long it takes down and up again, and waits at its top for a frame
  /// that is late, in microseconds. Longer is quieter by less and less: past
  /// this the two meet in most models' gaps.
  static let ramp = 10_000.0
  static let hold = 10_000.0

  /// Beside a frame: a share of the tensor cores' full rate, 0 for none.
  var level = 0.0
  private let trt: TensorRT
  private let stream: OpaquePointer
  private let filler: OpaquePointer
  private let stop: jl_trt_dptr
  /// Recorded by each frame behind its model.
  private let ended: OpaquePointer
  /// With --gpu-timing: how long the GPU's handover takes, from `ended` to the
  /// filler's stream being past it.
  private let handover: GPUTiming?
  private var clock = FrameClock()
  private var failed = false
  private let log: ServerLog

  /// Nil, with the reason logged, where the GPU cannot do it: the engine then
  /// runs without.
  static func make(_ trt: TensorRT, timing: Bool = false, log: ServerLog) -> CudaFiller? {
    let h = trt.handle
    var stream: OpaquePointer?
    var filler: OpaquePointer?
    var ended: OpaquePointer?
    do {
      // behind the frames' stream, which has the highest priority
      try trt.check { jl_trt_stream_create_priority(h, 0, &stream, $0, $1) }
      try trt.check { jl_trt_event_create(h, timing ? 0 : UInt32(JL_TRT_EVENT_DISABLE_TIMING), &ended, $0, $1) }
      try trt.check { jl_trt_filler_create(h, stream, &filler, $0, $1) }
      let handover = timing ? try GPUTiming(trt, "handover from frame to filler", from: ended, unit: "us", perMs: 1000) : nil
      return CudaFiller(trt, stream: stream!, filler: filler!, ended: ended!, handover: handover, log: log)
    } catch {
      jl_trt_filler_destroy(h, filler)
      jl_trt_event_destroy(h, ended)
      jl_trt_stream_destroy(h, stream)
      log.warning("no work between frames: \(error)")
      return nil
    }
  }

  private init(_ trt: TensorRT, stream: OpaquePointer, filler: OpaquePointer, ended: OpaquePointer, handover: GPUTiming?, log: ServerLog) {
    self.trt = trt
    self.stream = stream
    self.filler = filler
    self.ended = ended
    self.handover = handover
    self.log = log
    stop = jl_trt_filler_stop(filler)
    var blocks: Int32 = 0
    var cycles: Int32 = 0
    jl_trt_filler_info(filler, &blocks, &cycles)
    log.info("work between frames is ready: \(blocks) blocks, \(cycles) cycles a round")
  }

  // MARK: a frame's own part of it, on its stream and in its graph

  /// Ahead of the model.
  func clear(_ frame: OpaquePointer?) throws(TrtError) {
    try trt.check { jl_trt_memset(trt.handle, stop, 1, Int(JL_TRT_FILLER_STOP_BYTES), frame, $0, $1) }
  }

  /// Behind it, ahead of the outputs' copies: 5 dB of the noise are in a wait
  /// for those, by calculation.
  func release(_ frame: OpaquePointer?, capturing: Bool) throws(TrtError) {
    try trt.check { jl_trt_memset(trt.handle, stop, 0, Int(JL_TRT_FILLER_STOP_BYTES), frame, $0, $1) }
    try trt.check { jl_trt_event_record(trt.handle, ended, frame, capturing ? UInt32(JL_TRT_RECORD_EXTERNAL) : 0, $0, $1) }
  }

  // MARK: the host's part, around a frame

  /// A frame is about to be launched.
  func frameBegins() {
    try? handover?.begin(trt, stream: nil, log: log)
    clock.begin(CudaFiller.now())
  }

  /// It is launched, all of it: the filler for the gap behind it goes in
  /// line. A refusal turns this off and never fails the frame.
  func fill() {
    guard !failed, level > 0, let gap = clock.gap else { return }
    var wanted = jl_trt_shape(high: Float(level), ramp: Float(CudaFiller.ramp), gap: Float(gap), hold: Float(CudaFiller.hold))
    let h = trt.handle
    do {
      try trt.check { jl_trt_stream_wait(h, stream, ended, $0, $1) }
      try handover?.end(trt, stream: stream)
      try trt.check { jl_trt_filler_launch(h, filler, &wanted, stream, $0, $1) }
    } catch {
      failed = true
      log.warning("the work between frames stopped: \(error)")
    }
  }

  /// Its outputs are home.
  func frameEnds() {
    clock.end(CudaFiller.now())
  }

  /// `level` and nothing else, for about `milliseconds`: waited for.
  func hold(level: Double, milliseconds: Double) throws(TrtError) {
    let piece = 50_000.0
    var left = milliseconds * 1000
    while left > 0 {
      var steady = jl_trt_shape(high: Float(level), ramp: 0, gap: Float(min(left, piece)), hold: 0)
      try trt.check { jl_trt_filler_launch(trt.handle, filler, &steady, stream, $0, $1) }
      left -= piece
    }
    try trt.check { jl_trt_stream_sync(trt.handle, stream, $0, $1) }
  }

  /// Ends what runs and frees it, while the handle is alive. `frame` is the
  /// frames' stream, idle by now.
  func close(_ frame: OpaquePointer?) {
    let h = trt.handle
    try? clear(frame)
    _ = jl_trt_stream_sync(h, frame, nil, 0)
    _ = jl_trt_stream_sync(h, stream, nil, 0)
    flushTiming()
    handover?.destroy(trt)
    jl_trt_filler_destroy(h, filler)
    jl_trt_event_destroy(h, ended)
    jl_trt_stream_destroy(h, stream)
  }

  func flushTiming() {
    handover?.flush(trt, log: log)
  }

  private static func now() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1000
  }
}

/// When the next frame is due, in microseconds. The comma's camera runs at 20
/// Hz to within a few parts in a million, and what reaches here is that and
/// the link's jitter, so the beat is kept and each frame only nudges it.
struct FrameClock {
  static let period = 1_000_000 / Double(ModelConstants.runFrequency)
  /// A frame this far off the beat starts a new one.
  static let slack = 10_000.0
  /// How far one frame moves the beat, and the frames' own length.
  static let nudge = 0.2
  /// A gap shorter than this is left alone.
  static let least = 500.0

  private var began: Double?
  private var due: Double?
  /// From a frame's launch to its outputs.
  private var length: Double?

  mutating func begin(_ now: Double) {
    let beat = due.map { abs(now - $0) < FrameClock.slack ? $0 + (now - $0) * FrameClock.nudge : now } ?? now
    began = now
    due = beat + FrameClock.period
  }

  mutating func end(_ now: Double) {
    guard let began else { return }
    let took = now - began
    // another model, or another clock speed: not a frame that was a little slow
    length = length.map { abs(took - $0) < $0 / 4 ? $0 + (took - $0) * FrameClock.nudge : took } ?? took
  }

  /// From this frame's end to the next one's start, as far as anyone can
  /// tell; nil for the first frame, and for a model that leaves no gap.
  var gap: Double? {
    guard let began, let due, let length else { return nil }
    let gap = due - began - length
    return gap >= FrameClock.least ? gap : nil
  }
}
