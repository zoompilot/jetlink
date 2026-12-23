import Foundation
import JetlinkServer

/// A backend that is only its names: all a cache, a server and its
/// controller ask of one before any model. TensorRT's, whose plans are
/// files, or onnxruntime's, whose artifacts are directories.
public final class NamingBackend: EngineBackend {
  public let name: String
  public let suffix: String
  public let runtimeVersion: String

  public init(trt: Bool = false) {
    (name, suffix, runtimeVersion) = trt ? ("trt", ".plan", "10.3.0") : ("ort", ".ortcache", "1.29.0")
  }

  public func deviceTag() -> String { name == "trt" ? "Orin-sm87" : "cpu" }

  public func deriveSpec(model: URL, sha256: String, nbytes: Int64, frameSkip: Int) throws -> ModelSpec {
    throw TestError("names only")
  }

  public func build(model: URL, artifact: URL, report: @escaping ProgressFn, metaExtra: [String: Any]) throws {
    throw TestError("names only")
  }

  public func load(artifact: URL, report: @escaping ProgressFn) throws -> any Engine {
    throw TestError("names only")
  }
}

/// A Jetson's GPU clocks that only take note of what is asked: an Orin Nano
/// Super's unless told otherwise.
public final class FakeGPUSpeed: GPUSpeed {
  public static let orin = [306, 408, 510, 612, 714, 816, 918, 1020].map { $0 * 1_000_000 }
  public let steps: [Int]
  public let mode: String
  public let limits = Recorded<Int?>()
  public let holds = Recorded<Bool>()

  public init(_ steps: [Int] = orin, mode: String = "MAXN_SUPER") {
    self.steps = steps
    self.mode = mode
  }

  public func limit(_ hertz: Int?, wait: Bool) { limits.append(hertz) }
  public func hold(_ on: Bool) { holds.append(on) }

  /// What it runs at.
  public var now: Int { limits.all.last.flatMap { $0 } ?? steps.last! }
}

extension EngineHost {
  /// Whether the job in hand ends, ready or failed, within `timeout`.
  public func settles(timeout: TimeInterval = 120) -> Bool {
    eventually(timeout: timeout) { snapshot().state == .ready || snapshot().state == .failed }
  }
}
