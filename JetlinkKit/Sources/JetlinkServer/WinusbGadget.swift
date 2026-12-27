import Foundation
import JetlinkKit

#if os(Windows)
  import CWinusb
#endif

/// One device node of the comma, as Windows lists it (`jl_winusb_device`).
struct WinusbNode {
  /// For `WinusbBus.open`; empty when it cannot be opened.
  var path = ""
  /// The driver bound to it, empty for none.
  var service = ""
  /// Device Manager's problem code, 0 for none.
  var problem: UInt32 = 0
  /// Why `path` is empty with WinUSB bound.
  var pathError: UInt32 = 0
  /// The Jetlink interface, class FF/FF/FF, and not the device around it.
  var isLink = false
}

/// CWinusb's calls, so the tests can stand in for Windows.
protocol WinusbBus: Sendable {
  func find() throws -> [WinusbNode]
  /// The pipes need `WinusbPipes` around them.
  func open(_ path: String) throws -> (pipes: any BulkPipes, medium: LinkMedium?)
}

/// The comma's gadget on a Windows PC, through WinUSB. Opened anew for each
/// session, as on a Mac.
public struct WinusbGadget: GadgetSource {
  let bus: any WinusbBus

  /// True also when Windows cannot list its devices: `open` then says why,
  /// where false would pass for no comma.
  public func present() -> Bool {
    (try? bus.find().isEmpty) != true
  }

  public func open() throws -> any MessageLink {
    let (pipes, medium) = try bus.open(try WinusbGadget.pick(bus.find()).path)
    return USBTransport(pipes: WinusbPipes(pipes), medium: medium ?? .usb)
  }

  static let advice = "Right-click the Jetlink icon and choose Install USB driver"

  /// The node to open, or what the owner has to do first.
  static func pick(_ nodes: [WinusbNode]) throws -> WinusbNode {
    if nodes.isEmpty { throw LinkError.closed("no jetlink gadget is on the bus") }
    let links = nodes.filter(\.isLink)
    guard let link = links.first(where: { !$0.path.isEmpty }) ?? links.first else {
      throw LinkError.closed("a USB device 1209:0001 is there, but without the Jetlink interface (class FF/FF/FF)")
    }
    if !link.path.isEmpty { return link }
    guard link.service.lowercased() == "winusb" else {
      let driver = link.service.isEmpty ? "none" : link.service
      throw LinkError.closed(
        "Windows has no WinUSB driver bound to the comma (driver: \(driver), problem code \(link.problem)). \(WinusbGadget.advice)")
    }
    throw LinkError.closed(
      "WinUSB is bound to the comma, but Windows gives no way to open it (error \(link.pathError), problem code \(link.problem)). "
        + (link.pathError == 2 ? WinusbGadget.advice : "Unplug the comma and plug it in again"))
  }
}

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
  extension WinusbGadget {
    public init() {
      self.init(bus: Winusb())
    }
  }

  struct Winusb: WinusbBus {
    func find() throws -> [WinusbNode] {
      var devices = [jl_winusb_device](repeating: jl_winusb_device(), count: 8)
      var error = jl_winusb_error()
      let count = jl_winusb_find(&devices, Int32(devices.count), &error)
      guard count >= 0 else { throw LinkError.closed(string(error.text)) }
      return devices.prefix(Int(count)).map {
        WinusbNode(path: string($0.path), service: string($0.service), problem: $0.problem, pathError: $0.path_error, isLink: $0.link != 0)
      }
    }

    func open(_ path: String) throws -> (pipes: any BulkPipes, medium: LinkMedium?) {
      var error = jl_winusb_error()
      guard let handle = jl_winusb_open(path, &error) else { throw LinkError.closed(string(error.text)) }
      let media: [Int32: LinkMedium] = [2: .usb1, 3: .usb2, 5: .usb3]
      return (WinusbLink(handle), media[jl_winusb_speed(handle)])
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
        ServerLog(category: "usb").warning(string(error.text))
      }
    }

    private func moved(_ count: Int32, _ error: jl_winusb_error) throws -> Int {
      guard count >= 0 else { throw LinkError.closed(string(error.text)) }
      return Int(count)
    }

    private func milliseconds(_ timeout: TimeInterval) -> Int32 {
      timeout > 0 ? Int32(clamping: Int((timeout * 1000).rounded(.up))) : -1
    }
  }

  /// A C struct's text field.
  private func string<Field>(_ field: Field) -> String {
    withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  }
#endif
