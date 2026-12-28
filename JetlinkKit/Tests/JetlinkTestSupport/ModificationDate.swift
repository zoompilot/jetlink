import Foundation

#if os(Windows)
  import WinSDK
#endif

/// Dates a file or a directory. Foundation on Windows cannot open a directory
/// to date it: that takes FILE_FLAG_BACKUP_SEMANTICS.
package func setModified(_ url: URL, _ date: Date) throws {
  #if os(Windows)
    let file = url.path.withCString(encodedAs: UTF16.self) {
      CreateFileW($0, DWORD(FILE_WRITE_ATTRIBUTES), DWORD(FILE_SHARE_READ), nil, DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil)
    }
    guard let file, file != INVALID_HANDLE_VALUE else { throw POSIXError(.EIO) }
    defer { CloseHandle(file) }
    // 100 ns steps since 1601
    let steps = UInt64((date.timeIntervalSince1970 + 11_644_473_600) * 1e7)
    var time = FILETIME(dwLowDateTime: DWORD(truncatingIfNeeded: steps), dwHighDateTime: DWORD(steps >> 32))
    guard SetFileTime(file, nil, nil, &time) else { throw POSIXError(.EIO) }
  #else
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
  #endif
}
