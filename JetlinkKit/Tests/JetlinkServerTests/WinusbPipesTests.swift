import Foundation
import JetlinkKit
import JetlinkTestSupport
import Testing

@testable import JetlinkServer

/// A link whose write hangs until it is aborted, and a little longer.
private final class HangingPipes: BulkPipes, @unchecked Sendable {
  let calls = Recorded<String>()
  private let aborted = DispatchSemaphore(value: 0)

  func read(into buffer: UnsafeMutableRawPointer, count: Int, timeout: TimeInterval) throws -> Int { 0 }
  func write(from buffer: UnsafeRawPointer, count: Int, timeout: TimeInterval) throws -> Int {
    calls.append("write")
    aborted.wait()
    Thread.sleep(forTimeInterval: 0.2)
    calls.append("write ended")
    throw LinkError.closed("aborted")
  }
  func abort() { aborted.signal() }
  func close() { calls.append("close") }
}

struct WinusbPipesTests {
  @Test("Closing waits for a write on another thread, happens once, and ends every later call")
  func closesOnce() throws {
    let link = HangingPipes()
    let pipes = WinusbPipes(link)
    let writer = Background { try pipes.write(from: [UInt8(0)], count: 1, timeout: 2) }
    #expect(link.calls.wait { $0 == ["write"] })
    pipes.close()
    pipes.close()
    #expect(link.calls.all == ["write", "write ended", "close"])
    #expect(throws: LinkError.self) { try #require(writer.join()).get() }
    #expect { try pipes.write(from: [UInt8(0)], count: 1, timeout: 2) } throws: { "\($0)" == "link closed" }
  }
}
