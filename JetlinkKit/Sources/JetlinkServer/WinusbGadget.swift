import Foundation
import JetlinkKit

#if os(Windows)
  import CWinusb
#endif

/// Closes `link` once, and only when no other call is in it: the C library
/// frees its memory there, while a build's progress may still be going out
/// from another thread.
final class WinusbPipes: BulkPipes, @unchecked Sendable {
  private let condition = NSCondition()
  /// nil once closed.
  private var link: (any BulkPipes)?
  private var active = 0

  init(_ link: any BulkPipes) {
    self.link = link
  }

  deinit {
    close()
  }

  private func use(_ body: (any BulkPipes) throws -> Int) throws -> Int {
    let link = try condition.withLock {
      guard let link = self.link else { throw LinkError.closed("link closed") }
      active += 1
      return link
    }
    defer {
      condition.withLock {
        active -= 1
        condition.broadcast()
      }
    }
    return try body(link)
  }

  func read(into buffer: UnsafeMutableRawPointer, count: Int, timeout: TimeInterval) throws -> Int {
    try use { try $0.read(into: buffer, count: count, timeout: timeout) }
  }

  func write(from buffer: UnsafeRawPointer, count: Int, timeout: TimeInterval) throws -> Int {
    try use { try $0.write(from: buffer, count: count, timeout: timeout) }
  }

  func abort() {
    condition.withLock { link?.abort() }
  }

  func close() {
    condition.lock()
    defer { condition.unlock() }
    guard let link else { return }
    self.link = nil
    link.abort()
    while active > 0 { condition.wait() }
    link.close()
  }
}

#if os(Windows)
  /// The comma's gadget on a Windows PC, through WinUSB, which Windows binds by
  /// itself to a comma whose descriptors ask for it (jetlink/transport/ffs.py).
  /// Opened anew for each session, as on a Mac.
  public struct WinusbGadget: GadgetSource {
    /// Said while a comma is plugged in that Windows has no link to, nil otherwise.
    let trouble: @Sendable (String?) -> Void

    public init(trouble: @escaping @Sendable (String?) -> Void = { _ in }) {
      self.trouble = trouble
    }

    private func find() -> (found: Int32, path: [CWideChar]) {
      var path = [CWideChar](repeating: 0, count: 1024)
      return (jl_winusb_find(&path, Int32(path.count)), path)
    }

    public func present() -> Bool {
      let found = find().found
      trouble(
        found < 0
          ? "The comma is plugged in, but it does not offer this PC a link yet. If this stays, set its Jetlink setting to USB and update its software."
          : nil)
      return found > 0
    }

    public func open() throws -> any MessageLink {
      var error = jl_winusb_error()
      guard let handle = jl_winusb_open(find().path, &error) else { throw LinkError.closed(text(error)) }
      let media: [Int32: LinkMedium] = [2: .usb1, 3: .usb2, 5: .usb3]
      return USBTransport(pipes: WinusbPipes(WinusbLink(handle)), medium: media[jl_winusb_speed(handle)] ?? .usb)
    }
  }

  /// An open link. The library keeps its own ring of posted reads, by
  /// `ReadRing`'s rules, so this needs none.
  private final class WinusbLink: BulkPipes, @unchecked Sendable {
    private let handle: OpaquePointer

    init(_ handle: OpaquePointer) {
      self.handle = handle
    }

    func read(into buffer: UnsafeMutableRawPointer, count: Int, timeout: TimeInterval) throws -> Int {
      var error = jl_winusb_error()
      return try moved(jl_winusb_read(handle, buffer, Int32(clamping: count), milliseconds(timeout), &error), error)
    }

    /// All of it or an error: after a timeout WinUSB does not say how much went.
    func write(from buffer: UnsafeRawPointer, count: Int, timeout: TimeInterval) throws -> Int {
      var error = jl_winusb_error()
      return try moved(jl_winusb_write(handle, buffer, Int32(clamping: count), milliseconds(timeout), &error), error)
    }

    func abort() {
      jl_winusb_abort(handle)
    }

    func close() {
      var error = jl_winusb_error()
      if jl_winusb_close(handle, &error) != 0 {
        ServerLog(category: "usb").warning(text(error))
      }
    }

    private func moved(_ count: Int32, _ error: jl_winusb_error) throws -> Int {
      guard count >= 0 else { throw LinkError.closed(text(error)) }
      return Int(count)
    }

    private func milliseconds(_ timeout: TimeInterval) -> Int32 {
      timeout > 0 ? Int32(clamping: Int((timeout * 1000).rounded(.up))) : -1
    }
  }

  private func text(_ error: jl_winusb_error) -> String {
    withUnsafeBytes(of: error.text) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  }
#endif
