#if os(macOS) || os(Windows)
  import ArgumentParser
  import Dispatch
  import Foundation
  import JetlinkKit
  import JetlinkServer
  import JetlinkUI
  import Observation

  /// `jetlink-server app`: the server behind the Windows app's window. What to
  /// draw goes out as lines of JSON (WindowState), its buttons come in as lines
  /// of text, and the end of standard input stops the server, so it never
  /// outlives the app. A Mac has it for the tests, with no comma.
  struct App: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Serve the comma for the Windows app, over standard input and output.")

    @OptionGroup var chosen: BackendArguments
    @OptionGroup var cache: CacheArguments

    func run() throws {
      setUpLogging(.info)
      let (chosen, root) = (chosen, cache.root)
      Task { @MainActor in AppServer().run(chosen, root) }
      dispatchMain()
    }
  }

  /// The server and what its window shows, as the Mac app's ServerStore keeps them.
  @MainActor
  @Observable
  private final class AppServer: ServerControlling {
    private var run = ServerRunState.starting
    private var trouble: String?
    private let state = ServerViewState()
    var link: LinkEvent { state.link }
    var engine: EngineEvent { state.engine }
    let modelEvents: AsyncStream<ControlEvent>

    @ObservationIgnored private let toModels: AsyncStream<ControlEvent>.Continuation
    @ObservationIgnored private var embedded: EmbeddedServer?
    @ObservationIgnored private var models: ModelStore!
    @ObservationIgnored private var written = Data()

    init() {
      (modelEvents, toModels) = AsyncStream.makeStream()
      models = ModelStore(server: self)
    }

    func run(_ chosen: BackendArguments, _ root: URL) {
      write()
      // Not by readLine, which holds stdin's lock while it waits: exitNow's fflush would wait for it.
      Thread.detachNewThread {
        var text = Data()
        while case let more = FileHandle.standardInput.availableData, !more.isEmpty {
          text += more
          while let end = text.firstIndex(of: UInt8(ascii: "\n")) {
            let line = String(decoding: text[..<end], as: UTF8.self)
            text = Data(text[(end + 1)...])
            Task { @MainActor in WindowState.perform(line, on: self.models) }
          }
        }
        Task { @MainActor in self.stop() }
      }
      Task {
        do {
          let embedded = try await Task.detached { try self.start(chosen, root) }.value
          self.embedded = embedded
          run = .serving
          models.refreshCatalog()
          for await event in embedded.events where !state.apply(event) {
            toModels.yield(event)
          }
        } catch {
          ServerLog(category: "main").error("cannot serve: \(error)")
          run = .failed("\(error)")
          write()
          exitNow(1)
        }
      }
    }

    /// Off the main actor: TensorRT takes seconds to load.
    private nonisolated func start(_ chosen: BackendArguments, _ root: URL) throws -> EmbeddedServer {
      let backend: any EngineBackend
      do {
        backend = try chosen.options().pick(chosen.backend) { name, why in
          ServerLog(category: "main").info("not using \(name.rawValue): \(why)")
        }
      } catch  where chosen.backend == .auto {
        throw HostError.failed("The big model needs an NVIDIA, AMD or Intel graphics card and its maker's driver. Logs says what was tried.")
      }
      var gadget: (any GadgetSource)?
      #if os(Windows)
        gadget = WinusbGadget { said in
          Task { @MainActor in if self.trouble != said { self.trouble = said } }
        }
      #endif
      var hooks = ServerHooks()
      hooks.fatal = exitOnFatal
      let embedded = try EmbeddedServer(
        configuration: Server.Configuration(cacheRoot: root, listen: false, usb: gadget != nil), backend: backend, gadget: gadget, hooks: hooks)
      try embedded.start()
      return embedded
    }

    private func stop() {
      run = .stopping
      write()
      embedded?.stop(releasingEngine: true)
      exitNow(0)
    }

    /// Writes the window when it differs from the last one written, and again
    /// after each change, ten times a second at most.
    private func write() {
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      let window = withObservationTracking {
        WindowState(run: run, trouble: trouble, state: state, models: models)
      } onChange: {
        Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(100))
          self.write()
        }
      }
      guard let line = try? encoder.encode(window), line != written else { return }
      written = line
      // write(_:) traps when it fails, as it does once the app is gone: stop() still has to run
      try? FileHandle.standardOutput.write(contentsOf: line + Data("\n".utf8))
    }

    func send(_ command: ControlCommand) async throws -> ReplyEvent {
      guard let embedded else { throw HostError.failed("The server is still starting.") }
      return await embedded.handle(command)
    }

    func startIfNeeded() {}
  }
#endif
