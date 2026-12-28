import Foundation

/// How quietly one model runs on one computer: what Quiet Mode found for it.
public struct QuietTune: Codable, Sendable, Equatable {
  /// The GPU's clock, in hertz; nil for as fast as the power mode lets it.
  public var speed: Int?
  /// How hard the GPU works between frames, 0 to 1 of its full rate; 0 for
  /// not at all.
  public var fill: Double

  /// As without Quiet Mode.
  public static let fullSpeed = QuietTune(speed: nil, fill: 0)

  public init(speed: Int?, fill: Double) {
    self.speed = speed
    self.fill = fill
  }
}
