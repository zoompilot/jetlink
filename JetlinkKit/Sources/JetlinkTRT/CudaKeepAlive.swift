import CTrt
import Foundation
import JetlinkServer

/// Keeps the GPU, and the power stage that feeds it, under a steady load
/// between the frames of a 20 Hz stream: the CUDA side of `MetalKeepAlive`,
/// for a different reason.
///
/// A frame on an Orin Nano is a burst of tensor-core work and then nothing
/// until the next, and a load that steps from idle to full 20 times a second
/// makes the board's power inductors audible: a chirp a frame, which the GPU
/// speed cap softens by making the step smaller. This fills the gaps instead,
/// with tensor-core work of no other use (`jl_trt_filler`) on a stream of the
/// device's lowest priority, the frame's having its highest, so the block
/// scheduler runs the frame's blocks ahead of the filler's as SMs free up.
/// A frame's kernel still waits for the filler's blocks already running, so
/// those are short (a few rounds, microseconds) and a launch is many waves of
/// them. Each launch's rounds are drawn at random around `iters`, so what is
/// left of the ripple is noise rather than a tone. Two launches stay queued, so the GPU
/// never idles between them, and the thread waits on a blocking event rather
/// than spinning.
///
/// It runs for `idleSeconds` after each frame and then stops: an idle engine
/// submits nothing. It costs power and heat, so it is off unless
/// JETLINK_TRT_KEEPALIVE=1. An experiment.
final class CudaKeepAlive: @unchecked Sendable {
  static let idleSeconds = 1.0

  /// What the environment asks for, or nil when the keep-alive is off.
  struct Settings: Equatable, CustomStringConvertible {
    /// Blocks of four warps a launch. An Orin Nano's 8 SMs hold about 96 at
    /// once: fewer leave it part idle and draw less, more make a launch
    /// several waves long, and fewer launches a second.
    var blocks = 512
    /// Rounds a block on average, each four tensor-core MMAs a warp: the
    /// latency knob, since a frame's kernel may wait for a block to finish. A
    /// launch's blocks run 0.5 to 1.5 times as many.
    var iters: UInt32 = 8
    /// MB of tiles read from memory each round, so the memory controller
    /// draws too; 0 keeps the tiles in registers.
    var tileMB = 0

    init?(_ environment: [String: String]) {
      guard environment["JETLINK_TRT_KEEPALIVE"] == "1" else { return nil }
      if let v = environment["JETLINK_TRT_KEEPALIVE_BLOCKS"].flatMap({ Int($0) }), (1...65535).contains(v) {
        blocks = v
      }
      if let v = environment["JETLINK_TRT_KEEPALIVE_ITERS"].flatMap({ UInt32($0) }), (2...1_000_000).contains(v) {
        iters = v
      }
      if let v = environment["JETLINK_TRT_KEEPALIVE_TILE_MB"].flatMap({ Int($0) }), (0...1024).contains(v) {
        tileMB = v
      }
    }

    var description: String {
      "\(blocks) blocks, \(iters) rounds" + (tileMB > 0 ? ", \(tileMB) MB of tiles" : "")
    }
  }

  let settings: Settings
  private let trt: TensorRT
  private let stream: OpaquePointer
  private let filler: OpaquePointer
  /// One per launch in flight.
  private let events: [OpaquePointer]
  private let log: ServerLog
  private let condition = NSCondition()
  private var deadline = 0.0
  private var closed = false
  private let finished = DispatchSemaphore(value: 0)

  /// Nil, with the reason logged, where the filler cannot be made (the fake
  /// shim, a driver too old for its PTX): the engine runs without it.
  static func make(_ trt: TensorRT, _ settings: Settings, log: ServerLog) -> CudaKeepAlive? {
    let h = trt.handle
    var stream: OpaquePointer?
    var filler: OpaquePointer?
    var events: [OpaquePointer] = []
    do {
      try trt.check { jl_trt_stream_create_priority(h, 0, &stream, $0, $1) }
      try trt.check { jl_trt_filler_create(h, Int32(settings.blocks), settings.tileMB << 20, stream, &filler, $0, $1) }
      let flags = UInt32(JL_TRT_EVENT_BLOCKING_SYNC | JL_TRT_EVENT_DISABLE_TIMING)
      for _ in 0..<2 {
        var event: OpaquePointer?
        try trt.check { jl_trt_event_create(h, flags, &event, $0, $1) }
        events.append(event!)
      }
    } catch {
      for event in events { jl_trt_event_destroy(h, event) }
      jl_trt_filler_destroy(h, filler)
      jl_trt_stream_destroy(h, stream)
      log.warning("keep-alive off: \(error)")
      return nil
    }
    return CudaKeepAlive(trt: trt, settings: settings, stream: stream!, filler: filler!, events: events, log: log)
  }

  private init(trt: TensorRT, settings: Settings, stream: OpaquePointer, filler: OpaquePointer, events: [OpaquePointer], log: ServerLog) {
    self.trt = trt
    self.settings = settings
    self.stream = stream
    self.filler = filler
    self.events = events
    self.log = log
    // held until close() stops it: the engine always closes what it made
    let thread = Thread { self.loop() }
    thread.name = "jetlink-cuda-keepalive"
    thread.start()
  }

  /// A frame ran: keep the load up for `idleSeconds` from now.
  func pulse() {
    condition.lock()
    if !closed {
      deadline = ProcessInfo.processInfo.systemUptime + Self.idleSeconds
      condition.signal()
    }
    condition.unlock()
  }

  /// Stops the thread, waits for its launches and frees what it made, while
  /// the handle is alive. Once only.
  func close() {
    condition.lock()
    let first = !closed
    closed = true
    condition.signal()
    condition.unlock()
    guard first else { return }
    finished.wait()
    let h = trt.handle
    _ = jl_trt_stream_sync(h, stream, nil, 0)
    for event in events { jl_trt_event_destroy(h, event) }
    jl_trt_filler_destroy(h, filler)
    jl_trt_stream_destroy(h, stream)
  }

  private func loop() {
    defer { finished.signal() }
    let h = trt.handle
    var state: UInt32 = 0x9E37_79B9
    var next = 0
    var primed = false
    while true {
      condition.lock()
      while !closed && ProcessInfo.processInfo.systemUptime >= deadline {
        condition.wait()
      }
      let stop = closed
      condition.unlock()
      if stop { return }
      // xorshift32: this launch's length, 0.5 to 1.5 times iters
      state ^= state << 13
      state ^= state >> 17
      state ^= state << 5
      let iters = settings.iters / 2 + state % (settings.iters + 1)
      do {
        try trt.check { jl_trt_filler_launch(h, filler, iters, stream, $0, $1) }
        try trt.check { jl_trt_event_record(h, events[next], stream, 0, $0, $1) }
        next ^= 1
        // the launch before this one: one stays queued while the host sleeps
        if primed {
          try trt.check { jl_trt_event_sync(h, events[next], $0, $1) }
        }
        primed = true
      } catch {
        log.warning("keep-alive stopped: \(error)")
        return
      }
    }
  }
}
