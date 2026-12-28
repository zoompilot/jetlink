import Foundation
import JetlinkKit
import JetlinkTestSupport
import Testing

@testable import JetlinkServer

@Suite("Quiet Mode's tune")
struct QuietTunerTests {
  /// A model on a GPU, by formula: part of a frame waits for memory, the rest
  /// goes with the clock, and power goes with the clock's cube or so.
  final class Bench: FrameFiller, @unchecked Sendable {
    let speed: FakeGPUSpeed
    /// ms a frame waits for memory, and works at 1020 MHz.
    let memory: Double
    let work: Double
    /// What the slowest frames take on top, and all of them with the filler.
    var tail = 1.0
    var fillCosts = 0.0
    /// The filler's rate from which the board cuts its clocks.
    var cutsFrom = 2.0
    var canFill = true
    private(set) var played: [(mhz: Int, fill: Double, paced: Bool)] = []
    private(set) var held: [Double] = []
    private var drawing = 0.0
    private var cuts = 0

    init(memory: Double, work: Double, speed: FakeGPUSpeed = FakeGPUSpeed()) {
      self.memory = memory
      self.work = work
      self.speed = speed
    }

    var scale: Double { Double(speed.now) / 1.02e9 }
    var level = 0.0

    func play(_ seconds: Double, _ paced: Bool) -> [Double] {
      played.append((speed.now / 1_000_000, level, paced))
      let frame = memory + work / scale + (level > 0 ? fillCosts : 0)
      drawing = 2 + 15 * pow(scale, 2.5)
      if level >= cutsFrom { cuts += 1 }
      return (0..<200).map { frame + ($0 % 50 == 49 ? tail : 0) }
    }

    func hold(level: Double, milliseconds: Double) {
      held.append(level)
      drawing = 2 + 25 * level * pow(scale, 2.5)
      if level >= cutsFrom { cuts += 1 }
    }

    func reading() -> PowerReading { PowerReading(board: drawing + 4, gpu: drawing, cuts: cuts) }
  }

  func tune(_ bench: Bench, power: Bool = true, clocks: Bool = true) throws -> QuietTune {
    // its engine is never used: the bench plays the frames
    let fixture = try StagingCase(frameSkip: 4)
    let engine = StagingEngine(fixture.inputs)
    let loaded = Loaded(sha256: fixture.spec.sha256, spec: fixture.spec, engine: engine, staging: try PolicyQueues(spec: fixture.spec, engine: engine))
    let reading: @Sendable () -> PowerReading? = { bench.reading() }
    let quiet = QuietHooks(speed: clocks ? bench.speed : nil, power: power ? reading : nil)
    let pace = QuietTuner.Pace(skip: 0) { _, seconds, paced in bench.play(seconds, paced) }
    return try QuietTuner(loaded: loaded, filler: bench.canFill ? bench : nil, quiet: quiet, pace: pace, log: ServerLog(category: "test")).run()
  }

  @Test("A small model goes to the slowest clock that keeps up, in three looks, with work that draws what it draws")
  func small() throws {
    // 16.4 ms at 1020 MHz, 4 of them memory's: 28.8 at 510 and 35 at 408
    let bench = Bench(memory: 4, work: 12.4)
    let tune = try tune(bench)
    #expect(tune.speed == 510_000_000)
    // 15 W of the model's to 25 at the full rate
    #expect(abs(tune.fill - 0.6) < 0.011, "\(tune.fill)")
    #expect(bench.played.filter { !$0.paced }.map(\.mhz) == [1020, 510])
    #expect(bench.speed.now == 510_000_000 && bench.level == tune.fill)
    // and it was tried as it will be used
    let last = try #require(bench.played.last)
    #expect(last.paced && last.mhz == 510 && last.fill == tune.fill)
  }

  @Test("A large model stays near the top, and one with no room to spare runs as without Quiet Mode")
  func large() throws {
    let lebowski = try tune(Bench(memory: 3, work: 27))
    #expect(lebowski.speed == 918_000_000 && lebowski.fill > 0)
    let full = Bench(memory: 3, work: 33)
    let tune = try tune(full)
    #expect(tune == .fullSpeed)
    // which one look at the fastest clock says
    #expect(full.played.map(\.mhz) == [1020] && full.held.isEmpty)
  }

  @Test("A clock whose slowest frames are too slow is given up for the next one")
  func tail() throws {
    let bench = Bench(memory: 0, work: 16.4)
    bench.tail = 4
    // 32.8 ms at 510, and 36.8 for one in fifty: seen before the work between them is tried
    #expect(try tune(bench).speed == 612_000_000)
    #expect(bench.played.filter(\.paced).map(\.mhz) == [510, 612, 612])
  }

  @Test("Work between frames that costs them time, or the board its clocks, is left out, and the clock kept")
  func costlyFill() throws {
    let slow = Bench(memory: 4, work: 12.4)
    slow.fillCosts = 1
    let first = try tune(slow)
    #expect(first.speed == 510_000_000 && first.fill == 0)
    let hungry = Bench(memory: 4, work: 12.4)
    // the most of it that the board supplies
    hungry.cutsFrom = 0.5
    let second = try tune(hungry)
    #expect(second.speed == 510_000_000 && second.fill == 0.4)
    let starved = Bench(memory: 4, work: 12.4)
    starved.cutsFrom = 0.3
    let third = try tune(starved)
    #expect(third.speed == 510_000_000 && third.fill == 0)
    let cannot = Bench(memory: 4, work: 12.4)
    cannot.canFill = false
    #expect(try tune(cannot) == QuietTune(speed: 510_000_000, fill: 0))
    #expect(cannot.held.isEmpty)
  }

  @Test("Without a power reading the rate is a guess; without the clocks only the work between frames is found")
  func withoutHardware() throws {
    #expect(try tune(Bench(memory: 4, work: 12.4), power: false).fill == QuietTuner.guess)
    let bench = Bench(memory: 4, work: 12.4)
    let tune = try tune(bench, clocks: false)
    #expect(tune.speed == nil && tune.fill > 0 && bench.speed.limits.all.isEmpty)
  }

  @Test("A lower power mode or a GPU cap is kept to, and is a tune of its own")
  func conditions() throws {
    let capped = FakeGPUSpeed(Array(FakeGPUSpeed.orin.prefix(4)), mode: "15W")
    #expect(try tune(Bench(memory: 4, work: 12.4, speed: capped)).speed == 510_000_000)
    let all = Set([capped, FakeGPUSpeed(mode: "15W"), FakeGPUSpeed(), nil].map { QuietTuner.conditions($0) })
    #expect(all.count == 4)
  }

  @Test("The step to try: measured where it was, by the line through two, and never one known to be too slow")
  func steps() {
    let steps = [300, 400, 500, 600]
    #expect(QuietTuner.slowestStep(steps, probed: [600: 20]) == 400)
    #expect(QuietTuner.slowestStep(steps, probed: [600: 20, 400: 25]) == 300)
    #expect(QuietTuner.slowestStep(steps, probed: [600: 20, 400: 25, 300: 34]) == 400)
    #expect(QuietTuner.slowestStep(steps, probed: [600: 40]) == 600)
    // at worst 36 ms at 500, which only a look can tell
    #expect(QuietTuner.slowestStep(steps, probed: [600: 30]) == 500)
    #expect(QuietTuner.slowestStep(steps, probed: [600: 30, 500: 36]) == 600)
    // readings that make no sense of a clock still give one
    #expect(QuietTuner.slowestStep(steps, probed: [600: 20, 400: 19]) == 300)
    #expect(QuietTuner.slowestStep([], probed: [0: 20]) == nil)
  }

  @Test("The rate for a model's watts, inside what was weighed at the top")
  func rate() {
    let weighed = [(rate: 0.4, watts: 8.0), (rate: 1.0, watts: 14.0)]
    #expect(abs(QuietTuner.rate(drawing: 11, weighed: weighed) - 0.7) < 1e-9)
    #expect(abs(QuietTuner.rate(drawing: 6, weighed: weighed) - 0.2) < 1e-9)
    #expect(QuietTuner.rate(drawing: 30, weighed: weighed) == 1 && QuietTuner.rate(drawing: 1, weighed: weighed) == 0.05)
    #expect(QuietTuner.rate(drawing: 30, weighed: [(0.4, 8)]) == 0.4 && QuietTuner.rate(drawing: 30, weighed: []) == QuietTuner.guess)
  }

  @Test("A run that cannot keep up any more is told from its first second or so")
  func tooSlow() {
    let fine = [Double](repeating: 30, count: 40)
    #expect(!QuietTuner.tooSlow(fine) && !QuietTuner.tooSlow(fine + [36, 36]) && !QuietTuner.tooSlow([39]))
    #expect(QuietTuner.tooSlow(fine + [36, 36, 36]) && QuietTuner.tooSlow(fine + [39]))
  }

  @Test("A sidecar's tune comes back under the conditions it was found, and a damaged one is none")
  func sidecar() throws {
    for tune in [QuietTune(speed: 510_000_000, fill: 0.71), .fullSpeed] {
      var written: [String: Any] = ["trt_version": "10.3"]
      tune.save(in: &written, under: "1 MAXN_SUPER 1020")
      let data = try JSONSerialization.data(withJSONObject: written)
      let read = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
      #expect(QuietTune(sidecar: read, under: "1 MAXN_SUPER 1020") == tune && read["trt_version"] as? String == "10.3")
      #expect(QuietTune(sidecar: read, under: "1 15W 612") == nil)
    }
    #expect(QuietTune(sidecar: [:], under: "") == nil)
    #expect(QuietTune(sidecar: ["quiet": ["fill": 7, "under": ""]], under: "") == nil)
  }
}

@Suite("Quiet Mode while a model is served")
struct QuietRunTests {
  let bench = QuietTunerTests.Bench(memory: 4, work: 12.4)
  let tune = QuietTune(speed: 510_000_000, fill: 0.6)

  func run(_ tune: QuietTune) -> QuietRun {
    QuietRun(tune, filler: bench, speed: bench.speed, log: ServerLog(category: "test"))
  }

  func serve(_ run: QuietRun, _ count: Int, late: Set<Int> = []) {
    for i in 0..<count { run.served(totalUs: late.contains(i) ? 39_000 : 30_000) }
  }

  var isQuiet: Bool { bench.level == tune.fill && bench.speed.now == tune.speed }

  @Test("Scattered late frames, and a client's first second, change nothing")
  func keepsUp() {
    let run = run(tune)
    #expect(isQuiet)
    serve(run, 260, late: [0, 1, 2, 3, 70, 120, 170, 220])
    #expect(isQuiet)
    run.hello(idle: 1)
    serve(run, 20, late: [0, 1, 2, 3])
    #expect(isQuiet && bench.speed.limits.all.count == 1)
    run.end()
    #expect(bench.speed.limits.all.last == .some(nil))
  }

  @Test("Three late frames in two seconds put the GPU at full speed for the drive, and the next drive starts quiet")
  func fallsBehind() {
    let run = run(tune)
    serve(run, 51, late: [30, 40, 50])
    #expect(bench.level == 0 && bench.speed.limits.all == [tune.speed, nil])
    serve(run, 100, late: Set(0..<100))
    // a reconnect is the same drive
    run.hello(idle: 60)
    #expect(bench.level == 0 && bench.speed.limits.all.count == 2)
    run.hello(idle: QuietRun.againAfter + 1)
    #expect(isQuiet)
  }

  @Test("A comma that hands back in its first second ends Quiet Mode for the drive too")
  func handsBackWhileSettling() {
    let run = run(tune)
    run.hello(idle: 1)
    serve(run, 5, late: [4])
    #expect(isQuiet)
    run.handedBack()
    #expect(bench.level == 0 && bench.speed.limits.all == [tune.speed, nil])
    // said once, and the rejoin that follows runs at full speed
    run.handedBack()
    run.hello(idle: 1)
    #expect(bench.level == 0 && bench.speed.limits.all.count == 2)
    run.hello(idle: QuietRun.againAfter + 1)
    #expect(isQuiet)
  }

  @Test("A model that runs as without Quiet Mode is not watched")
  func fullSpeed() {
    let run = run(.fullSpeed)
    serve(run, 100, late: Set(0..<100))
    run.handedBack()
    #expect(bench.speed.limits.all == [nil])
  }
}
