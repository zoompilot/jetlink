import JetlinkKit
import JetlinkUI
import SwiftUI
import UIKit

/// Four tabs: Status, Models, Benchmark and Settings. Away from Status, the state rides
/// along in a pill above the tab bar, the way Music keeps what is playing in
/// view, and a tap on it goes back.
struct RootView: View {
  enum Tab: Hashable {
    case status, models, benchmark, settings
  }

  @Environment(AppModel.self) private var app
  @State private var tab: Tab = RootView.initialTab
  @State private var shutdownAlert = false

  var body: some View {
    Group {
      if app.drivingMode {
        DrivingModeView(
          state: app.status,
          onExit: { app.drivingMode = false },
          onKeepAwake: { app.updateIdleTimer(forceRefresh: true) })
      } else {
        TabView(selection: $tab) {
          SwiftUI.Tab("Status", systemImage: "gauge.with.needle.fill", value: .status) {
            StatusScreen(tab: $tab)
          }
          SwiftUI.Tab("Models", systemImage: "shippingbox.fill", value: .models) {
            ModelsScreen()
          }
          SwiftUI.Tab("Benchmark", systemImage: "stopwatch.fill", value: .benchmark) {
            BenchmarkScreen()
          }
          SwiftUI.Tab("Settings", systemImage: "gearshape.fill", value: .settings) {
            SettingsScreen()
          }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory(isEnabled: tab != .status) {
          StatusAccessory(state: app.status)
            .onTapGesture { tab = .status }
        }
      }
    }
    .onChange(of: app.server.state.shutdownRequests) { _, count in
      shutdownAlert = count > 0
    }
    .alert("Comma Asked to Shut Down", isPresented: $shutdownAlert) {
      Button("OK") {}
    } message: {
      // The reason the comma gave is in Logs.
      Text("Jetlink can't turn off your \(ThisDevice.name), but you can close the app.")
    }
  }

  /// `-tab models`, `-tab benchmark`, `-tab settings`, `-tab logs` or
  /// `-tab connect` on the command line opens there, for screenshots from
  /// the simulator.
  static var initialTab: Tab {
    switch UserDefaults.standard.string(forKey: "tab") {
    case "models": .models
    case "benchmark": .benchmark
    case "settings", "logs", "connect": .settings
    default: .status
    }
  }
}

/// The state in one line: the summary's symbol and word, then the headroom
/// while serving, or the model.
struct StatusAccessory: View {
  let state: StatusState
  @Environment(\.tabViewBottomAccessoryPlacement) private var placement

  var body: some View {
    let summary = state.summary
    HStack(spacing: 10) {
      Image(systemName: summary.symbol)
        .foregroundStyle(summary.tone.color)
        .font(.body.weight(.semibold))
      Text(summary.title)
        .font(.subheadline.weight(.semibold))
      Spacer(minLength: 8)
      Text(detail)
        .font(.subheadline.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
    .padding(.horizontal, placement == .inline ? 12 : 16)
    .contentShape(.rect)
    .accessibilityElement(children: .combine)
  }

  private var detail: String {
    if let recent = state.servedStats {
      return FrameBudgetView.headroomText(p99: recent.servedMs.p99)
    }
    return state.modelName ?? ""
  }
}

/// Pure-black OLED screen for long drives: hides charts and bright cards to
/// cut display heat while keeping the app active in the foreground.
struct DrivingModeView: View {
  let state: StatusState
  let onExit: () -> Void
  var onKeepAwake: () -> Void = {}
  @Environment(\.scenePhase) private var scenePhase
  @State private var savedBrightness: CGFloat?

  private var activeScreen: UIScreen? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen
  }

  private func dimScreen() {
    onKeepAwake()
    guard let screen = activeScreen else { return }
    if savedBrightness == nil {
      savedBrightness = screen.brightness
    }
    screen.brightness = min(screen.brightness, 0.05)
    onKeepAwake()
  }

  private func restoreBrightness() {
    guard let brightness = savedBrightness, let screen = activeScreen else { return }
    screen.brightness = brightness
    savedBrightness = nil
  }

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      VStack(spacing: 24) {
        Spacer()
        VStack(spacing: 10) {
          HStack(spacing: 8) {
            Circle()
              .fill(statusColor)
              .frame(width: 8, height: 8)
            Text(state.headline)
              .font(.headline)
              .foregroundStyle(textColor)
          }
          if let modelName = state.modelName {
            Text(modelName)
              .font(.subheadline)
              .foregroundStyle(Color.white.opacity(0.24))
          }
          if let recent = state.servedStats {
            Text(
              "\(recent.fps.formatted(.number.precision(.fractionLength(1)))) fps · \(FrameBudgetView.ms(recent.servedMs.p99)) P99"
            )
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(Color.white.opacity(0.32))
          }
          if state.health.thermal == .serious || state.health.thermal == .critical {
            Label(
              "Phone \(state.health.thermal.title)",
              systemImage: state.health.thermal.symbol
            )
            .font(.footnote.weight(.semibold))
            .foregroundStyle(state.health.thermal == .critical ? Color.red.opacity(0.7) : Color.orange.opacity(0.7))
          }
        }
        Spacer()
        Button(action: onExit) {
          Label("Turn Off Driving Mode", systemImage: "sun.max.fill")
            .font(.body.weight(.semibold))
            .foregroundStyle(Color.white.opacity(0.55))
            .frame(maxWidth: 300, minHeight: 52)
            .background(
              RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.2), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .padding(.bottom, 24)
      }
      .padding(.horizontal, 24)
    }
    .statusBarHidden(true)
    .preferredColorScheme(.dark)
    .onAppear { dimScreen() }
    .onDisappear { restoreBrightness() }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        dimScreen()
      } else {
        restoreBrightness()
      }
    }
  }

  private var statusColor: Color {
    switch state.summary.tone {
    case .good: Color.green.opacity(0.55)
    case .warning: Color.orange.opacity(0.65)
    case .bad: Color.red.opacity(0.7)
    case .info: Color.blue.opacity(0.55)
    case .neutral: Color.white.opacity(0.3)
    }
  }

  private var textColor: Color {
    state.link.state == .connected ? Color.white.opacity(0.42) : Color.orange.opacity(0.65)
  }
}
