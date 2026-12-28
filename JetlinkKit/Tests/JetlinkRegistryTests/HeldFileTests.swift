#if os(Windows)
  import Foundation
  import JetlinkTestSupport
  import Testing
  import WinSDK

  @testable import JetlinkRegistry

  /// A virus scanner opens a file just written; replacing it waits for that.
  struct HeldFileTests {
    @Test func replacingWaitsForAFileHeldOpen() throws {
      let tmp = try TemporaryDirectory()
      let url = tmp.url.appending(path: "held.json")
      for replace in [
        { try Files.writeJSON(.string("new"), to: url) },
        {
          let part = tmp.url.appending(path: "part")
          try Data("\"new\"".utf8).write(to: part)
          try Files.replace(part, with: url)
        },
      ] {
        try Data("\"old\"".utf8).write(to: url)
        let held = Files.path(url).withCString(encodedAs: UTF16.self) {
          CreateFileW($0, DWORD(GENERIC_READ), 0, nil, DWORD(OPEN_EXISTING), 0, nil)
        }
        let handle = UInt(bitPattern: try #require(held != INVALID_HANDLE_VALUE ? held : nil))
        Thread.detachNewThread {
          Thread.sleep(forTimeInterval: 0.3)
          CloseHandle(HANDLE(bitPattern: handle))
        }
        try replace()
        #expect(Files.readJSON(url) == .string("new"))
      }
    }
  }
#endif
