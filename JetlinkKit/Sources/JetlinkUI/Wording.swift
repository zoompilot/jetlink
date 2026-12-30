import Foundation
import JetlinkKit

// What the screens say, apart from the views that draw it: the Mac's and the
// iPhone's views have it as their own statics, and the Windows app, which has no
// SwiftUI, gets it from the server (WindowState).
#if !canImport(SwiftUI)
  public enum ByteCount {}
  public enum FrameBudgetView {}
  public enum ModelStatusLabel {}
  public enum ProgressRow {}
  public enum StatusBadge {}
#endif

extension ByteCount {
  /// "766 MB", "1.8 GB": the Finder's decimal units, one decimal at most, and
  /// no decimal at all on a whole number of units.
  public nonisolated static func string(_ bytes: Int64) -> String {
    let units = ["bytes", "KB", "MB", "GB", "TB", "PB"]
    var value = Double(bytes)
    var unit = 0
    while abs(value) >= 1000, unit < units.count - 1 {
      value /= 1000
      unit += 1
    }
    if unit == 0 {
      return "\(bytes) bytes"
    }
    var rounded = (value * 10).rounded() / 10
    if abs(rounded) >= 1000, unit < units.count - 1 {
      rounded = ((rounded / 1000) * 10).rounded() / 10
      unit += 1
    }
    let fraction = rounded == rounded.rounded() ? 0 : 1
    return "\(rounded.formatted(.number.precision(.fractionLength(fraction)))) \(units[unit])"
  }

  /// A transfer rate, "41.2 MB/s". Rates below a byte a second read as "0 bytes/s".
  public nonisolated static func rate(_ bytesPerSecond: Double) -> String {
    let clamped = bytesPerSecond.isFinite && bytesPerSecond > 0 ? bytesPerSecond : 0
    return string(Int64(clamped.rounded())) + "/s"
  }
}

extension StatusBadge {
  public enum Tone: String, Encodable, Sendable {
    case neutral, info, good, warning, bad
  }

  /// The one line that describes the whole app: what the server is doing, and
  /// then what the comma and the engine are doing when it is serving.
  public nonisolated static func summary(runState: ServerRunState, link: LinkEvent, engine: EngineEvent) -> (String, Tone) {
    switch runState {
    case .stopped:
      return ("Stopped", .neutral)
    case .starting:
      return ("Starting…", .info)
    case .stopping:
      return ("Stopping…", .neutral)
    case .failed:
      return ("Failed", .bad)
    case .serving:
      break
    }

    switch engine.state {
    case .building:
      return ("Preparing model", .info)
    case .loading:
      return ("Loading model", .info)
    case .failed:
      return ("Model failed", .bad)
    case .none, .ready:
      break
    }

    switch link.state {
    case .connected:
      return ("Comma connected", .good)
    case .waiting:
      return ("Waiting for comma", .neutral)
    case .disconnected:
      return ("Comma disconnected", .warning)
    }
  }
}

extension ProgressRow {
  /// The server's stage names in plain English.
  public nonisolated static func stageName(_ stage: String?) -> String {
    switch stage {
    case "upload": "Receiving"
    case "patch": "Preparing"
    case "parse": "Reading"
    case "convert": "Converting"
    case "compile": "Compiling"
    case "build": "Building"
    case "save": "Saving"
    case "load": "Loading"
    case "warm": "Warming Up"
    case "failed": "Failed"
    default: "Working"
    }
  }

  /// How far along: "42%", or for a step with nothing to go by the
  /// seconds so far, "12 s", from the server's "…, 12 s elapsed"
  /// (Ticker.paced). Nil before either.
  public nonisolated static func amount(frac: Double, msg: String) -> String? {
    if frac > 0 { return frac.formatted(.percent.precision(.fractionLength(0))) }
    guard let range = msg.range(of: #"\d+ s(?= elapsed$)"#, options: .regularExpression) else { return nil }
    return String(msg[range])
  }

  /// "Loading · 42%", "Loading · 12 s", or just "Loading".
  public nonisolated static func text(stage: String?, frac: Double, msg: String) -> String {
    [stageName(stage), amount(frac: frac, msg: msg)].compactMap { $0 }.joined(separator: " · ")
  }
}

extension ModelStatusLabel {
  /// "Downloading 42%".
  public nonisolated static func downloadingText(_ frac: Double) -> String {
    "Downloading \(Int((min(max(frac, 0), 1) * 100).rounded()))%"
  }
}

extension FrameBudgetView {
  public nonisolated static let budgetMs = 50.0
  /// Less room than this at p99 reads as tight: the comma's own work and the
  /// transfer to the Mac come out of the same 50 ms, and are not measured here.
  public nonisolated static let tightMs = 10.0

  /// "18.4 ms headroom", or "3.2 ms over" once p99 is past the budget.
  public nonisolated static func headroomText(p99: Double) -> String {
    let room = budgetMs - p99
    return room >= 0 ? "\(ms(room)) headroom" : "\(ms(-room)) over"
  }

  public nonisolated static func ms(_ value: Double) -> String {
    "\(value.formatted(.number.precision(.fractionLength(1)))) ms"
  }

  public enum Room: Equatable, Sendable {
    case plenty, tight, over

    public init(headroomMs: Double) {
      if headroomMs < 0 {
        self = .over
      } else if headroomMs < FrameBudgetView.tightMs {
        self = .tight
      } else {
        self = .plenty
      }
    }

    public var title: String {
      switch self {
      case .plenty: "Good"
      case .tight: "Tight"
      case .over: "Over Budget"
      }
    }

    public var symbol: String {
      switch self {
      case .plenty: "checkmark.circle.fill"
      case .tight: "exclamationmark.triangle.fill"
      case .over: "xmark.octagon.fill"
      }
    }

    public var tone: StatusBadge.Tone {
      switch self {
      case .plenty: .good
      case .tight: .warning
      case .over: .bad
      }
    }
  }
}

/// The four places a frame's time goes, in the order they happen.
public enum FrameStage: CaseIterable, Identifiable, Sendable {
  case inputs, model, overhead, reply

  public var id: Self { self }

  public var title: String {
    switch self {
    case .inputs: "Input"
    case .model: "Model"
    case .overhead: "Other"
    case .reply: "Send"
    }
  }

  public var detail: String {
    switch self {
    case .inputs: "Staging the frame for the model"
    case .model: "Running the model"
    case .overhead: "Everything else in the frame"
    case .reply: "Sending the result to the comma"
    }
  }

  public func value(_ stages: StatsEvent.Stages) -> Double {
    switch self {
    case .inputs: stages.queue
    case .model: stages.gpu
    case .overhead: stages.other
    case .reply: stages.send
    }
  }
}

/// Fast enough, tight, or too slow: the benchmark's one-word answer, the same
/// on every platform.
public enum BenchmarkVerdict: Equatable, Sendable {
  case good, tight, slow
  /// Stopped before a frame was measured.
  case none

  /// A P99 at or under this, with no frame over the budget, leaves room for
  /// the cable in the 50 ms budget (`FrameBudgetView.budgetMs`).
  public static let roomyP99Ms = 35.0

  /// A run with no frames is too slow, unless it was stopped first: one
  /// frame outlasted the whole run.
  public init(_ report: BenchmarkReport) {
    if report.frames == 0 {
      self = report.cancelled ? .none : .slow
    } else {
      self.init(p99: report.frame.p99, over50: report.over50)
    }
  }

  public init(p99: Double, over50: Int = 0) {
    if p99 <= BenchmarkVerdict.roomyP99Ms && over50 == 0 {
      self = .good
    } else if p99 <= FrameBudgetView.budgetMs {
      self = .tight
    } else {
      self = .slow
    }
  }

  public var title: String {
    switch self {
    case .good: "Fast Enough"
    case .tight: "Tight"
    case .slow: "Too Slow"
    case .none: "No Frames"
    }
  }

  public var detail: String {
    switch self {
    case .good: "Room for the cable in the 50 ms budget."
    case .tight: "Little room left for the cable."
    case .slow: "Misses 20 frames a second."
    case .none: "Stopped before a frame was measured."
    }
  }

  public var symbol: String {
    switch self {
    case .good: "checkmark.seal.fill"
    case .tight: "exclamationmark.triangle.fill"
    case .slow: "xmark.octagon.fill"
    case .none: "stopwatch"
    }
  }

  public var tone: StatusBadge.Tone {
    switch self {
    case .good: .good
    case .tight: .warning
    case .slow: .bad
    case .none: .neutral
    }
  }

  /// The line under the verdict: what it means, or that no frame finished.
  public func detail(_ report: BenchmarkReport) -> String {
    report.frames == 0 && self == .slow ? "Not one frame finished in \(BenchmarkClock.text(report.seconds))." : detail
  }
}

/// Why a benchmark cannot start now, in a sentence; nil when it can. The
/// server refuses the same things; this says so before the button is pressed.
public enum BenchmarkBlocker {
  public static func reason(serving: Bool, modelLoaded: Bool, commaConnected: Bool) -> String? {
    if !serving { return "The server is not running." }
    if !modelLoaded { return "Load a model first." }
    if commaConnected { return "Disconnect the comma first." }
    return nil
  }
}

public enum BenchmarkClock {
  /// "1:00" for 60 seconds.
  public static func text(_ seconds: Double) -> String {
    let whole = Int(seconds.rounded(.down))
    return "\(whole / 60):\(String(format: "%02d", whole % 60))"
  }
}

/// How a model row reads in an app's list: one line of facts, what Use
/// Model is about to do, and what the disk holds.
public enum ModelFormatting {
  /// What Use Model is about to do. `device` is "this Mac", "this iPhone" or "this iPad".
  public static func useHelp(_ row: ModelRow, device: String) -> String {
    switch row.status {
    case .notDownloaded:
      let size = row.bytes.map { " \(ByteCount.string($0))" } ?? ""
      return "Downloads\(size), prepares it for \(device) and starts using it"
    case .prepared:
      return "Starts using it. It is prepared already, so this takes seconds."
    case .failed:
      return "Tries again"
    default:
      return "Prepares it for \(device) and starts using it"
    }
  }

  /// "Sep 1, 2026 · 766 MB · Prepared for CoreML": everything but the name and
  /// what is happening right now, on one line under the name.
  public static func detailLine(_ row: ModelRow) -> String {
    var parts: [String] = []
    let built = BuildTime.text(row.buildTime)
    if !built.isEmpty { parts.append(built) }
    if let bytes = row.bytes { parts.append(ByteCount.string(bytes)) }
    let prepared = preparedForText(row)
    if !prepared.isEmpty {
      parts.append("Prepared for \(prepared)")
    } else if row.status == .downloaded {
      parts.append("Downloaded")
    }
    if parts.isEmpty, row.isOrphan, let sha = row.sha256 {
      parts.append(String(sha.prefix(16)))
    }
    return parts.joined(separator: " · ")
  }

  /// "Downloads 2.3 GB · Prepared engines 6.9 GB · 13.6 GB available", with
  /// "Neural Engine copies 1.5 GB" after the engines where there are any.
  public static func diskSummary(models: Int64, engines: Int64, neuralEngine: Int64? = nil, free: Int64) -> String {
    let copies = neuralEngine.map { " · Neural Engine copies \(ByteCount.string($0))" } ?? ""
    return "Downloads \(ByteCount.string(models)) · Prepared engines \(ByteCount.string(engines))\(copies) · \(ByteCount.string(free)) available"
  }

  /// The fetch failed. The cached list still shows, unless there is none. The
  /// reason itself is a whole paragraph, so it goes in the tooltip.
  public static func catalogErrorTitle(_ catalog: CatalogEvent) -> String {
    catalog.models.isEmpty ? "Model list unavailable" : "Model list not refreshed"
  }

  /// "CoreML, tinygrad": the backends a model already has an engine for.
  public static func preparedForText(_ row: ModelRow) -> String {
    var seen: [String] = []
    for artifact in row.preparedFor {
      let name = backendName(artifact.backend)
      if !seen.contains(name) { seen.append(name) }
    }
    return seen.joined(separator: ", ")
  }

  public static func backendName(_ backend: String) -> String {
    switch backend {
    case "ort": "CoreML"
    case "trt": "TensorRT"
    case "litert": "LiteRT"
    case "tinygrad": "tinygrad"
    default: backend
    }
  }

  /// "Downloading 42%, 41 MB/s".
  public static func downloadCaption(frac: Double, rateBps: Double) -> String {
    let percent = ModelStatusLabel.downloadingText(frac)
    return rateBps > 0 ? "\(percent), \(ByteCount.rate(rateBps))" : percent
  }
}

/// What is asked before a model's files go, or before the comma loses the
/// model it is using.
public enum ModelConfirmation {
  case deleteDownload(ModelRow), deleteEngines(ModelRow), switchModel(ModelRow)

  public var title: String {
    switch self {
    case .deleteDownload: "Delete the download?"
    case .deleteEngines: "Delete the prepared engines?"
    case .switchModel(let row): "Use \(row.displayName)?"
    }
  }

  public func message(rows: [ModelRow]) -> String {
    switch self {
    case .deleteDownload(let row):
      let size = row.bytes.map { "\(ByteCount.string($0)) " } ?? ""
      return "Deletes the \(size)model file for \(row.displayName). The prepared engine stays, so the comma can still use this model."
    case .deleteEngines(let row):
      let bytes = row.preparedFor.reduce(Int64(0)) { $0 + $1.bytes }
      var text =
        "Deletes every prepared engine for \(row.displayName), \(ByteCount.string(bytes)) in all. Using it again prepares it again, which takes as long as the first time."
      if row.isLoaded {
        text += " Jetlink stops using it first."
      }
      return text
    case .switchModel(let row):
      let current = rows.first { $0.isLoaded }?.displayName ?? "another model"
      return "The comma is using \(current). Switching drops it to its small model until \(row.displayName) is ready and the comma reconnects."
    }
  }
}
