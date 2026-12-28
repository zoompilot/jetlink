#if canImport(SwiftUI)
  import SwiftUI

  /// A small capsule label next to a model's name. On a selected row it turns
  /// to the selection's text colour, so an accent tag never sits on the accent.
  public struct ModelTag: View {
    let text: String
    let tone: Color

    public init(_ text: String, tone: Color) {
      self.text = text
      self.tone = tone
    }

    public var body: some View {
      Text(text)
        .font(.caption.weight(.medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .foregroundStyle(SelectableTint(tone))
        .background(Capsule().fill(SelectableTint(tone.opacity(0.14), selected: AnyShapeStyle(.white.opacity(0.2)))))
    }
  }
#endif
