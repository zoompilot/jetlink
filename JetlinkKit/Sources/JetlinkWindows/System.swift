// swift-format-ignore-file: AlwaysUseLowerCamelCase
// The names are POSIX's.
#if os(Windows)
  import WinSDK
  import CRT

  // Files under their POSIX names and errno values, and what else the server
  // asks of Windows. Paths are UTF-8, as URL gives them.

  /// `body` with `path` as Windows takes it: without the slash a file URL's
  /// path has before the drive ("/C:/models").
  private func withPath<R>(_ path: String, _ body: (UnsafePointer<WCHAR>) -> R) -> R {
    let bytes = Array(path.utf8.prefix(3))
    let drive = bytes.count == 3 && bytes[0] == UInt8(ascii: "/") && bytes[2] == UInt8(ascii: ":")
    return (drive ? String(path.dropFirst()) : path).withCString(encodedAs: UTF16.self, body)
  }

  /// Sets errno from GetLastError, EIO for what has no counterpart.
  private func failed() -> Int32 {
    errno =
      switch Int32(bitPattern: GetLastError()) {
      case ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND: ENOENT
      case ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION: EACCES
      case ERROR_DISK_FULL, ERROR_HANDLE_DISK_FULL: ENOSPC
      case ERROR_ALREADY_EXISTS, ERROR_FILE_EXISTS: EEXIST
      case ERROR_NOT_ENOUGH_MEMORY, ERROR_OUTOFMEMORY, ERROR_COMMITMENT_LIMIT: ENOMEM
      default: EIO
      }
    return -1
  }

  /// Replaces a file already there, as POSIX does and the CRT's does not.
  /// Tried for two seconds while a virus scanner has one of the two open.
  public func rename(_ from: String, _ to: String) -> Int32 {
    for left in (0...40).reversed() {
      if withPath(from, { from in withPath(to) { MoveFileExW(from, $0, DWORD(MOVEFILE_REPLACE_EXISTING)) } }) { return 0 }
      let error = Int32(bitPattern: GetLastError())
      guard left > 0, error == ERROR_ACCESS_DENIED || error == ERROR_SHARING_VIOLATION else { break }
      Sleep(50)
    }
    return failed()
  }

  @discardableResult
  public func unlink(_ path: String) -> Int32 {
    withPath(path) { DeleteFileW($0) } ? 0 : failed()
  }

  /// `stat`, which follows links, with the time as seconds since 1970; nil
  /// for a path that cannot be read.
  public func fileStatus(_ path: String) -> (isDirectory: Bool, size: Int64, modified: Double)? {
    let share = DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
    // BACKUP_SEMANTICS opens a directory too
    let file = withPath(path) { CreateFileW($0, 0, share, nil, DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil) }
    guard let file, file != INVALID_HANDLE_VALUE else { return nil }
    defer { CloseHandle(file) }
    var info = BY_HANDLE_FILE_INFORMATION()
    guard GetFileInformationByHandle(file, &info) else { return nil }
    let time = Int64(info.ftLastWriteTime.dwHighDateTime) << 32 | Int64(info.ftLastWriteTime.dwLowDateTime)
    return (
      info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0, Int64(info.nFileSizeHigh) << 32 | Int64(info.nFileSizeLow),
      Double(time - 116_444_736_000_000_000) / 1e7  // from 1601, in 100 ns
    )
  }

  /// What JetlinkLinux's Platform answers for Linux.
  public enum Platform {
    /// Physical memory free for a new allocation, or 0 when Windows will not say.
    public static func memAvailableBytes() -> Int {
      var status = MEMORYSTATUSEX()
      status.dwLength = DWORD(MemoryLayout<MEMORYSTATUSEX>.size)
      return GlobalMemoryStatusEx(&status) ? Int(status.ullAvailPhys) : 0
    }
  }
#endif
