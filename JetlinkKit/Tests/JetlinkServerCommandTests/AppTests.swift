#if os(macOS) || os(Windows)
  import Foundation
  import JetlinkTestSupport
  import Testing

  /// The process the Windows app runs, over its three pipes.
  struct AppTests {
    #if os(macOS)
      static let binary = Binary.url
    #else
      static let binary = ProcessInfo.processInfo.environment["JETLINK_SERVER_BIN"].map { URL(fileURLWithPath: $0) }
    #endif

    private func process(_ arguments: [String]) throws -> (process: Process, input: FileHandle, output: Pipe) {
      let (process, input, output) = (Process(), Pipe(), Pipe())
      process.executableURL = try #require(AppTests.binary)
      process.arguments = ["app"] + arguments
      process.standardInput = input
      process.standardOutput = output
      // Not FileHandle.nullDevice, which Foundation does not let a Windows process inherit.
      #if os(Windows)
        process.standardError = FileHandle(forWritingAtPath: "NUL")
      #else
        process.standardError = FileHandle.nullDevice
      #endif
      try process.run()
      return (process, input.fileHandleForWriting, output)
    }

    @Test(.enabled(if: binary != nil, "the jetlink-server product is built"), .timeLimit(.minutes(1)))
    func aCommandChangesTheWindowAndTheEndOfInputStopsIt() throws {
      let cache = try TemporaryDirectory()
      let missing = cache.url.appending(path: "no such model.onnx").path
      let (process, input, output) = try process(["--backend", "ort", "--device", "cpu", "--cache", cache.path])
      var buffered = Data()
      /// The next window `wanted` accepts.
      func window(where wanted: ([String: Any]) -> Bool) throws -> [String: Any] {
        while true {
          while let end = buffered.firstIndex(of: UInt8(ascii: "\n")) {
            let line = buffered[..<end]
            buffered = Data(buffered[(end + 1)...])
            let window = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
            if wanted(window) { return window }
          }
          let more = output.fileHandleForReading.availableData
          try #require(!more.isEmpty, "the server ended")
          buffered += more
        }
      }
      _ = try window { ($0["summary"] as? [String: Any])?["text"] as? String == "Waiting for comma" && $0["runtime"] != nil && $0["disk"] as? String != "" }
      input.write(Data("import \(missing)\n".utf8))
      let refused = try window { $0["error"] != nil }
      #expect((refused["error"] as? String)?.contains("no such model.onnx") == true)
      input.write(Data("clear-error\n".utf8))
      _ = try window { $0["error"] == nil }
      #expect((refused["benchmark"] as? [String: Any])?["blocker"] as? String == "Load a model first.")
      input.write(Data("benchmark 60\n".utf8))
      _ = try window { ($0["error"] as? String)?.contains("no model is loaded") == true }
      try input.close()
      // The last window is more than a Windows pipe holds: unread, it would keep the server.
      _ = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      #expect(process.terminationReason == .exit && process.terminationStatus == 0)
    }

    @Test(.enabled(if: binary != nil, "the jetlink-server product is built"), .timeLimit(.minutes(1)))
    func aBackendThatCannotRunIsTheLastWindow() throws {
      let (process, input, output) = try process(["--backend", "ort", "--device", "bogus"])
      defer { try? input.close() }
      let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      process.waitUntilExit()
      #expect(process.terminationStatus == 1)
      let last = try #require(text.split(separator: "\n").last)
      let window = try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
      #expect((window["summary"] as? [String: Any])?["text"] as? String == "Failed")
      #expect((window["detail"] as? String)?.contains("no device bogus") == true)
    }
  }
#endif
