#if canImport(SwiftUI)
  import SwiftUI

  /// A coloured dot and a short piece of text in a capsule, used in form rows
  /// wherever a state has to be readable at a glance. The toolbar's summary is
  /// `ToolbarActivityView`, which shares `summary` with the menu bar.
  public struct StatusBadge: View {
    let text: String
    let tone: Tone
    var showsProgress: Bool = false

    public init(text: String, tone: Tone, showsProgress: Bool = false) {
      self.text = text
      self.tone = tone
      self.showsProgress = showsProgress
    }

    public var body: some View {
      HStack(spacing: 6) {
        Circle()
          .fill(tone.color)
          .frame(width: 6, height: 6)
        Text(text)
        progress
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 3)
      .modifier(PillBackground(tone: tone))
      .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var progress: some View {
      if showsProgress {
        ProgressView()
          .controlSize(.small)
          .progressViewStyle(.circular)
      }
    }

    /// A plain tinted fill. The badge sits in a form row, which is content, and
    /// Liquid Glass belongs to the controls and bars that float above content.
    private struct PillBackground: ViewModifier {
      let tone: Tone

      func body(content: Content) -> some View {
        content.background(Capsule().fill(tone.color.opacity(0.14)))
      }
    }
  }

  extension StatusBadge.Tone {
    public var color: Color {
      switch self {
      case .neutral: .secondary
      case .info: .blue
      case .good: .green
      case .warning: .orange
      case .bad: .red
      }
    }
  }

  #Preview {
    VStack(alignment: .leading, spacing: 8) {
      StatusBadge(text: "Stopped", tone: .neutral)
      StatusBadge(text: "Starting…", tone: .info, showsProgress: true)
      StatusBadge(text: "Serving", tone: .good)
      StatusBadge(text: "Disconnected", tone: .warning)
      StatusBadge(text: "Failed", tone: .bad)
    }
    .padding()
  }
#endif
