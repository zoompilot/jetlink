import Foundation
import JetlinkKit
import Observation
import UIKit

/// The composition root. One of these exists for the life of the app.
@MainActor
@Observable
final class AppModel {
  let settings: PhoneSettings
  let server: PhoneServer
  let models: ModelStore
  let comparison: ProcessorComparison
  let device: DeviceMonitor
  let network: NetworkInterfaces
  let localNetwork: LocalNetworkAccess
  /// Whether the scene is in front. A suspended app serves nothing, so the
  /// Status tab says so as soon as the scene is not active.
  var sceneActive = true
  /// Whether the scene has moved into the background. Transient `.inactive` states
  /// (notification banners, Control Center, modals) keep the idle timer disabled.
  var sceneInBackground = false
  /// Pure-black OLED overlay while driving to minimize display power and heat.
  var drivingMode = false {
    didSet { syncDimmingState(forceIdleRefresh: drivingMode) }
  }
  /// Pure-black OLED overlay while a benchmark is running.
  var benchmarkDimmed = false {
    didSet { syncDimmingState(forceIdleRefresh: benchmarkDimmed) }
  }
  var isScreenDimmed: Bool { drivingMode || benchmarkDimmed }
  var shouldKeepScreenAwake: Bool {
    let benchmarkRunning = server.state.benchmark.map { !$0.isFinished } ?? false
    return drivingMode
      || benchmarkDimmed
      || benchmarkRunning
      || comparison.running
      || (settings.keepScreenOn && server.runState == .serving)
  }
  @ObservationIgnored private var launched = false

  init() {
    let settings = PhoneSettings()
    let network = NetworkInterfaces()
    let server = PhoneServer(settings: settings, network: network)
    self.settings = settings
    self.server = server
    self.models = ModelStore(server: server)
    self.comparison = ProcessorComparison(server: server, settings: settings)
    self.device = DeviceMonitor()
    self.network = network
    self.localNetwork = LocalNetworkAccess()
    device.warn = { [weak server] in server?.note(.warning, $0) }
  }

  /// The server starts with the app: it has nothing else to do,
  /// and a comma may already be asking.
  func launch() {
    guard !launched else { return }
    launched = true
    server.start()
    updateIdleTimer(forceRefresh: true)
    localNetwork.check()
    models.refreshCatalog()
  }

  private func syncDimmingState(forceIdleRefresh: Bool) {
    device.pauseMemoryPolling = isScreenDimmed
    updateIdleTimer(forceRefresh: forceIdleRefresh)
  }

  /// Keeps the screen awake while Driving Mode, Benchmark dimming, an active
  /// benchmark/comparison, or serving with Keep Screen On is active in the foreground.
  func updateIdleTimer(forceRefresh: Bool = false) {
    let shouldDisable = shouldKeepScreenAwake && !sceneInBackground
    if shouldDisable {
      if forceRefresh && UIApplication.shared.isIdleTimerDisabled {
        UIApplication.shared.isIdleTimerDisabled = false
      }
      UIApplication.shared.isIdleTimerDisabled = true
    } else {
      UIApplication.shared.isIdleTimerDisabled = false
    }
  }

  /// Everything the Status tab draws, from the stores.
  var status: StatusState {
    var state = StatusState()
    state.runState = server.runState
    state.link = server.link
    state.engine = server.engine
    state.modelName = modelName(server.engine.sha256)
    state.recent = server.recent
    state.history = server.state.statsHistory
    state.cableAddress = network.cable?.address
    state.linkMedium = server.linkMedium
    state.health = device.health
    state.deviceName = ThisDevice.name
    state.needsForeground = !sceneActive && server.runState == .serving
    let shortfall = models.runningShortfall
    state.slowWarning = server.recent.flatMap { SlowFrames.warning(meanMs: $0.servedMs.mean, frames: $0.frames, storage: shortfall) }
    // the slow frames' banner says it already
    state.storageWarning = state.slowWarning == nil ? shortfall?.message : nil
    state.defaultModel = models.rows.first { $0.isDefault }
    state.hasPreparedModel = !(models.inventory?.artifacts.filter(\.current).isEmpty ?? true)
    state.catalogUnavailable = models.catalog?.error != nil && (models.catalog?.models.isEmpty ?? true)
    state.localNetworkDenied = localNetwork.state == .denied
    state.placement = server.placement
    return state
  }

  /// The list failed to load and nothing is cached: try again when the
  /// network changes or the app comes back, rather than leave it empty.
  func retryCatalogIfEmpty() {
    guard let catalog = models.catalog, catalog.error != nil, catalog.models.isEmpty else { return }
    models.refreshCatalog()
  }

  func modelName(_ sha256: String?) -> String? {
    guard let row = models.row(for: sha256) else { return nil }
    // A model the comma sent that no catalog names has only its hash.
    return row.isOrphan ? "Uploaded Model" : row.displayName
  }
}
