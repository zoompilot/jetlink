import Foundation
import JetlinkKit

/// The Windows app's window in words: every state, number and button in it, as
/// the Mac's views show them. `jetlink-server app` writes one as a line of
/// JSON whenever it changes; the app draws it and sends a button's `send` back
/// for `WindowState.perform`. Samples of it are in windows/Demo.
public struct WindowState: Encodable, Sendable {
  public struct Badge: Encodable, Sendable {
    let text: String
    let tone: StatusBadge.Tone
    var help: String?
  }

  public struct Button: Encodable, Sendable {
    /// Asked first, with `button` to go ahead.
    struct Confirm: Encodable, Sendable {
      let title: String
      let message: String
      let button: String
    }

    let title: String
    var help: String?
    let send: String
    var confirm: Confirm?
  }

  struct Progress: Encodable, Sendable {
    /// Nil while there is nothing to go by.
    let frac: Double?
    let text: String

    init(_ frac: Double, _ text: String) {
      self.frac = frac > 0 ? min(frac, 1) : nil
      self.text = text
    }
  }

  /// The model in use, or none.
  struct Engine: Encodable, Sendable {
    var title = "No model in use"
    var detail: String?
    var badge: Badge?
    var progress: Progress?
    var button: Button?
  }

  struct Frames: Encodable, Sendable {
    struct Stage: Encodable, Sendable {
      let title: String
      let detail: String
      let ms: Double
      let text: String
    }

    let headroom: String
    let badge: Badge
    let figures: String
    let budgetMs: Double
    let stages: [Stage]
  }

  struct Model: Encodable, Sendable {
    let name: String
    let tags: [String]
    let detail: String
    let badge: Badge?
    let progress: Progress?
    let button: Button?
    let menu: [Button]
    /// A file to show in File Explorer.
    let path: String?
  }

  struct Section: Encodable, Sendable {
    let title: String?
    let models: [Model]
  }

  /// The model in use at the comma's pace on this PC alone, as the Mac app's
  /// Benchmark has it, less the temperature: Windows gives no one reading of it.
  struct Benchmark: Encodable, Sendable {
    struct Fact: Encodable, Sendable {
      let title: String
      let text: String
    }

    /// Ten seconds of the run.
    struct Interval: Encodable, Sendable {
      let time: String
      let text: String
      /// When they were not fast enough.
      let badge: Badge?
    }

    struct Result: Encodable, Sendable {
      let title: String
      let verdict: Badge
      let detail: String
      let figures: [Fact]
      let facts: [Fact]
      let intervals: [Interval]
      /// To paste into an issue.
      let report: String
    }

    let model: String
    /// What starts a run, which `blocker` is in the way of.
    let buttons: [Button]
    let blocker: String?
    /// While one runs: how far it is, its numbers so far and what stops it.
    let progress: Progress?
    let figures: [Fact]
    let cancel: Button?
    let failure: String?
    let result: Result?
  }

  /// The window's headline.
  let summary: Badge
  let detail: String
  /// Something to do about the comma's cable or software.
  let warning: String?
  /// The action that failed last, until "clear-error".
  let error: String?
  /// The tray icon's first lines.
  let tray: [String]
  /// The PC should not sleep now.
  let keepAwake: Bool
  /// What runs the model: "TensorRT 11.3.0 on NVIDIA GeForce RTX 5070".
  let runtime: String?
  /// Nil unless the server is up.
  let engine: Engine?
  let frames: Frames?
  let benchmark: Benchmark
  /// In place of the list while it is empty.
  let placeholder: String?
  let sections: [Section]
  let disk: String
  let listWarning: Badge?
}

@MainActor
extension WindowState {
  /// `trouble` is why a comma that is plugged in cannot be reached.
  public init(run: ServerRunState, trouble: String? = nil, state: ServerViewState, models: ModelStore) {
    let (link, engine) = (state.link, state.engine)
    let connected = link.state == .connected
    let over = link.connectedMedium.map { " over \($0.title)" } ?? ""
    let (headline, tone) = StatusBadge.summary(runState: run, link: link, engine: engine)
    let small = "drives on its small model"
    let used = models.row(for: engine.sha256)
    let name = used?.displayName ?? engine.sha256.map { String($0.prefix(16)) } ?? "Unknown model"
    let preparing = engine.state == .building || engine.state == .loading
    var place = headline
    summary = Badge(text: headline, tone: tone)
    switch run {
    case .failed(let why): detail = why
    case .stopped: detail = "The comma \(small) until the server is started."
    case .starting, .stopping: detail = "The comma \(small) for now."
    case .serving where engine.state == .failed: detail = "The comma \(small) until a model is in use."
    case .serving where preparing: detail = "\(connected ? "The comma is connected\(over) and" : "The comma") \(small) until this is done."
    case .serving where connected:
      let rate = state.stats.map { ", \($0.fps.formatted(.number.precision(.fractionLength(1)))) frames a second" } ?? ""
      detail = "Connected\(over)\(rate)"
      place = "Comma connected\(over)\(rate)"
    case .serving:
      detail = "Connect the comma with a USB 3 cable. Until it connects, it \(small)."
    }
    warning = run == .serving ? trouble ?? link.connectedMedium?.advice : nil
    error = models.lastError
    benchmark = Benchmark(run: run, state: state, models: models)
    keepAwake = connected || preparing || benchmark.progress != nil

    var card = Engine()
    var line = card.title
    switch engine.state {
    case .none:
      // One click for the default model, which is what a comma nobody changed asks for.
      card.detail = "Use a model here and the comma drives with it too. Otherwise this PC downloads the comma's pick when it connects."
      if let row = models.rows.first(where: \.isDefault) {
        if case .downloading(let frac, let rate) = row.status {
          (card.title, card.progress) = (row.displayName, Progress(frac, ModelFormatting.downloadCaption(frac: frac, rateBps: rate)))
        } else if ModelStore.canUse(row) {
          card.button = WindowState.use(row, "Use \(row.displayName)", models)
        }
      }
    case .building, .loading:
      let text = ProgressRow.text(stage: engine.stage, frac: engine.frac, msg: engine.msg)
      card = Engine(
        title: name, detail: engine.msg.isEmpty ? nil : engine.msg, badge: Badge(text: headline, tone: .info), progress: Progress(engine.frac, text))
      line = "\(name), \(text)"
    case .ready:
      card = Engine(title: name, detail: used.map(ModelFormatting.detailLine), badge: Badge(text: "In use", tone: .good), button: WindowState.unload)
      line = "In use: \(name)"
    case .failed:
      card = Engine(
        title: name, detail: engine.detail, badge: Badge(text: "Failed", tone: .bad), button: used.map { WindowState.use($0, "Try again", models) })
      line = headline
    }
    self.engine = run == .serving ? card : nil
    tray = run == .serving ? [place, line] : [place]

    runtime = state.server.flatMap { server in
      guard let backend = server.backend, let version = server.runtimeVersion, let device = server.device else { return nil }
      // the tag's profile, compute capability and driver are for file names
      let extras = #"^gpu-|-sm\d+$|_\d+(\.\d+){3}$"#
      let gpu = device.replacingOccurrences(of: extras, with: "", options: .regularExpression).replacingOccurrences(of: "_", with: " ")
      return "\(ModelFormatting.backendName(backend)) \(version) on \(gpu)"
    }
    frames = connected ? state.stats.map(Frames.init) : nil

    let rows = models.rows
    sections = [
      (nil, rows.filter { !$0.isLocal && !$0.isOrphan }), ("Added from this PC", rows.filter { $0.isLocal && !$0.isOrphan }),
      ("Unrecognized files", rows.filter(\.isOrphan)),
    ].compactMap { title, rows in rows.isEmpty ? nil : Section(title: title, models: rows.map { Model($0, models) }) }
    placeholder = !rows.isEmpty ? nil : run == .serving || run == .starting ? "Loading model list…" : "Start the server to load the model list."
    disk =
      models.inventory.map { ModelFormatting.diskSummary(models: $0.disk.modelsBytes, engines: $0.disk.enginesBytes, free: $0.disk.freeBytes) } ?? ""
    listWarning = models.catalog.flatMap { catalog in
      catalog.error.flatMap { $0.isEmpty ? nil : Badge(text: ModelFormatting.catalogErrorTitle(catalog), tone: .warning, help: $0) }
    }
  }

  fileprivate static let unload = Button(
    title: "Stop using model", send: "unload",
    confirm: Button.Confirm(
      title: "Stop using the model?", message: "The comma drives on its small model until a model is in use again.", button: "Stop using model"))

  fileprivate static func use(_ row: ModelRow, _ title: String, _ models: ModelStore) -> Button {
    Button(
      title: title, help: ModelFormatting.useHelp(row, device: "this PC"), send: "use \(row.id)",
      confirm: models.useNeedsConfirmation(row) ? ask(.switchModel(row), "Use model", models) : nil)
  }

  fileprivate static func ask(_ question: ModelConfirmation, _ button: String, _ models: ModelStore) -> Button.Confirm {
    Button.Confirm(title: question.title, message: question.message(rows: models.rows), button: button)
  }

  /// Does what a button's `send` says: a word, and what it is about.
  public static func perform(_ line: String, on models: ModelStore) {
    let words = line.split(separator: " ", maxSplits: 1).map(String.init)
    let row = models.rows.first { $0.id == words.last }
    switch (words.first, row) {
    case ("use", let row?): models.use(row, confirmedInterruption: true)
    case ("cancel", let row?): models.cancelDownload(row)
    case ("delete-download", let row?): models.forget(row, artifacts: false, model: true)
    case ("delete-engines", let row?): models.forget(row, artifacts: true, model: false)
    case ("unload", _): models.unload()
    case ("refresh", _): models.refreshCatalog()
    case ("import", _): models.importModel(at: URL(fileURLWithPath: words.last ?? ""))
    case ("clear-error", _): models.clearError()
    case ("benchmark", _): models.benchmark(seconds: words.last.flatMap(Double.init) ?? 60)
    case ("cancel-benchmark", _): models.cancelBenchmark()
    default: break  // a row that went while its button was pressed
    }
  }
}

extension WindowState.Frames {
  init(_ stats: StatsEvent) {
    let served = stats.servedMs
    let room = FrameBudgetView.Room(headroomMs: FrameBudgetView.budgetMs - served.p99)
    budgetMs = FrameBudgetView.budgetMs
    headroom = FrameBudgetView.headroomText(p99: served.p99)
    badge = WindowState.Badge(text: room.title, tone: room.tone)
    figures =
      "Average \(FrameBudgetView.ms(served.mean)) · P99 \(FrameBudgetView.ms(served.p99)) · Max \(FrameBudgetView.ms(served.max)) · "
      + (stats.slow == 0 ? "No slow frames" : stats.slow == 1 ? "1 slow frame" : "\(stats.slow) slow frames")
    stages = FrameStage.allCases.map {
      let ms = $0.value(stats.stagesMs)
      return Stage(title: $0.title, detail: $0.detail, ms: ms, text: FrameBudgetView.ms(ms))
    }
  }
}

extension WindowState.Benchmark {
  @MainActor
  fileprivate init(run: ServerRunState, state: ServerViewState, models: ModelStore) {
    let event = state.benchmark
    let running = event.flatMap { $0.isFinished ? nil : $0 }
    let sha256 = state.engine.state == .ready ? state.engine.sha256 : nil
    model = sha256.map { models.row(for: $0)?.displayName ?? "Unknown model \($0.prefix(16))" } ?? "None loaded"
    buttons = [
      WindowState.Button(title: "Run for 1 minute", send: "benchmark 60"),
      WindowState.Button(title: "Run for 10 minutes", help: "Shows whether it slows down as it heats up", send: "benchmark 600"),
    ]
    blocker = BenchmarkBlocker.reason(serving: run == .serving, modelLoaded: sha256 != nil, commaConnected: state.link.state == .connected)
    progress = running.map {
      WindowState.Progress(
        $0.elapsed / max($0.total, 1),
        "\(BenchmarkClock.text($0.elapsed)) of \(BenchmarkClock.text($0.total)), \($0.frames.formatted()) frames")
    }
    figures = running?.frame.map { [Self.figure("P50", $0.p50), Self.figure("P99", $0.p99)] } ?? []
    cancel = running.map { _ in WindowState.Button(title: "Cancel", send: "cancel-benchmark") }
    failure = event?.state == "failed" ? event?.detail : nil
    result = event?.report.map(Result.init)
  }

  fileprivate static func figure(_ title: String, _ ms: Double) -> Fact { Fact(title: title, text: FrameBudgetView.ms(ms)) }
}

extension WindowState.Benchmark.Result {
  fileprivate init(_ report: BenchmarkReport) {
    typealias Benchmark = WindowState.Benchmark
    let verdict = BenchmarkVerdict(report)
    title = report.cancelled ? "Result (stopped early)" : "Result"
    self.verdict = WindowState.Badge(text: verdict.title, tone: verdict.tone)
    detail = verdict.detail(report)
    // no frames, no numbers: zeros would read as fast
    let measured = report.frames > 0
    figures =
      measured
      ? [Benchmark.figure("P99", report.frame.p99), Benchmark.figure("Max", report.frame.max), Benchmark.figure("Mean", report.frame.mean)] : []
    facts =
      [Benchmark.Fact(title: "Frames", text: "\(report.frames.formatted()) in \(BenchmarkClock.text(report.seconds))")]
      + (measured
        ? [
          Benchmark.Fact(title: "Over 50 ms", text: report.over50.formatted()),
          Benchmark.Fact(title: "Over 35 ms", text: report.over35.formatted()),
          Benchmark.Fact(title: "Model alone", text: "\(FrameBudgetView.ms(report.accelerator.mean)) mean"),
        ] : [])
    // one window says no more than the result
    intervals =
      report.windows.count < 2
      ? []
      : report.windows.map {
        let verdict = BenchmarkVerdict(p99: $0.frame.p99)
        return Benchmark.Interval(
          time: BenchmarkClock.text(Double($0.startSecond)), text: "P99 \(FrameBudgetView.ms($0.frame.p99))",
          badge: verdict == .good ? nil : WindowState.Badge(text: verdict.title, tone: verdict.tone))
      }
    self.report = report.text
  }
}

extension WindowState.Model {
  @MainActor
  fileprivate init(_ row: ModelRow, _ models: ModelStore) {
    typealias Badge = WindowState.Badge
    typealias Progress = WindowState.Progress
    let file = row.modelFile(in: models.inventory)
    name = row.displayName
    tags = (row.isDefault ? ["Default"] : []) + (row.isRequestedByComma ? ["Comma"] : [])
    detail = ModelFormatting.detailLine(row)
    path = file ?? row.preparedFor.first?.path
    var button = ModelStore.canUse(row) ? WindowState.use(row, "Use model", models) : nil
    var (badge, progress): (Badge?, Progress?) = (nil, nil)
    switch row.status {
    case .unresolved: badge = Badge(text: models.catalog == nil ? "Checking…" : "Unavailable", tone: .neutral)
    case .downloading(let frac, let rate):
      progress = Progress(frac, ModelFormatting.downloadCaption(frac: frac, rateBps: rate))
      button = WindowState.Button(title: "Cancel", help: "Cancel the download", send: "cancel \(row.id)")
    case .preparing(let stage, let frac, let msg): progress = Progress(frac, ProgressRow.text(stage: stage, frac: frac, msg: msg))
    case .loaded: badge = Badge(text: "In use", tone: .good)
    case .failed(let why): badge = Badge(text: "Failed", tone: .bad, help: why)
    case .notDownloaded, .downloaded, .prepared: break
    }
    (self.button, self.badge, self.progress) = (button, badge, progress)
    var menu: [WindowState.Button] = row.status == .loaded ? [WindowState.unload] : []
    if file != nil {
      let ask = WindowState.ask(.deleteDownload(row), "Delete", models)
      menu.append(WindowState.Button(title: "Delete download…", send: "delete-download \(row.id)", confirm: ask))
    }
    if !row.preparedFor.isEmpty {
      let ask = WindowState.ask(.deleteEngines(row), "Delete", models)
      menu.append(WindowState.Button(title: "Delete prepared engines…", send: "delete-engines \(row.id)", confirm: ask))
    }
    self.menu = menu
  }
}
