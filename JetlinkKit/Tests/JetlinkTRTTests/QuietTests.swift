import Foundation
import JetlinkKit
import JetlinkTestSupport
import Testing

@testable import JetlinkServer
@testable import JetlinkTRT

@Suite("When the next frame is due")
struct FrameClockTests {
  /// `count` frames of `length` ms, each launched `jitter` off a 20 Hz beat.
  func clock(_ count: Int, length: Double = 20, jitter: (Int) -> Double = { _ in 0 }) -> FrameClock {
    var clock = FrameClock()
    for i in 0..<count {
      let at = Double(i) * 50_000 + jitter(i) * 1000
      clock.begin(at)
      clock.end(at + length * 1000)
    }
    return clock
  }

  @Test("Nothing to go by before the first frame has ended")
  func first() {
    var clock = FrameClock()
    #expect(clock.gap == nil)
    clock.begin(0)
    #expect(clock.gap == nil)
    clock.end(20_000)
    clock.begin(50_000)
    #expect(clock.gap == 30_000)
  }

  @Test("A late frame does not move the next one's time as far: the camera keeps its beat")
  func jitter() throws {
    // the last of them 3 ms late: its gap is that much shorter, near enough
    let late = try #require(clock(40) { $0 == 39 ? 3 : 0 }.gap)
    #expect(abs(late - 27_600) < 1)
    let scattered = try #require(clock(200) { [0, 1, -1, 0.5, -0.5][$0 % 5] }.gap)
    #expect(abs(scattered - 30_000) < 1000)
  }

  @Test("A pause starts a new beat, and a model with no gap has none to fill")
  func edges() throws {
    var paused = clock(10)
    paused.begin(5_123_000)
    #expect(try #require(paused.gap) == 30_000)
    #expect(clock(10, length: 49.8).gap == nil)
    #expect(clock(10, length: 70).gap == nil)
  }

  @Test("A model that got slower is taken at its new time")
  func slower() throws {
    var clock = clock(10)
    clock.begin(500_000)
    clock.end(530_000)
    #expect(try #require(clock.gap) == 20_000)
  }
}

#if JL_TRT_FAKE
  import CTrt

  /// Quiet Mode on the fake shim, which checks that the filler waits for a
  /// recorded event and finds its stop bytes clear. What it does on a GPU
  /// needs one: jl_trt_filler_create tests that where it runs.
  @Suite("The work between frames")
  struct QuietTests {
    let tmp: TemporaryDirectory
    let trt: TensorRT

    init() throws {
      tmp = try TemporaryDirectory()
      trt = try fakeTensorRT()
    }

    func load(_ plan: URL? = nil, quiet: Bool = true, fill: Double = 0.6, timing: Bool = false) throws -> TrtEngine {
      let engine = try TrtEngine(plan: plan ?? tmp.file("model.plan", fakePlan(defaultLines)), trt: trt, gpuTiming: timing, quiet: quiet)
      try engine.loopState([(input: "state", output: "next_state")])
      engine.setInput("x", [1, 2, 3, 4, 5, 6, 7, 8])
      engine.filler?.level = fill
      return engine
    }

    var shape: jl_trt_shape {
      var shape = jl_trt_shape()
      jl_trt_fake_last_shape(trt.handle, &shape)
      return shape
    }

    @Test("Off, the engine is as it was: no filler, no memset in the frame")
    func notAskedFor() throws {
      let engine = try load(quiet: false)
      #expect(engine.filler == nil)
      _ = try engine.warm()
      engine.resetState()
      try engine.run()
      let before = trt.work
      try engine.run()
      let frame = zip(trt.work, before).map { $0 - $1 }
      #expect(frame == [1, 1, 1, 0, 1, 1])
      #expect(trt.stats.fills == 0)
      engine.close()
      #expect(trt.live.allSatisfy { $0 == 0 }, "\(trt.live)")
    }

    @Test("A frame clears the filler away and lets the next one in, and its numbers stay the same", arguments: [false, true])
    func frames(timing: Bool) throws {
      let engine = try load(timing: timing)
      #expect(engine.filler?.level == 0.6)
      _ = try engine.warm()
      // the warm-up's runs are not a stream's frames
      #expect(trt.stats.fills == 0)
      engine.resetState()
      try engine.run()
      // the first says how long a frame is: nothing to go by yet
      #expect(trt.stats.fills == 0)
      #expect(engine.floats("y") == (1...8).map { Float($0) })
      let before = trt.stats
      for k in 1..<4 {
        try engine.run()
        #expect(engine.floats("y") == (1...8).map { Float($0 + k) })
      }
      let after = trt.stats
      #expect(after.fills == 3)
      // the two marks around the model, inside its graph
      #expect(after.memsets - before.memsets == 6 && after.graph_launches - before.graph_launches == 3)
      #expect(abs(shape.high - 0.6) < 1e-6 && shape.ramp == 10_000 && shape.hold == 10_000)
      #expect(shape.gap > 40_000 && shape.gap <= 50_000)
      engine.close()
      #expect(trt.live.allSatisfy { $0 == 0 }, "\(trt.live)")
    }

    @Test("At no rate it launches nothing, and a rate counts from the next frame")
    func rates() throws {
      let engine = try load(fill: 0)
      _ = try engine.warm()
      for _ in 0..<3 { try engine.run() }
      #expect(engine.filler != nil && trt.stats.fills == 0)
      engine.filler?.level = 0.5
      try engine.run()
      #expect(trt.stats.fills == 1 && shape.high == 0.5)
      engine.filler?.level = 0
      try engine.run()
      #expect(trt.stats.fills == 1)
      engine.close()
    }

    @Test("A split plan: the trunk clears the filler away, and only the policy lets it back")
    func split() throws {
      let engine = try load(fakeSplitPlan(in: tmp))
      _ = try engine.warm()
      engine.resetState()
      try engine.run()
      for k in 1..<4 {
        #expect(try engine.runAhead())
        try engine.run()
        #expect(engine.floats("y") == (1...8).map { Float($0 + k) })
      }
      #expect(trt.stats.fills == 3)
      engine.close()
      #expect(trt.live.allSatisfy { $0 == 0 }, "\(trt.live)")
    }

    @Test("A GPU that cannot do it runs the model without, and leaves nothing behind")
    func unavailable() throws {
      trt.fail("filler_create", code: Int32(JL_TRT_UNAVAILABLE), "the GPU's timer does not count nanoseconds")
      let engine = try load()
      #expect(engine.filler == nil)
      _ = try engine.warm()
      try engine.run()
      engine.close()
      #expect(trt.live.allSatisfy { $0 == 0 }, "\(trt.live)")
    }

    @Test("A filler that stops working never fails a frame", arguments: ["stream_wait", "filler_launch"])
    func refused(call: String) throws {
      let engine = try load()
      _ = try engine.warm()
      engine.resetState()
      try engine.run()
      trt.fail(call, code: Int32(JL_TRT_CUDA_ERROR))
      for k in 1..<4 {
        try engine.run()
        #expect(engine.floats("y") == (1...8).map { Float($0 + k) })
      }
      #expect(trt.stats.fills == 0)
      engine.close()
      #expect(trt.live.allSatisfy { $0 == 0 }, "\(trt.live)")
    }

    @Test("Without a graph the marks are enqueued with each frame")
    func noGraph() throws {
      let engine = try load()
      trt.fail("capture_begin", code: Int32(JL_TRT_CUDA_ERROR))
      _ = try engine.warm()
      #expect(!engine.graphCaptured)
      for _ in 0..<3 { try engine.run() }
      #expect(trt.stats.fills == 2)
      engine.close()
      #expect(trt.live.allSatisfy { $0 == 0 }, "\(trt.live)")
    }

    @Test("The load alone is held in pieces")
    func hold() throws {
      let engine = try load()
      _ = try engine.warm()
      try #require(engine.filler).hold(level: 0.75, milliseconds: 120)
      #expect(trt.stats.fills == 3)
      #expect(shape.high == 0.75 && shape.ramp == 0 && shape.gap == 20_000 && shape.hold == 0)
      engine.close()
    }

    // MARK: through the host

    static let steps = [306, 612, 1020].map { $0 * 1_000_000 }

    struct Bench {
      let host: EngineHost
      let artifact: URL
      let clocks: FakeGPUSpeed
      let progress = Recorded<Event>()
      var tuned: Bool { progress.all.contains { $0.stage == "quiet" } }
    }

    /// The model got ready in Quiet Mode, its frames run on the fake but
    /// taking 10 ms each; built the first time.
    func ready(quiet: Bool = true, clocks: FakeGPUSpeed = FakeGPUSpeed(steps)) throws -> Bench {
      trt.setBuild(tinyPlanLines)
      let backend = TrtBackend(trt: trt, quiet: quiet, available: { 1 << 30 })
      let cache = try ServerCache(root: tmp.url, backend: backend)
      let request = try tinyRequest(cache)
      let hooks = ServerHooks(quiet: quiet ? QuietHooks(speed: clocks, power: { PowerReading(board: 15, gpu: 9) }) : nil)
      let bench = Bench(host: EngineHost(cache: cache, hooks: hooks), artifact: cache.entry(request).path, clocks: clocks)
      bench.host.quietPace = QuietTuner.Pace(probe: 0.05, hold: 0.05, alone: 0.35, frames: 0.6, skip: 0) { tuner, seconds, paced in
        try tuner.frames(seconds: seconds, paced: paced).map { _ in 10 }
      }
      bench.host.subscribe { if case .progress(let stage, let frac, let msg) = $0 { bench.progress.append(Event(stage, frac, msg)) } }
      _ = bench.host.request(request, session: nil)
      #expect(bench.host.settles(timeout: 60) && bench.host.snapshot().state == .ready, "\(bench.host.snapshot().detail)")
      return bench
    }

    @Test("A model is tuned before it is ready, once: the next load goes straight to what was found")
    func tunedOnce() throws {
      let first = try ready()
      let quiet = try #require(first.host.snapshot().quiet)
      #expect(quiet.speed == 306_000_000 && quiet.fill > 0)
      #expect(first.tuned && first.progress.all.filter { $0.stage == "quiet" }.allSatisfy { $0.frac < 1 && $0.msg.hasPrefix("optimizing for Quiet Mode") })
      #expect(first.progress.wait { $0.last?.stage == "load" })
      #expect(first.clocks.holds.all == [true, false] && first.clocks.limits.all.last == quiet.speed)
      let sidecar = Artifact.sidecar(first.artifact)
      #expect(QuietTune(sidecar: sidecar, under: QuietTuner.conditions(first.clocks)) == quiet && sidecar["trt_version"] != nil && sidecar["spec"] != nil)
      // a build has the GPU's full speed again
      first.host.unload()
      #expect(first.clocks.limits.all.last == .some(nil))
      first.host.close()

      let second = try ready()
      #expect(!second.tuned && second.host.snapshot().quiet == quiet)
      #expect(second.clocks.limits.all == [quiet.speed] && second.clocks.holds.all.isEmpty)
      second.host.close()

      // another power mode is another tune
      let third = try ready(clocks: FakeGPUSpeed(Self.steps, mode: "15W"))
      #expect(third.tuned)
      third.host.close()
      #expect(trt.live.allSatisfy { $0 == 0 }, "\(trt.live)")
    }

    @Test("Without Quiet Mode nothing is tuned and the clocks are left alone")
    func off() throws {
      let bench = try ready(quiet: false)
      #expect(!bench.tuned && bench.host.snapshot().quiet == nil)
      bench.host.close()
      #expect(bench.clocks.limits.all.isEmpty && bench.clocks.holds.all.isEmpty)
    }

    @Test("A tune the GPU breaks in fails the load; one that only goes wrong leaves the model at full speed")
    func failures() throws {
      trt.fail("filler_launch", code: Int32(JL_TRT_CUDA_ERROR))
      let bench = try ready()
      #expect(bench.host.snapshot().quiet == .fullSpeed)
      #expect(bench.clocks.limits.all.last == .some(nil))
      #expect(QuietTune(sidecar: Artifact.sidecar(bench.artifact), under: QuietTuner.conditions(bench.clocks)) == nil, "the next load tries again")
      bench.host.close()
    }
  }
#endif
