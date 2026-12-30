#if canImport(SwiftUI)
  import Foundation
  import JetlinkTestSupport
  import Testing

  @testable import JetlinkKit
  @testable import JetlinkUI

  /// The Windows app's window. windows/Demo has one of each state, which that
  /// app's tests read, `Jetlink.exe --demo` shows, and stopped.json is what it
  /// shows before its server runs. JETLINK_WRITE_FIXTURES=1 rewrites them.
  @MainActor
  struct WindowStateTests {
    private static let impala = "3f0c5d1e7a92b4c86d10e2f3948576a1b0c9d8e7f6a5b4c3d2e1f00918273645"

    /// `all` for the Models page, which `driving` shows; the rest have the
    /// default model alone.
    private static func catalog(all: Bool = false) -> CatalogEvent {
      CatalogEvent(
        fetchedAt: 1_798_000_000, url: "https://example.invalid/index.json", defaultRef: "4444", error: nil,
        models: [
          ("Impala Model v1.3 (December 17, 2026)", "1111", "2026-12-17T18:00:00Z", impala),
          ("Springbock Model (December 08, 2026)", "2222", "2026-12-08T18:00:00Z", String(repeating: "2", count: 64)),
          ("Warthog Model (December 05, 2026)", "3333", "2026-12-05T18:00:00Z", String(repeating: "3", count: 64)),
          ("Fairy Tale Model v1.1 (November 21, 2026)", "4444", "2026-11-21T18:00:00Z", PreviewData.bigModelSHA),
          ("Los Angeles Model (August 12, 2026)", "5555", "2026-08-12T18:00:00Z", String(repeating: "5", count: 64)),
        ].enumerated().filter { all || $0.element.1 == "4444" }.map { index, model in
          CatalogModel(
            name: model.0, shortName: "", ref: model.1, buildTime: model.2, index: 20 - index, sha256: model.3, bytes: 766_000_000 + Int64(index) * 100_000)
        })
    }

    private static let inventory = InventoryEvent(
      loaded: PreviewData.bigModelSHA, lastLoaded: PreviewData.bigModelSHA,
      models: [
        InventoryModel(
          sha256: PreviewData.bigModelSHA, bytes: 766_300_000, path: #"C:\Users\me\AppData\Local\jetlink\models\a086d5249fc308bb.onnx"#, name: nil,
          ref: "4444")
      ],
      artifacts: [
        InventoryArtifact(
          sha256: PreviewData.bigModelSHA, key: "a086d5249fc308bb.trt11.3.0", path: #"C:\Users\me\AppData\Local\jetlink\engines\a086d5249fc308bb.plan"#,
          bytes: 731_000_000, backend: "trt", runtimeVersion: "11.3.0", device: "NVIDIA_GeForce_RTX_5070-sm120", builtAt: "2026-12-20T18:00:00Z",
          buildSeconds: 212, checkpoint: nil, current: true)
      ],
      disk: InventoryDisk(modelsBytes: 766_300_000, enginesBytes: 731_000_000, freeBytes: 412_000_000_000))

    private static let download = DownloadEvent(
      sha256: impala, ref: "1111", state: "progress", frac: 0.42, bytes: 321_000_000, total: 766_000_000, rateBps: 41_000_000, detail: "", source: "")

    private static let building = EngineEvent(
      state: .building, sha256: PreviewData.bigModelSHA, detail: "", stage: "compile", frac: 0.38, msg: "TensorRT is compiling the model, 1 min 20 s elapsed",
      loadOnly: false)

    private static func link(_ medium: LinkMedium) -> LinkEvent {
      LinkEvent(state: .connected, detail: "", peer: "usb", medium: medium.rawValue)
    }

    private static func models(link: LinkEvent = .waiting, engine: EngineEvent = .none, events: [ControlEvent] = []) -> ModelStore {
      let models = ModelStore(server: PreviewServer(link: link, engine: engine), isLive: false)
      events.forEach(models.apply)
      return models
    }

    private static func window(
      _ run: ServerRunState = .serving, trouble: String? = nil, link: LinkEvent = .waiting, engine: EngineEvent = .none, stats: StatsEvent? = nil,
      benchmark: BenchmarkEvent? = nil,
      events: [ControlEvent] = [.catalog(catalog()), .inventory(inventory)]
    ) -> WindowState {
      let state = ServerViewState()
      if run == .serving {
        state.apply(
          .server(
            ServerEvent(state: "serving", detail: "", backend: "trt", runtimeVersion: "11.3.0", device: "NVIDIA_GeForce_RTX_5070-sm120")))
      }
      state.apply(.link(link))
      state.apply(.engine(engine))
      if let stats { state.apply(.stats(stats)) }
      if let benchmark { state.apply(.benchmark(benchmark)) }
      return WindowState(run: run, trouble: trouble, state: state, models: models(link: link, engine: engine, events: events))
    }

    private static func measured(_ mean: Double, _ p99: Double, _ max: Double) -> BenchmarkStats {
      BenchmarkStats(mean: mean, p50: mean - 0.3, p90: mean + 1.1, p99: p99, max: max)
    }

    private static func benchmark(_ state: String, frames: Int = 1190, p99: Double = 38.4, cancelled: Bool = false) -> BenchmarkEvent {
      let running = state == "running"
      let frame = frames == 0 ? BenchmarkStats.empty : measured(31.6, p99, p99 + 3.5)
      let report = BenchmarkReport(
        sha256: PreviewData.bigModelSHA, device: "NVIDIA_GeForce_RTX_5070-sm120", seconds: 60.25, frames: frames, frame: frame,
        accelerator: measured(29.4, 36.1, 39.2), queues: measured(0.6, 0.9, 1.4), output: measured(0.4, 0.6, 0.8),
        build: "Release build, frame thread user-interactive", over35: 41, over50: 0,
        windows: frames == 0
          ? []
          : [30.9, 31.4, 33.8, 34.6, 37.2, p99].enumerated().map {
            BenchmarkWindow(startSecond: $0.offset * 10, frame: measured(31.6, $0.element, $0.element + 1.2), thermal: "unknown")
          },
        thermalAtStart: "unknown", thermalAtEnd: "unknown", cancelled: cancelled)
      return BenchmarkEvent(
        state: state, elapsed: running ? 24 : 60.25, total: 60, frames: running ? 475 : frames, frame: frame, report: running ? nil : report, detail: "")
    }

    nonisolated static let demos: [String: @MainActor @Sendable () -> WindowState] = [
      "stopped": { window(.stopped, events: []) },
      "failed": {
        window(
          .failed("The big model needs an NVIDIA, AMD or Intel graphics card and its maker's driver. Logs says what was tried."),
          events: [])
      },
      "waiting": { window(events: [.catalog(catalog()), .inventory(PreviewData.emptyInventory)]) },
      "unreachable": { window(trouble: "The comma is plugged in, but it does not offer this PC a link yet.", engine: PreviewData.engineReady) },
      "preparing": { window(link: link(.usb3), engine: building) },
      "benchmarking": { window(engine: PreviewData.engineReady, benchmark: benchmark("running")) },
      "benchmarked": { window(engine: PreviewData.engineReady, benchmark: benchmark("done")) },
      "driving": {
        window(
          link: link(.usb3), engine: PreviewData.engineReady, stats: PreviewData.stats,
          events: [.catalog(catalog(all: true)), .inventory(inventory), .download(download)])
      },
      "slow": {
        window(
          link: link(.usb2), engine: PreviewData.engineReady,
          stats: StatsEvent(
            frames: 900, fps: 18.2, servedMs: StatsEvent.Total(mean: 44.8, p99: 53.1, max: 61.4),
            stagesMs: StatsEvent.Stages(queue: 0.7, gpu: 40.1, other: 2.6, send: 1.4), slow: 1, windowS: 1))
      },
    ]

    @Test(arguments: demos.keys.sorted()) func demoIsWhatTheServerSends(_ name: String) throws {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      let demo = try #require(Self.demos[name])
      let data = try encoder.encode(demo()) + Data("\n".utf8)
      let url = SourceTree.root().appending(path: "windows/Demo/\(name).json")
      if ProcessInfo.processInfo.environment["JETLINK_WRITE_FIXTURES"] == "1" { try data.write(to: url) }
      #expect(String(decoding: data, as: UTF8.self) == (try String(contentsOf: url, encoding: .utf8)))
    }

    @Test(arguments: [
      ("trt", "11.3.0", "NVIDIA_GeForce_RTX_5070-sm120", "TensorRT 11.3.0 on NVIDIA GeForce RTX 5070"),
      ("litert", "2.5.0", "gpu-AMD_Radeon_RX_7800_XT_32.0.12033.1030", "LiteRT 2.5.0 on AMD Radeon RX 7800 XT"),
    ])
    func theRuntimeNamesTheCard(_ backend: String, _ version: String, _ device: String, _ line: String) {
      let state = ServerViewState()
      state.apply(.server(ServerEvent(state: "serving", detail: "", backend: backend, runtimeVersion: version, device: device)))
      #expect(WindowState(run: .serving, trouble: nil, state: state, models: Self.models()).runtime == line)
    }

    @Test func aBenchmarkSaysWhatIsInItsWay() {
      let ready = PreviewData.engineReady
      #expect(Self.window(.stopped, events: []).benchmark.blocker == "The server is not running.")
      #expect(Self.window().benchmark.blocker == "Load a model first.")
      #expect(Self.window(link: Self.link(.usb3), engine: ready).benchmark.blocker == "Disconnect the comma first.")
      #expect(Self.window(engine: ready).benchmark.blocker == nil)
    }

    @Test func aBenchmarkKeepsThePCAwakeUntilItEnds() {
      let running = Self.window(engine: PreviewData.engineReady, benchmark: Self.benchmark("running"))
      #expect(running.keepAwake && running.benchmark.cancel != nil && running.benchmark.result == nil)
      let started = Self.window(
        engine: PreviewData.engineReady,
        benchmark: BenchmarkEvent(state: "running", elapsed: 0, total: 60, frames: 0, frame: nil, report: nil, detail: ""))
      #expect(started.benchmark.progress != nil && started.benchmark.figures.isEmpty)
      let done = Self.window(engine: PreviewData.engineReady, benchmark: Self.benchmark("done"))
      #expect(!done.keepAwake && done.benchmark.cancel == nil && done.benchmark.result?.verdict.text == "Tight")
    }

    @Test func aBenchmarkWithNoFramesShowsNoNumbers() throws {
      let slow = try #require(Self.window(benchmark: Self.benchmark("done", frames: 0)).benchmark.result)
      #expect(slow.verdict.text == "Too Slow" && slow.detail == "Not one frame finished in 1:00.")
      #expect(slow.figures.isEmpty && slow.facts.count == 1 && slow.intervals.isEmpty)
      let stopped = try #require(Self.window(benchmark: Self.benchmark("cancelled", frames: 0, cancelled: true)).benchmark.result)
      #expect(stopped.verdict.text == "No Frames" && stopped.title == "Result (stopped early)")
    }

    @Test func takingTheModelFromAConnectedCommaIsAskedFirst() throws {
      func uses(_ window: WindowState) -> [WindowState.Button] {
        window.sections.flatMap(\.models).compactMap(\.button).filter { $0.send.hasPrefix("use ") }
      }
      let events: [ControlEvent] = [.catalog(Self.catalog(all: true)), .inventory(Self.inventory)]
      let parked = uses(Self.window(engine: PreviewData.engineReady, events: events))
      let driving = uses(Self.window(link: Self.link(.usb3), engine: PreviewData.engineReady, events: events))
      #expect(parked.count == 4 && parked.allSatisfy { $0.confirm == nil })
      #expect(driving.count == 4 && driving.allSatisfy { $0.confirm?.message.contains("Fairy Tale Model v1.1") == true })
    }
  }
#endif
