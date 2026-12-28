#if os(macOS) || os(Linux) || os(Windows)
  import ArgumentParser
  import Foundation
  import JetlinkLog
  import JetlinkServer
  #if os(Linux)
    import JetlinkLinux
  #elseif os(Windows)
    import CRT
  #endif

  // What more than one command uses.

  extension Log.Level: ExpressibleByArgument {}

  /// --cache, which every command that touches the cache takes.
  struct CacheArguments: ParsableArguments {
    @Option(
      help: "Where models and engines live. Default: $JETLINK_CACHE, /mnt/data/jetlink on a Jetson, /var/lib/jetlink as root, else the user's cache."
    )
    var cache: String?

    var root: URL { cache.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultCache() }
  }

  /// Log lines on standard error, from `threshold` up: journald adds the time
  /// under systemd. Linux's loggers write there already; a Mac's go to the
  /// unified log, so they are copied out.
  func setUpLogging(_ threshold: Log.Level) {
    Log.threshold = threshold
    #if os(macOS)
      Log.sink = { level, category, message in
        FileHandle.standardError.write(Data((EmbeddedServer.logLine(level, category, message) + "\n").utf8))
      }
    #endif
  }

  /// Exits 3 after an engine error nothing recovers from: only a new process
  /// gets a working device back, and systemd starts one, which preloads the
  /// engine.
  @Sendable func exitOnFatal(_ error: any Error) {
    ServerLog(category: "main").error("exiting on an engine error nothing recovers from: \(error)")
    exitNow(3)
  }

  /// Flushes every output stream, then ends the process without exit()'s
  /// atexit handlers and C++ static destructors: a TensorRT build may still
  /// be running on its own thread, and tearing TensorRT's statics down under
  /// it aborts or faults, a crash in the journal after a stop. fflush(nil)
  /// rather than stdout and stderr, which Swift 6 on Linux will not touch.
  func exitNow(_ code: Int32) -> Never {
    fflush(nil)
    _exit(code)
  }

  /// $JETLINK_CACHE, else Linux's rule (JetlinkLinux's Platform), else a
  /// Mac's user cache directory or a Windows PC's %LOCALAPPDATA%\jetlink, which
  /// no roaming profile copies.
  func defaultCache(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
    if let named = environment["JETLINK_CACHE"], !named.isEmpty {
      return URL(fileURLWithPath: named, isDirectory: true)
    }
    #if os(Linux)
      return Platform.defaultCache(environment: environment)
    #elseif os(Windows)
      return URL(fileURLWithPath: environment["LOCALAPPDATA"] ?? NSHomeDirectory(), isDirectory: true).appending(path: "jetlink", directoryHint: .isDirectory)
    #else
      return FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/jetlink", directoryHint: .isDirectory)
    #endif
  }
#endif
