#if canImport(SwiftUI)
  import JetlinkKit
  import SwiftUI

  /// A byte count in the Finder's style, or nothing at all when the size is unknown.
  public struct ByteCount: View {
    let bytes: Int64?

    public init(_ bytes: Int64?) {
      self.bytes = bytes
    }

    public var body: some View {
      Text(bytes.map { ByteCount.string($0) } ?? "")
    }
  }

  #Preview {
    VStack(alignment: .leading) {
      ByteCount(765_953_504)
      ByteCount(nil)
      Text(ByteCount.rate(41_200_000))
    }
    .padding()
  }
#endif
