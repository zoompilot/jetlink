import Foundation
import JetlinkKit
import JetlinkRegistry

/// Finds how quietly a model can run and still keep up: Quiet Mode's step
/// between loading a model and serving it, once for each.
///
/// The noise is the step in power at each end of a frame. So the GPU goes to
/// the slowest clock that leaves every frame its time, which makes the step
/// smaller and saves power, and works a little between frames, which smooths
/// what is left of it (`FrameFiller`). That work has to draw what the model
/// draws, or it ends in a step of its own, so the two are weighed against each
/// other. Then the model runs at the comma's pace, just as it will on the
/// road, and only what keeps up there is used.
struct QuietTuner {
  /// Seconds each part takes, and what plays the frames.
  struct Pace {
    /// The model back to back at one clock.
    var probe = 1.2
    /// The work between frames alone, at one rate.
    var hold = 1.0
    /// The model at 20 Hz without that work, and then with it.
    var alone = 2.0
    var frames = 10.0
    /// Left out of a power reading at its start.
    var skip = 0.3
    /// The model's frames for some seconds, at the comma's pace or one after
    /// the other: each one's time in ms. A test's do not depend on how busy
    /// its computer is.
    var play: (_ tuner: QuietTuner, _ seconds: Double, _ paced: Bool) throws -> [Double] = { try $0.frames(seconds: $1, paced: $2) }

    /// For a model whose first clocks tried are right.
    var total: Double { 3 * probe + Double(QuietTuner.rates.count) * hold + alone + frames }
  }

  /// What the comma and the link add to the server's share of a frame, and the
  /// age past which the comma no longer uses one, in ms (docs/backends.md).
  static let link = 8.0
  static let tooOld = 46.0
  /// The slowest a frame may be here.
  static let slowest = tooOld - link
  /// And 99 of 100: the line a benchmark counts against.
  static let p99 = 35.0
  /// An ordinary frame's time to look for a clock with: the slow ones take a
  /// little more.
  static let aim = 33.5
  /// What the work between frames may add to an ordinary one.
  static let added = 0.5
  /// The rates it is weighed at, and the one used where nothing reads power.
  static let rates = [0.4, 1.0]
  static let guess = 0.6
  /// How often the comma's pace is tried before the model runs as without
  /// Quiet Mode.
  static let tries = 3
  /// Changes when what a tune finds would no longer be right.
  static let version = 1

  let loaded: Loaded
  let filler: (any FrameFiller)?
  let quiet: QuietHooks
  let pace: Pace
  let log: ServerLog
  private let input: FrameInput

  init(loaded: Loaded, filler: (any FrameFiller)?, quiet: QuietHooks, pace: Pace, log: ServerLog) {
    self.loaded = loaded
    self.filler = filler
    self.quiet = quiet
    self.pace = pace
    self.log = log
    input = FrameInput(loaded.spec)
  }

  /// What a tune depends on besides the model.
  static func conditions(_ speed: (any GPUSpeed)?) -> String {
    "\(version) \(speed?.mode ?? "") \(speed?.steps.last ?? 0)"
  }

  // MARK: deciding

  /// The slowest of `steps` at which an ordinary frame takes `aim` or less:
  /// measured where `probed` has it, else by a line through what was. Part of
  /// a frame waits for memory, which does not slow with the GPU, so one
  /// reading can only say how slow a clock might be at worst, and does not
  /// rule out the one below. The fastest when none will do.
  static func slowestStep(_ steps: [Int], probed: [Int: Double]) -> Int? {
    let known = probed.sorted { $0.key < $1.key }
    guard let first = known.first else { return steps.last }
    var fixed = 0.0
    var work = first.value * Double(first.key)
    if known.count > 1 {
      let (a, b) = (known[0], known[1])
      let slope = (a.value - b.value) / (1 / Double(a.key) - 1 / Double(b.key))
      if slope > 0, slope < work {
        work = slope
        fixed = a.value - slope / Double(a.key)
      }
    }
    let step = steps.first { probed[$0] ?? (fixed + work / Double($0)) <= aim } ?? steps.last
    if known.count == 1, step == steps.last, first.value <= aim, let below = steps.dropLast().last { return below }
    return step
  }

  /// The rate that draws `target` watts, on the line through the ones weighed.
  static func rate(drawing target: Double, weighed: [(rate: Double, watts: Double)]) -> Double {
    guard let first = weighed.first, let last = weighed.last else { return guess }
    guard last.watts > first.watts else { return first.rate }
    let rate = first.rate + (target - first.watts) / (last.watts - first.watts) * (last.rate - first.rate)
    // none above the highest one weighed: the board may not supply it
    return min(last.rate, max(0.05, rate))
  }

  /// Whether 10 s of frames that start like this cannot keep up: no need to
  /// play the rest.
  static func tooSlow(_ ms: [Double]) -> Bool {
    // enough of them to say what an ordinary one takes
    ms.count >= 20 && (ms.contains { $0 > slowest } || ms.lazy.filter { $0 > p99 }.count >= 3)
  }

  enum Verdict: Equatable {
    case keepsUp
    /// The work between frames costs them time, or the board its clocks.
    case withoutFill
    case faster
  }

  /// `alone` is the ordinary frame without the work between them.
  static func verdict(_ frame: BenchmarkStats, alone: Double, fill: Double, cuts: Int) -> Verdict {
    if fill > 0, cuts > 0 || frame.p50 > alone + added { return .withoutFill }
    return frame.p99 > p99 || frame.max > slowest ? .faster : .keepsUp
  }

  // MARK: measuring

  /// About 20 seconds. Leaves the clock and the filler where it last had them.
  func run() throws -> QuietTune {
    filler?.level = 0
    let steps = quiet.speed?.steps ?? []
    let top = steps.last ?? 0

    // the clock: a few seconds, most of the steps never tried
    var probed: [Int: Double] = [:]
    var draws: [Int: PowerReading] = [:]
    var step = top
    repeat {
      quiet.speed?.limit(step, wait: true)
      let (ms, power) = try metered { try pace.play(self, pace.probe, false) }
      probed[step] = BenchmarkStats.of(ms).p50
      draws[step] = power
      step = QuietTuner.slowestStep(steps, probed: probed) ?? step
    } while probed[step] == nil
    log.info("quiet: a frame takes " + probed.sorted { $0.key > $1.key }.map { "\($0.value) ms at \($0.key / 1_000_000) MHz" }.joined(separator: ", "))
    if step == top, probed[top] ?? 0 > QuietTuner.p99 { return fullSpeed() }
    quiet.speed?.limit(step, wait: true)

    var fill = try filler.map { try match($0, draws[step]) } ?? 0

    // and both as the comma will have them
    for _ in 0..<QuietTuner.tries {
      switch try attempt(step, fill: fill) {
      case .keepsUp:
        return QuietTune(speed: step == top ? nil : step, fill: fill)
      case .withoutFill:
        fill = 0
      case .faster:
        guard let next = steps.first(where: { $0 > step }) else { return fullSpeed() }
        step = next
        quiet.speed?.limit(step, wait: true)
      }
    }
    return fullSpeed()
  }

  private func fullSpeed() -> QuietTune {
    log.warning("quiet: this model needs all of this computer's speed, so it runs as without Quiet Mode")
    return .fullSpeed
  }

  /// The rate at which the work between frames draws what the `model` does, at
  /// the clock as it is; 0 when the board cannot supply the least of it.
  private func match(_ filler: any FrameFiller, _ model: PowerReading?) throws -> Double {
    guard let model else { return QuietTuner.guess }
    var weighed: [(rate: Double, watts: Double)] = []
    for rate in QuietTuner.rates {
      let held = try metered { try filler.hold(level: rate, milliseconds: pace.hold * 1000) }.power
      guard let held, held.cuts == 0 else { break }
      weighed.append((rate, held.watts))
    }
    let fill = weighed.isEmpty ? 0 : round2(QuietTuner.rate(drawing: model.watts, weighed: weighed))
    let points = weighed.map { String(format: "%.1f W at %.1f", $0.watts, $0.rate) }.joined(separator: ", ")
    log.info("quiet: the model draws \(String(format: "%.1f", model.watts)) W, the work between frames \(points): rate \(fill)")
    return fill
  }

  /// The comma's pace at the clock as it is, `step`, with the work between
  /// frames at `fill`.
  private func attempt(_ step: Int, fill: Double) throws -> Verdict {
    filler?.level = 0
    let alone = fill > 0 ? try pace.play(self, pace.alone, true) : []
    var (ms, power) = (alone, PowerReading?.none)
    // a model that is late by itself is no better with more to do
    if !QuietTuner.tooSlow(alone) {
      filler?.level = fill
      (ms, power) = try metered { try pace.play(self, pace.frames, true) }
    }
    let stats = BenchmarkStats.of(ms)
    let before = BenchmarkStats.of(alone).p50
    let verdict = QuietTuner.verdict(stats, alone: before, fill: fill, cuts: power?.cuts ?? 0)
    log.info(
      "quiet: at \(step / 1_000_000) MHz and rate \(fill), \(ms.count) frames: p50 \(stats.p50) (\(before) without) p99 \(stats.p99) max \(stats.max) ms"
        + (power.map { String(format: ", %.1f W, %d power cuts", $0.board, $0.cuts) } ?? "") + ": \(verdict)")
    return verdict
  }

  /// `Pace.play` for the real one, without the first few frames.
  func frames(seconds: Double, paced: Bool) throws -> [Double] {
    loaded.staging.reset()
    var ms: [Double] = []
    let period = 1 / Double(ModelConstants.runFrequency)
    let start = ProcessInfo.processInfo.systemUptime
    var next = start
    var count = 0
    while true {
      let now = ProcessInfo.processInfo.systemUptime
      // however slow the model, there is something to go by
      if now - start >= seconds, !ms.isEmpty { return ms }
      if paced {
        if QuietTuner.tooSlow(ms) { return ms }
        if next > now { Thread.sleep(forTimeInterval: next - now) }
        next += period
      }
      let frame = try EngineHost.frame(loaded, warped: input.warped, packed: input.packed, into: &input.output)
      count += 1
      if count > EngineHost.benchmarkWarmup { ms.append(Double(frame.totalUs) / 1000) }
    }
  }

  /// `body` and what it drew, on average, with the cuts it cost; nil where
  /// nothing reads power.
  private func metered<T>(_ body: () throws -> T) throws -> (value: T, power: PowerReading?) {
    guard let read = quiet.power, let before = read() else { return (try body(), nil) }
    let readings = Locked<[PowerReading]>([])
    let from = ProcessInfo.processInfo.systemUptime + pace.skip
    // no multiple of a frame's 50 ms, so a stream's readings fall all over it
    let value = try Ticker.during(
      interval: 0.037,
      { _ in
        guard ProcessInfo.processInfo.systemUptime >= from, let now = read() else { return }
        readings.withLock { $0.append(now) }
      }, body)
    guard let after = read() else { return (value, nil) }
    let all = readings.value.isEmpty ? [after] : readings.value
    let gpu = all.compactMap(\.gpu)
    let mean = { (watts: [Double]) in watts.reduce(0, +) / Double(watts.count) }
    return (value, PowerReading(board: mean(all.map(\.board)), gpu: gpu.count == all.count ? mean(gpu) : nil, cuts: after.cuts - before.cuts))
  }
}

extension EngineHost {
  /// Quiet Mode's part of getting a model ready, before anyone is told it is:
  /// what an earlier tune found for it, or a tune. Nil without Quiet Mode.
  /// A tune that fails leaves the model at full speed, and the next load tries
  /// again; an error the GPU will not recover from is the load's.
  func makeQuiet(_ l: Loaded, entry: CacheEntry) throws -> QuietRun? {
    guard let quiet = hooks.quiet else { return nil }
    let filler = l.engine.filler
    let under = QuietTuner.conditions(quiet.speed)
    var tune = QuietTune(sidecar: Artifact.sidecar(entry.path), under: under)
    if tune == nil {
      let what = "optimizing for Quiet Mode"
      progress("quiet", 0, what)
      quiet.speed?.hold(true)
      defer { quiet.speed?.hold(false) }
      do {
        let tuner = QuietTuner(loaded: l, filler: filler, quiet: quiet, pace: quietPace, log: log)
        let found = try Ticker.during(interval: 1, Ticker.paced("quiet", what, took: quietPace.total, report: progressFn)) { try tuner.run() }
        var meta = Artifact.sidecar(entry.path)
        found.save(in: &meta, under: under)
        try Artifact.writeSidecar(entry.path, meta)
        tune = found
      } catch {
        if (error as? any FatalEngineError)?.isFatal == true { throw error }
        log.warning("quiet: could not tune this model, so it runs as without Quiet Mode: \(error)")
      }
      l.staging.reset()
      l.engine.flushTiming()
    }
    return QuietRun(tune ?? .fullSpeed, filler: filler, speed: quiet.speed, log: log)
  }
}
