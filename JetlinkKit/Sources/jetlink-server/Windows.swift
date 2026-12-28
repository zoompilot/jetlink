#if os(Windows)
  import ArgumentParser
  import Foundation
  import JetlinkServer
  import WinSDK
  import CRT

  /// What `serve` cannot do on Windows yet: each option that asks for it is
  /// refused, rather than taken and left undone.
  func refuseUnportedOptions(_ serve: Serve) throws {
    let refused: [(asked: Bool, option: String, why: String)] = [
      (serve.sleepAfter > 0, "--sleep-after", "this build does not put a Windows PC to sleep"),
      (serve.poweroff, "--poweroff", "this build does not power a Windows PC off"),
      (serve.clocks != nil || serve.powerMode != nil, "--clocks and --power-mode", "they set a Jetson's clocks"),
      (serve.quiet, "--quiet", "Quiet Mode sets a Jetson's clocks"),
    ]
    for item in refused where item.asked {
      throw ValidationError("\(item.option) cannot be used on Windows: \(item.why)")
    }
  }

  /// What a Linux server does by itself and this one does not, said at every
  /// start.
  func logUnportedParts(_ log: ServerLog) {
    log.warning("this Windows build does not keep the PC awake: sleep, a closed lid or a Windows Update restart ends the link")
    log.warning("this Windows build reads no GPU temperature, load or power, so none is sent to the comma or shown on the web page")
  }

  /// The console's stop event, from its handler thread to `stopOnSignals`.
  private let stopAsked = DispatchSemaphore(value: 0)
  private let stopName = Locked<String?>(nil)

  /// Windows ends the process once the handler returns from a close, a
  /// log-off or a shutdown (and after about 5 s in any case), so it never
  /// does: `exitNow` ends it.
  private func consoleStop(_ event: DWORD) -> WindowsBool {
    let name =
      switch Int32(event) {
      case CTRL_C_EVENT: "CTRL_C"
      case CTRL_BREAK_EVENT: "CTRL_BREAK"
      case CTRL_CLOSE_EVENT: "CTRL_CLOSE"
      case CTRL_LOGOFF_EVENT: "CTRL_LOGOFF"
      case CTRL_SHUTDOWN_EVENT: "CTRL_SHUTDOWN"
      default: "console event \(event)"
      }
    stopName.withLock { if $0 == nil { $0 = name } }
    stopAsked.signal()
    Sleep(INFINITE)
    return true
  }

  /// Keeps the console's stop events for `stopOnSignals`, as Linux holds its
  /// signals.
  func holdConsoleStops() {
    if !SetConsoleCtrlHandler(consoleStop, true) {
      ServerLog(category: "main").error("Windows gives this process no stop events (error \(GetLastError())): it can only be ended, not stopped")
    }
  }

  /// `stopOnSignals` for the console's events.
  func stopOnConsoleEvents(_ stop: (String) -> Void) -> Never {
    stopAsked.wait()
    stop(stopName.withLock { $0 } ?? "a console event")
    exitNow(0)
  }

  /// %LOCALAPPDATA%\jetlink: this PC's alone, where a roaming profile would
  /// copy gigabytes of engines.
  func windowsCache(environment: [String: String]) -> URL {
    let local =
      environment["LOCALAPPDATA"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
      ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "AppData/Local", directoryHint: .isDirectory)
    return local.appending(path: "jetlink", directoryHint: .isDirectory)
  }
#endif
