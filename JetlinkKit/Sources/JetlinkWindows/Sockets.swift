// swift-format-ignore-file: AlwaysUseLowerCamelCase
// The names are POSIX's.
#if os(Windows)
  import WinSDK
  import CRT

  // Winsock under the POSIX names, types and errno values the transports use,
  // so they read the same on every platform. A SOCKET is held as an Int32: a
  // kernel handle's value fits, as Windows promises for handles shared with
  // 32-bit processes, and INVALID_SOCKET becomes -1.

  public typealias sa_family_t = ADDRESS_FAMILY
  public typealias in_addr_t = UInt32

  public struct iovec {
    public var iov_base: UnsafeMutableRawPointer?
    public var iov_len: Int

    public init(iov_base: UnsafeMutableRawPointer?, iov_len: Int) {
      self.iov_base = iov_base
      self.iov_len = iov_len
    }
  }

  extension in_addr {
    public init(s_addr: in_addr_t) {
      self.init()
      self.s_addr = s_addr
    }

    public var s_addr: in_addr_t {
      get { S_un.S_addr }
      set { S_un.S_addr = newValue }
    }
  }

  extension pollfd {
    public init(fd: Int32, events: Int16, revents: Int16) {
      self.init(fd: handle(fd), events: events, revents: revents)
    }
  }

  extension Int32 {
    /// `Int32(IPPROTO_TCP)`, which is an integer elsewhere.
    public init(_ value: IPPROTO) { self = Int32(value.rawValue) }
  }

  public let SHUT_WR = SD_SEND
  public let SHUT_RDWR = SD_BOTH
  public let F_GETFL: Int32 = 3
  public let F_SETFL: Int32 = 4
  public let O_NONBLOCK: Int32 = 0x800
  /// Not Winsock's: `recv` below asks `poll` first when it is given.
  public let MSG_DONTWAIT: Int32 = 0x40

  private func handle(_ fd: Int32) -> SOCKET { fd < 0 ? INVALID_SOCKET : SOCKET(UInt32(bitPattern: fd)) }

  /// Winsock, started once for the process.
  private let started: Int32 = {
    var data = WSADATA()
    return WSAStartup(0x0202, &data)
  }()

  /// Winsock's error as the errno POSIX gives for it. One with no counterpart
  /// is EIO.
  private func posix(_ code: Int32) -> Int32 {
    switch code {
    case 0: 0
    case WSAEINTR: EINTR
    case WSAEWOULDBLOCK: EAGAIN
    case WSAETIMEDOUT: ETIMEDOUT
    case WSAECONNREFUSED: ECONNREFUSED
    case WSAECONNRESET, WSAENETRESET: ECONNRESET
    case WSAECONNABORTED, WSA_OPERATION_ABORTED: ECONNABORTED
    case WSAEADDRINUSE: EADDRINUSE
    case WSAEADDRNOTAVAIL: EADDRNOTAVAIL
    case WSAEACCES: EACCES
    case WSAENETUNREACH: ENETUNREACH
    case WSAEHOSTUNREACH: EHOSTUNREACH
    case WSAENETDOWN: ENETDOWN
    case WSAENOTCONN, WSAESHUTDOWN: ENOTCONN
    case WSAEINVAL: EINVAL
    case WSAENOTSOCK: EBADF
    case WSAEMFILE: EMFILE
    case WSAENOBUFS: ENOBUFS
    case WSAEMSGSIZE: EMSGSIZE
    case WSAEAFNOSUPPORT: EAFNOSUPPORT
    default: EIO
    }
  }

  /// `result`, with errno set when it is SOCKET_ERROR.
  private func checked(_ result: Int32) -> Int32 {
    if result == SOCKET_ERROR { errno = posix(WSAGetLastError()) }
    return result
  }

  /// A transfer's result. WSAETIMEDOUT is EAGAIN when the socket has the
  /// timeout `option`, which has passed; without one the connection is dead.
  private func transferred(_ result: Int32, _ fd: Int32, timeout option: Int32) -> Int {
    guard result == SOCKET_ERROR else { return Int(result) }
    let code = WSAGetLastError()
    errno = posix(code)
    if code == WSAETIMEDOUT {
      var set: DWORD = 0
      var length = socklen_t(MemoryLayout<DWORD>.size)
      if getsockopt(fd, SOL_SOCKET, option, &set, &length) == 0, set > 0 { errno = EAGAIN } else { errno = ETIMEDOUT }
    }
    return -1
  }

  public func socket(_ family: Int32, _ type: Int32, _ proto: Int32) -> Int32 {
    guard started == 0 else {
      errno = posix(started)
      return -1
    }
    let made = WinSDK.socket(family, type, proto)
    guard made != INVALID_SOCKET else {
      errno = posix(WSAGetLastError())
      return -1
    }
    guard let fd = Int32(exactly: made) else {
      _ = closesocket(made)
      errno = EMFILE
      return -1
    }
    return fd
  }

  @discardableResult
  public func close(_ fd: Int32) -> Int32 { checked(closesocket(handle(fd))) }

  /// Winsock's shutdown leaves a call blocked on another thread blocked, so
  /// a whole shutdown cancels it too. One made later fails by itself.
  @discardableResult
  public func shutdown(_ fd: Int32, _ how: Int32) -> Int32 {
    let result = checked(WinSDK.shutdown(handle(fd), how))
    if how == SHUT_RDWR {
      _ = CancelIoEx(HANDLE(bitPattern: UInt(handle(fd))), nil)
    }
    return result
  }

  public func bind(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
    checked(WinSDK.bind(handle(fd), address, length))
  }

  public func listen(_ fd: Int32, _ backlog: Int32) -> Int32 { checked(WinSDK.listen(handle(fd), backlog)) }

  /// EINPROGRESS for a connect that goes on without blocking, as POSIX says it.
  public func connect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
    let result = checked(WinSDK.connect(handle(fd), address, length))
    if result != 0 && errno == EAGAIN { errno = EINPROGRESS }
    return result
  }

  public func accept(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: UnsafeMutablePointer<socklen_t>?) -> Int32 {
    let client = WinSDK.accept(handle(fd), address, length)
    guard client != INVALID_SOCKET else {
      errno = posix(WSAGetLastError())
      return -1
    }
    guard let fd = Int32(exactly: client) else {
      _ = closesocket(client)
      errno = EMFILE
      return -1
    }
    return fd
  }

  public func getsockname(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>, _ length: UnsafeMutablePointer<socklen_t>) -> Int32 {
    checked(WinSDK.getsockname(handle(fd), address, length))
  }

  public func getpeername(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>, _ length: UnsafeMutablePointer<socklen_t>) -> Int32 {
    checked(WinSDK.getpeername(handle(fd), address, length))
  }

  /// Timeouts come as a timeval, which Winsock would read as milliseconds, and
  /// are set as the milliseconds it takes. SO_REUSEADDR does nothing: here
  /// it would let two servers have one port, and what it is set for, a restart
  /// on a port with old connections, Windows allows without it.
  @discardableResult
  public func setsockopt(_ fd: Int32, _ level: Int32, _ option: Int32, _ value: UnsafeRawPointer, _ length: socklen_t) -> Int32 {
    if level == SOL_SOCKET && option == SO_REUSEADDR { return 0 }
    if level == SOL_SOCKET && (option == SO_RCVTIMEO || option == SO_SNDTIMEO) && Int(length) == MemoryLayout<timeval>.size {
      let time = value.loadUnaligned(as: timeval.self)
      var ms = DWORD(time.tv_sec) * 1000 + DWORD(time.tv_usec) / 1000
      if ms == 0 && time.tv_usec > 0 { ms = 1 }
      return checked(WinSDK.setsockopt(handle(fd), level, option, &ms, Int32(MemoryLayout<DWORD>.size)))
    }
    return checked(WinSDK.setsockopt(handle(fd), level, option, value, length))
  }

  @discardableResult
  public func getsockopt(
    _ fd: Int32, _ level: Int32, _ option: Int32, _ value: UnsafeMutableRawPointer, _ length: UnsafeMutablePointer<socklen_t>
  ) -> Int32 {
    let result = checked(WinSDK.getsockopt(handle(fd), level, option, value, length))
    if result == 0 && level == SOL_SOCKET && option == SO_ERROR {
      value.storeBytes(of: posix(value.load(as: Int32.self)), as: Int32.self)
    }
    return result
  }

  /// O_NONBLOCK alone, and only F_SETFL has an effect: Winsock cannot say what
  /// is set, so F_GETFL answers 0, a blocking socket.
  @discardableResult
  public func fcntl(_ fd: Int32, _ command: Int32, _ flags: Int32 = 0) -> Int32 {
    guard command == F_SETFL else { return 0 }
    var on: u_long = flags & O_NONBLOCK != 0 ? 1 : 0
    return checked(ioctlsocket(handle(fd), Int32(bitPattern: 0x8004_667E), &on))  // FIONBIO
  }

  public func poll(_ polls: UnsafeMutablePointer<pollfd>, _ count: Int, _ timeout: Int32) -> Int32 {
    checked(WSAPoll(polls, ULONG(count), timeout))
  }

  public func recv(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, _ flags: Int32) -> Int {
    if flags & MSG_DONTWAIT != 0 {
      var poller = pollfd(fd: fd, events: Int16(POLLRDNORM), revents: 0)
      let ready = poll(&poller, 1, 0)
      if ready <= 0 {
        if ready == 0 { errno = EAGAIN }
        return -1
      }
    }
    let n = WinSDK.recv(handle(fd), buffer?.assumingMemoryBound(to: CChar.self), Int32(clamping: count), flags & ~MSG_DONTWAIT)
    return transferred(n, fd, timeout: SO_RCVTIMEO)
  }

  public func send(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int, _ flags: Int32) -> Int {
    let n = WinSDK.send(handle(fd), buffer?.assumingMemoryBound(to: CChar.self), Int32(clamping: count), flags)
    return transferred(n, fd, timeout: SO_SNDTIMEO)
  }

  public func recvfrom(
    _ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ flags: Int32, _ from: UnsafeMutablePointer<sockaddr>,
    _ length: UnsafeMutablePointer<socklen_t>
  ) -> Int {
    let n = WinSDK.recvfrom(handle(fd), buffer.assumingMemoryBound(to: CChar.self), Int32(clamping: count), flags, from, length)
    return transferred(n, fd, timeout: SO_RCVTIMEO)
  }

  public func sendto(
    _ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int, _ flags: Int32, _ to: UnsafePointer<sockaddr>, _ length: socklen_t
  ) -> Int {
    let n = WinSDK.sendto(handle(fd), buffer?.assumingMemoryBound(to: CChar.self), Int32(clamping: count), flags, to, length)
    return transferred(n, fd, timeout: SO_SNDTIMEO)
  }

  public func writev(_ fd: Int32, _ vectors: UnsafePointer<iovec>, _ count: Int) -> Int {
    withUnsafeTemporaryAllocation(of: WSABUF.self, capacity: count) { buffers in
      for i in 0..<count {
        buffers.initializeElement(
          at: i, to: WSABUF(len: ULONG(vectors[i].iov_len), buf: vectors[i].iov_base?.assumingMemoryBound(to: CChar.self)))
      }
      var sent: DWORD = 0
      let result = WSASend(handle(fd), buffers.baseAddress, DWORD(count), &sent, 0, nil, nil)
      return result == 0 ? Int(sent) : transferred(result, fd, timeout: SO_SNDTIMEO)
    }
  }
#endif
