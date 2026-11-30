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
          app.updateIdleTimer(forceRefresh: true)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
          app.sceneActive = phase == .active
          app.sceneInBackground = phase == .background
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
          app.updateIdleTimer(forceRefresh: phase == .active)
        }
        .onChange(of: app.shouldKeepScreenAwake, initial: true) { _, awake in
          app.updateIdleTimer(forceRefresh: awake)
        }
        .onChange(of: app.network.addresses) { app.retryCatalogIfEmpty() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
          app.sceneActive = true
          app.sceneInBackground = false
          app.updateIdleTimer(forceRefresh: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in app.server.shutdown() }
    }
  }
}
