import Foundation
import JetlinkKit
import JetlinkRegistry
import JetlinkTestSupport
import Testing

@testable import JetlinkServer

struct EmbeddedServerTests {
  @Test("What a server publishes as it starts waits for the app to read it")
  func firstEvents() async throws {
    let cache = try TemporaryDirectory()
    // a cached index, so that starting fetches none
    let index = CacheLayout(root: cache.url).indexURL
    try FileManager.default.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: RegistryFixture.directory.appending(path: RegistryFixture.indexFile), to: index)
    let embedded = try EmbeddedServer(configuration: Server.Configuration(cacheRoot: cache.url, preload: false, listen: false), backend: cpuBackend())
    try embedded.start()
    embedded.stop(releasingEngine: true)
    var events: [ControlEvent] = []
    for await event in embedded.events { events.append(event) }
    #expect(events.contains { if case .server(let server) = $0 { server.device?.contains("cpu") == true } else { false } })
    #expect(events.contains { if case .inventory = $0 { true } else { false } })
  }
}
