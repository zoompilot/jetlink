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
      return WindowState(run: run, trouble: trouble, state: state, models: models(link: link, engine: engine, events: events))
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
