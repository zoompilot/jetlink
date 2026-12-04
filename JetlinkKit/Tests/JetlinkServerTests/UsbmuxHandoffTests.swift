import Foundation
import Testing

@testable import JetlinkServer

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

@Suite("Usbmux Handoff")
struct UsbmuxHandoffTests {
  @Test func advertisesNcmAndRespondsToRequests() throws {
    let advertiser = NcmHandoffAdvertiser(port: 0)
    try advertiser.start()
    defer { advertiser.stop() }
    let port = try #require(advertiser.port)
    #expect(advertiser.isListening)

    let check = UsbmuxHandoff.requestUsbmux(host: "127.0.0.1", port: port, timeout: 1.0)
    if case .unreachable(let msg) = check {
      #expect(msg == "NCM")
    } else {
      Issue.record("expected raw advertiser reply NCM, got \(check)")
    }
  }

  @Test func requestUsbmuxHandlesAcceptedMissingAndRefused() throws {
    let listener = try TCPListener(host: "127.0.0.1", port: 0)
    defer { listener.close() }

    let thread = Thread {
      for reply in ["OK\n", "ERR missing_usbmuxd\n"] {
        guard let conn = listener.acceptConnection() else { break }
        var buf = [UInt8](repeating: 0, count: 64)
        _ = buf.withUnsafeMutableBytes { ptr in
          ptr.baseAddress.map { Sys.read(conn.fd, $0, ptr.count) } ?? 0
        }
        let bytes = Array(reply.utf8)
        bytes.withUnsafeBytes { ptr in
          if let base = ptr.baseAddress {
            _ = send(conn.fd, base, ptr.count, Sys.sendFlags)
          }
        }
        Sys.close(conn.fd)
      }
    }
    thread.start()

    let accepted = UsbmuxHandoff.requestUsbmux(
      host: "127.0.0.1", port: listener.port, timeout: 1.0)
    #expect(accepted == .accepted)
    let missing = UsbmuxHandoff.requestUsbmux(
      host: "127.0.0.1", port: listener.port, timeout: 1.0)
    #expect(missing == .missingUsbmuxd)

    listener.close()
    let refused = UsbmuxHandoff.requestUsbmux(
      host: "127.0.0.1", port: listener.port, timeout: 0.5)
    #expect(refused == .unsupported)
  }
}
