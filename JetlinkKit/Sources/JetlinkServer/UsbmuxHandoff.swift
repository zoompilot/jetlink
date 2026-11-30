import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Android)
  import Android
#endif

/// Sideband handoff between default CDC-NCM networking (`192.168.60.1`) and
/// Full Frame Experimental Network (`usbmuxd` on `127.0.0.1`).
///
/// Runs on TCP port `5600` alongside Jetlink protocol v3 (`5599`), keeping
/// Jetlink framing completely unchanged:
/// - In experimental mode, if the iPhone still sees the comma's CDC-NCM gadget
///   (`192.168.60.x`), `requestUsbmux` tells `jetlinkd` (`"USBMUX\n"`) to tear
///   down the gadget, switch the AUX port to USB Host, start `usbmuxd`, and run
///   `idevicepair` so the native Trust prompt appears automatically.
/// - In default CDC-NCM mode, `NcmHandoffAdvertiser` listens on `127.0.0.1:5600`
///   and answers `"NCM\n"` so a comma booted into `usbmuxd` returns to CDC-NCM.
public enum UsbmuxHandoff {
  public static let port: UInt16 = 5600

  public enum RequestResult: Sendable, Equatable {
    case accepted
    case missingUsbmuxd
    case unsupported
    case unreachable(String)
  }

  /// Asks `jetlinkd` on `host:port` to switch from CDC-NCM gadget mode to USB Host `usbmuxd`.
  public static func requestUsbmux(
    host: String, port: UInt16 = UsbmuxHandoff.port, timeout: TimeInterval = 1.5
  ) -> RequestResult {
    let fd = socket(AF_INET, Sys.stream, 0)
    guard fd >= 0 else { return .unreachable(String(cString: strerror(errno))) }
    defer { Sys.close(fd) }

    #if canImport(Darwin)
      Sys.set(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)
    #endif

    var address = sockaddr_in()
    #if canImport(Darwin)
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr(host)

    let flags = fcntl(fd, F_GETFL)
    _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    var connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Sys.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    if connected != 0, errno == EINPROGRESS {
      var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
      let ready = poll(&poller, 1, Int32(max(1, timeout * 1000)))
      if ready == 0 {
        return .unreachable("timed out reaching \(host):\(port)")
      }
      var sockErr: Int32 = 0
      var len = socklen_t(MemoryLayout<Int32>.size)
      if ready > 0 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &len) == 0 && sockErr == 0 {
        connected = 0
      } else {
        errno = sockErr != 0 ? sockErr : errno
      }
    }
    guard connected == 0 else {
      let err = errno
      if err == ECONNREFUSED { return .unsupported }
      return .unreachable(String(cString: strerror(err)))
    }
    _ = fcntl(fd, F_SETFL, flags)

    var tv = timeval(
      tv_sec: .init(timeout),
      tv_usec: .init((timeout - Double(Int(timeout))) * 1_000_000)
    )
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let cmd = Array("USBMUX\n".utf8)
    let sent = cmd.withUnsafeBytes { ptr -> Int in
      guard let base = ptr.baseAddress else { return -1 }
      return send(fd, base, ptr.count, Sys.sendFlags)
    }
    guard sent == cmd.count else {
      return .unreachable("failed sending handoff command")
    }

    var buffer = [UInt8](repeating: 0, count: 128)
    let n = buffer.withUnsafeMutableBytes { ptr -> Int in
      guard let base = ptr.baseAddress else { return -1 }
      return Sys.read(fd, base, ptr.count)
    }
    guard n > 0 else {
      return .unreachable("empty reply from comma handoff listener")
    }
    let reply = String(decoding: buffer[..<n], as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if reply == "OK" { return .accepted }
    if reply == "ERR missing_usbmuxd" { return .missingUsbmuxd }
    return .unreachable(reply)
  }
}

/// Loopback listener on `127.0.0.1:5600` while default CDC-NCM mode is active.
///
/// When the comma was left in USB Host (`usbmuxd`) mode across boots or replugs
/// and the user toggles Full Frame Experimental Network OFF on iOS, `jetlinkd`
/// probes port `5600` over `usbmuxd`, receives `"NCM\n"`, and switches back to
/// the default CDC-NCM gadget.
public final class NcmHandoffAdvertiser: @unchecked Sendable {
  public let requestedPort: UInt16
  private let lock = NSLock()
  private var listener: TCPListener?
  private var stopped = false

  public init(port: UInt16 = UsbmuxHandoff.port) {
    self.requestedPort = port
  }

  public var port: UInt16? {
    lock.lock()
    defer { lock.unlock() }
    return listener?.port
  }

  public var isListening: Bool {
    port != nil
  }

  public func start() throws {
    lock.lock()
    if listener != nil {
      lock.unlock()
      return
    }
    stopped = false
    lock.unlock()

    let made = try TCPListener(host: "127.0.0.1", port: requestedPort)
    lock.lock()
    if stopped || listener != nil {
      lock.unlock()
      made.close()
      return
    }
    listener = made
    lock.unlock()

    let thread = Thread { [self] in
      serve(made)
    }
    thread.name = "jetlink-ncm-handoff"
    thread.start()
  }

  public func reopenIfNeeded() {
    lock.lock()
    let need = !stopped && listener == nil
    lock.unlock()
    if need {
      try? start()
    }
  }

  public func stop() {
    lock.lock()
    stopped = true
    let current = listener
    listener = nil
    lock.unlock()
    current?.close()
  }

  private func serve(_ listener: TCPListener) {
    let payload = Array("NCM\n".utf8)
    while let conn = listener.acceptConnection() {
      payload.withUnsafeBytes { ptr in
        if let base = ptr.baseAddress {
          _ = send(conn.fd, base, ptr.count, Sys.sendFlags)
        }
      }
      Sys.close(conn.fd)
    }
    lock.lock()
    if self.listener === listener {
      self.listener = nil
    }
    lock.unlock()
  }
}
