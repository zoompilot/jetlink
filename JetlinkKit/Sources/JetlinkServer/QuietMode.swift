import Foundation
import JetlinkKit

/// Work of no use on the GPU between an engine's frames, against a Jetson's
/// coil whine. A frame is a burst of work and then nothing until the next, and
/// the board's inductors sound at every step of that: a chirp 20 times a
/// second. This work, eased down behind one frame and up to the next, takes
/// the step away.
public protocol FrameFiller: AnyObject {
  /// Its rate beside a frame, 0 to 1, from the next one on; 0 for none.
  var level: Double { get set }
  /// That work alone, steady at `level`, with no frames: for weighing its
  /// power against the model's. Blocks for about `milliseconds`.
  func hold(level: Double, milliseconds: Double) throws
}

/// The GPU's clock, where this server sets it: a Jetson's.
public protocol GPUSpeed: Sendable {
  /// What it can run at in hertz, slowest first, up to what the power mode and
  /// the user's own cap allow.
  var steps: [Int] { get }
  /// The power mode it keeps to.
  var mode: String { get }
  /// `hertz` at most from now on; nil for all it may. `wait` returns once it is set.
  func limit(_ hertz: Int?, wait: Bool)
  /// Keeps the clocks up with no comma connected, while a tune runs.
  func hold(_ on: Bool)
}

/// What a host's power sensors say.
public struct PowerReading: Sendable, Equatable {
  /// The whole board, in watts.
  public var board: Double
  /// The GPU's own supply, which is the one that sounds, where it has a sensor.
  public var gpu: Double?
  /// How often the board has cut its clocks for drawing too much, since boot.
  public var cuts: Int

  public init(board: Double, gpu: Double? = nil, cuts: Int = 0) {
    self.board = board
    self.gpu = gpu
    self.cuts = cuts
  }

  /// The supply to compare the model and the work between frames by.
  var watts: Double { gpu ?? board }
}

/// What Quiet Mode has to work with on this machine.
public struct QuietHooks: Sendable {
  /// Nil where this server does not set the GPU's clock.
  public var speed: (any GPUSpeed)?
  /// What the board draws now; nil where nothing measures it.
  public var power: (@Sendable () -> PowerReading?)?

  public init(speed: (any GPUSpeed)? = nil, power: (@Sendable () -> PowerReading?)? = nil) {
    self.speed = speed
    self.power = power
  }
}

/// A tune beside its model's engine, with the power mode and clocks it was
/// found `under`: any others tune again.
extension QuietTune {
  private static let sidecarKey = "quiet"

  init?(sidecar: [String: Any], under: String) {
    guard let saved = sidecar[QuietTune.sidecarKey] as? [String: Any], saved["under"] as? String == under,
      let fill = (saved["fill"] as? NSNumber)?.doubleValue, (0...1).contains(fill)
    else { return nil }
    self.init(speed: (saved["speed"] as? NSNumber)?.intValue, fill: fill)
  }

  func save(in sidecar: inout [String: Any], under: String) {
    var saved: [String: Any] = ["fill": fill, "under": under]
    saved["speed"] = speed
    sidecar[QuietTune.sidecarKey] = saved
  }
}

/// Quiet Mode for one loaded model: its tune, in force as long as the frames
/// keep up. The tune left them room, but a hot day or a busy board can take
/// it, and frames the comma cannot use are worse than any noise. Used under
/// the host's lock once the model is served.
final class QuietRun {
  /// This many late frames of the last two seconds' end Quiet Mode's part in
  /// the drive. The comma hands back at 5 in a row, or 20 in 10 s.
  static let late = 3
  static let window = 40
  /// A client's first second does not count: its first frames may find
  /// something cold, and the comma forgives them.
  static let settling = 20
  /// A model that fell behind stays at full speed until the comma has been
  /// gone this long: a drive's reconnects are part of the drive.
  static let againAfter: TimeInterval = 600

  let tune: QuietTune
  private let filler: (any FrameFiller)?
  private let speed: (any GPUSpeed)?
  private let log: ServerLog
  private var frames = 0
  private var recent: UInt64 = 0
  private var fellBehind = false

  init(_ tune: QuietTune, filler: (any FrameFiller)?, speed: (any GPUSpeed)?, log: ServerLog) {
    self.tune = tune
    self.filler = filler
    self.speed = speed
    self.log = log
    apply(tune, wait: true)
    log.info("quiet: \(tune.speed.map { "the GPU at \($0 / 1_000_000) MHz" } ?? "the GPU at full speed"), work between frames at \(tune.fill)")
  }

  /// A comma said hello, `idle` seconds after the last one was heard: its
  /// frames are watched from the start, and a new drive starts quiet again.
  func hello(idle: TimeInterval) {
    frames = 0
    recent = 0
    guard fellBehind, idle > QuietRun.againAfter else { return }
    fellBehind = false
    apply(tune, wait: false)
  }

  /// A frame was served in `totalUs`.
  func served(totalUs: UInt32) {
    guard tune != .fullSpeed, !fellBehind else { return }
    frames += 1
    guard frames > QuietRun.settling else { return }
    recent = (recent << 1 | (Double(totalUs) / 1000 > QuietTuner.slowest ? 1 : 0)) & (1 << QuietRun.window - 1)
    guard recent.nonzeroBitCount >= QuietRun.late else { return }
    endForDrive("\(QuietRun.late) late frames in 2 s")
  }

  /// The comma stopped using the model because it was behind. It times the
  /// whole frame, link and all, and in a client's first second hands back on
  /// one late frame, which `served` does not count: a join that failed so
  /// would fail the same way again.
  func handedBack() {
    guard tune != .fullSpeed, !fellBehind else { return }
    endForDrive("the comma fell behind")
  }

  private func endForDrive(_ why: String) {
    fellBehind = true
    // not waited for: a frame is
    apply(.fullSpeed, wait: false)
    log.warning("quiet: \(why), so the GPU is at full speed for the rest of this drive")
  }

  /// The model is gone: its clock is not the next one's.
  func end() {
    speed?.limit(nil, wait: true)
  }

  private func apply(_ tune: QuietTune, wait: Bool) {
    filler?.level = tune.fill
    speed?.limit(tune.speed, wait: wait)
  }
}
