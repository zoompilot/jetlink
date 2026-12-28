import Foundation
import JetlinkKit
import JetlinkTestSupport
import Testing

@testable import JetlinkServer

private let bound = WinusbNode(path: "\\\\?\\usb#jetlink", service: "WinUSB", isLink: true)
private let unbound = WinusbNode(problem: 28, isLink: true)

/// Windows' list of the comma's nodes, and one comma end per open.
private final class FakeWinusb: WinusbBus, @unchecked Sendable {
  private let lock = NSLock()
  private var nodes: Result<[WinusbNode], LinkError>
  private var ends: [FakeUsbfs] = []
  private var looked = 0

  init(_ nodes: Result<[WinusbNode], LinkError> = .success([])) {
    self.nodes = nodes
  }

  /// How often the server listed the bus.
  var finds: Int { lock.withLock { looked } }

  func plug(_ nodes: [WinusbNode], _ ends: FakeUsbfs...) {
    lock.withLock {
      self.nodes = .success(nodes)
      self.ends = ends
    }
  }

  func find() throws -> [WinusbNode] {
    try lock.withLock {
      looked += 1
      return try nodes.get()
    }
  }

  func open(_ path: String) throws -> (pipes: any BulkPipes, medium: LinkMedium?) {
    #expect(path == bound.path)
    let end = lock.withLock { ends.isEmpty ? FakeUsbfs.unserved() : ends.removeFirst() }
    return (UsbfsPipes(device: UsbfsDevice(kernel: end), inEndpoint: 0x81, outEndpoint: 0x01), .usb3)
  }
}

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

@Suite("The comma on Windows", .serialized)
struct WinusbGadgetTests {
  private func refusal(_ nodes: [WinusbNode]) -> String {
    do {
      return "opened \(try WinusbGadget.pick(nodes).path)"
    } catch {
      return "\(error)"
    }
  }

  @Test("The Jetlink interface that opens is picked; anything less says what to do")
  func picks() {
    let parent = WinusbNode(service: "usbccgp")
    #expect(refusal([parent, unbound, bound]) == "opened \(bound.path)")
    #expect(refusal([]).contains("no jetlink gadget"))
    #expect(refusal([parent]).contains("without the Jetlink interface"))
    #expect(refusal([parent, unbound]).contains("no WinUSB driver bound to the comma (driver: none, problem code 28)"))
    #expect(refusal([WinusbNode(service: "libusbK", isLink: true)]).contains("driver: libusbK"))
    #expect(refusal([WinusbNode(service: "WINUSB", pathError: 2, isLink: true)]).contains("Install USB driver"))
    #expect(refusal([WinusbNode(service: "WinUSB", pathError: 1168, isLink: true)]).contains("(error 1168, problem code 0). Unplug"))
  }

  @Test("A bus that cannot be listed is an error, not an absent comma")
  func listingFails() {
    let gadget = WinusbGadget(bus: FakeWinusb(.failure(.closed("listing the USB devices: failed"))))
    #expect(gadget.present())
    #expect { try gadget.open() } throws: { "\($0)" == "listing the USB devices: failed" }
    #expect(!WinusbGadget(bus: FakeWinusb()).present())
  }

  @Test("No driver, then served, unplugged, plugged in again, and a short packet: the comma is served again each time")
  func comesBack() throws {
    let cache = try TemporaryDirectory()
    let bus = FakeWinusb()
    let server = try Server(
      configuration: Server.Configuration(host: "127.0.0.1", port: 0, cacheRoot: cache.url, preload: false, listen: false, usb: true),
      backend: cpuBackend(), gadget: WinusbGadget(bus: bus))
    let links = Recorded<LinkEvent>()
    server.host.subscribe { if case .link(let link) = $0 { links.append(link) } }
    try server.start()
    defer { server.shutdown() }

    bus.plug([unbound])
    #expect(eventually(timeout: 5) { links.all.last?.detail.contains("no WinUSB driver") == true })
    let looks = bus.finds
    let events = links.all.count
    Thread.sleep(forTimeInterval: 1.5)
    #expect(bus.finds - looks <= 10, "a busy loop")
    #expect(links.all.count == events, "said once")

    let first = FakeUsbfs()
    bus.plug([bound], first)
    _ = try GadgetClient(first).hello(name: "modeld")
    #expect(links.all.last?.state == .connected)
    #expect(links.all.dropLast().last?.detail == Server.usbWaiting, "the driver is no longer the trouble")

    bus.plug([])
    first.unplug()
    #expect(eventually(timeout: 5) { links.all.last?.state == .waiting })
    #expect(links.all.dropLast().last?.state == .disconnected)

    let second = FakeUsbfs()
    let third = FakeUsbfs()
    bus.plug([bound], second, third)
    _ = try GadgetClient(second).hello(name: "modeld")
    second.feed([1, 2, 3])
    #expect(eventually(timeout: 5) { links.all.last?.state == .disconnected })
    #expect(links.all.last?.detail.contains("short packet") == true)
    _ = try GadgetClient(third).hello(name: "modeld")
    #expect(links.all.filter { $0.state == .connected }.count == 3)
  }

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
