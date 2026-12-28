#if os(Windows)
  import Foundation
  import JetlinkTestSupport
  import JetlinkWindows
  import Testing
  import WinSDK

  /// A session's end shuts its socket down while its reader waits on it.
  struct WindowsSocketTests {
    @Test func shutdownWakesAReadOnAnotherThread() throws {
      var pair: [Int32] = [-1, -1]
      try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
      let fd = pair[0]
      defer {
        _ = JetlinkWindows.close(pair[0])
        _ = JetlinkWindows.close(pair[1])
      }
      let woken = DispatchSemaphore(value: 0)
      Thread.detachNewThread {
        var byte: UInt8 = 0
        let n: Int = JetlinkWindows.recv(fd, &byte, 1, 0)
        if n <= 0 { woken.signal() }
      }
      Thread.sleep(forTimeInterval: 0.3)
      _ = JetlinkWindows.shutdown(fd, SHUT_RDWR)
      #expect(woken.wait(timeout: .now() + 3) == .success)
    }
  }
#endif
