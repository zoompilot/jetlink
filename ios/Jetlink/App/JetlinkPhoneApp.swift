import SwiftUI
import UIKit

@main
struct JetlinkPhoneApp: App {
  @State private var app = AppModel()
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      RootView()
        .environment(app)
        .onAppear {
          app.launch()
          updateScreen()
        }
        .onChange(of: scenePhase) { _, phase in
          app.sceneActive = phase == .active
          if phase == .background && app.server.runState == .serving {
            app.server.note(.warning, "Jetlink went to the background; the system suspends it there and the comma loses the big model. Keep Jetlink on screen.")
          }
          if phase == .active {
            app.server.becameActive()
            app.device.refresh()
            app.network.refresh()
            app.localNetwork.check()
            app.retryCatalogIfEmpty()
          }
          updateScreen()
        }
        .onChange(of: app.settings.keepScreenOn) { updateScreen() }
        .onChange(of: app.drivingMode) { updateScreen() }
        .onChange(of: app.network.addresses) { app.retryCatalogIfEmpty() }
        .onChange(of: app.server.runState) { updateScreen() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in app.server.shutdown() }
    }
  }

  /// The screen stays on while the server runs and Jetlink is in front: a
  /// locked iPhone or iPad suspends the app, and the comma loses the big model.
  /// Driving Mode keeps it on whatever Keep Screen On says, at its lowest
  /// brightness while Jetlink is in front; anything else puts the brightness
  /// back, at launch too, after a crash in Driving Mode.
  private func updateScreen() {
    let active = scenePhase == .active
    UIApplication.shared.isIdleTimerDisabled = (app.drivingMode || app.settings.keepScreenOn && app.server.runState == .serving) && active
    if app.drivingMode && active { ScreenBrightness.dim() } else { ScreenBrightness.restore() }
  }
}

/// The display at its lowest for Driving Mode. The brightness it found is kept
/// in the defaults until it is put back, so a crash or the system ending the
/// app does not leave the screen dark.
enum ScreenBrightness {
  private static let savedKey = "drivingModeBrightness"

  private static var screen: UIScreen? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen
  }

  static func dim() {
    guard let screen else { return }
    if UserDefaults.standard.object(forKey: savedKey) == nil {
      UserDefaults.standard.set(Double(screen.brightness), forKey: savedKey)
    }
    screen.brightness = min(screen.brightness, 0.05)
  }

  static func restore() {
    guard let saved = UserDefaults.standard.object(forKey: savedKey) as? Double, let screen else { return }
    screen.brightness = saved
    UserDefaults.standard.removeObject(forKey: savedKey)
  }
}
