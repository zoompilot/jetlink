#if canImport(SwiftUI)
  import SwiftUI

  /// The progress of a build or a load, with the server's own message underneath.
  public struct ProgressRow: View {
    let stage: String?
    let frac: Double
    let msg: String

    public init(stage: String?, frac: Double, msg: String) {
      self.stage = stage
      self.frac = frac
      self.msg = msg
    }

    public var body: some View {
      VStack(alignment: .leading, spacing: 4) {
        Text(ProgressRow.stageName(stage))
        if frac > 0 {
          ProgressView(value: min(max(frac, 0), 1))
        } else {
          ProgressView()
            .progressViewStyle(.linear)
        }
        if !msg.isEmpty {
          Text(msg)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .accessibilityElement(children: .combine)
    }
  }

  #Preview {
    VStack(alignment: .leading, spacing: 16) {
      ProgressRow(stage: "convert", frac: 0.42, msg: "converting for CoreML, 412 MB of 766 MB written")
      ProgressRow(stage: "compile", frac: 0.68, msg: "compiling for CoreML, 1.4 GB of 2.1 GB written")
      ProgressRow(stage: "load", frac: 0, msg: "")
    }
    .frame(width: 360)
    .padding()
  }
#endif
