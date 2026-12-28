#if os(Windows)
  import JetlinkWindows
  import WinSDK
  import func JetlinkWindows.close

  /// Winsock has no socketpair: two ends of one TCP connection on loopback,
  /// whatever family is asked for. 0, or -1.
  public func socketpair(_ family: Int32, _ type: Int32, _ proto: Int32, _ fds: UnsafeMutablePointer<Int32>) -> Int32 {
    let listener: Int32 = socket(AF_INET, SOCK_STREAM, 0)
    guard listener >= 0 else { return -1 }
    defer { close(listener) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let a: Int32 = socket(AF_INET, SOCK_STREAM, 0)
    let b = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { address -> Int32 in
        guard bind(listener, address, length) == 0, listen(listener, 1) == 0, getsockname(listener, address, &length) == 0,
          connect(a, address, length) == 0
        else { return -1 }
        return accept(listener, nil, nil)
      }
    }
    guard a >= 0, b >= 0 else {
      close(a)
      return -1
    }
    (fds[0], fds[1]) = (a, b)
    return 0
  }

  /// `read` and `write` are the CRT's here, which takes no socket.
  public func read(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int { recv(fd, buffer, count, 0) }
  public func write(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int { send(fd, buffer, count, 0) }
#endif
