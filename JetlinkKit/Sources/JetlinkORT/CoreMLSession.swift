import Foundation
import JetlinkServer

#if canImport(CoreML)
  import CoreML
  import JetlinkONNX

  /// Executes a single-subgraph compiled `.mlmodelc` session directly via Core ML,
  /// bypassing ONNX Runtime's C API wrapper and duplicate runtime memory while
  /// preserving full FP16/FP32 precision (`allowLowPrecisionAccumulationOnGPU = false`).
  final class CoreMLSession: EngineSession, @unchecked Sendable {
    let inputs: [TensorSpec]
    let outputs: [TensorSpec]
    let label: String
    private let model: MLModel

    private init(model: MLModel, inputs: [TensorSpec], outputs: [TensorSpec], label: String) {
      self.model = model
      self.inputs = inputs
      self.outputs = outputs
      self.label = label
    }

    /// A compiled Core ML session loaded directly, when the plan is CoreML's,
    /// the build did not rule it out (`plan.native != false`) and its cache is
    /// a single `.mlmodelc` whose inputs and outputs match the ONNX graph's by
    /// name, static shape and type. Nil otherwise, and `OrtEngine` loads it
    /// through onnxruntime.
    static func make(plan: SessionPlan) -> CoreMLSession? {
      guard plan.provider == "CoreML",
        plan.native != false,
        let cachePath = plan.options["ModelCacheDirectory"],
        let computeUnits = plan.options["MLComputeUnits"]
      else { return nil }

      let fastPrediction = plan.options["SpecializationStrategy"] == "FastPrediction"
      guard
        let loaded = loadValidated(
          onnxURL: plan.model, cacheDirectory: URL(fileURLWithPath: cachePath), computeUnits: computeUnits, fastPrediction: fastPrediction)
      else { return nil }

      return CoreMLSession(model: loaded.model, inputs: loaded.inputs, outputs: loaded.outputs, label: "CoreML-Native(\(computeUnits))")
    }

    /// Whether `make(plan:)` would load it natively, asked at build. Loaded on
    /// the CPU alone: the inputs and outputs are the same on every unit, and
    /// the Neural Engine's compile is seconds the build need not spend twice.
    static func loadsNatively(_ plan: SessionPlan) -> Bool {
      guard plan.provider == "CoreML", let cachePath = plan.options["ModelCacheDirectory"] else { return false }
      return loadValidated(onnxURL: plan.model, cacheDirectory: URL(fileURLWithPath: cachePath), computeUnits: "CPUOnly", fastPrediction: false) != nil
    }

    func bind(
      inputs: [(TensorSpec, UnsafeMutableRawPointer)],
      outputs: [(TensorSpec, UnsafeMutableRawPointer)]
    ) throws -> any EngineBinding {
      try CoreMLBinding(model: model, inputs: inputs, outputs: outputs)
    }

    private static func configuration(computeUnits: String, fastPrediction: Bool) -> MLModelConfiguration {
      let configuration = MLModelConfiguration()
      configuration.computeUnits = MLComputeUnits(onnxRuntime: computeUnits)
      // Strictly preserve full precision (never quantize or downgrade accumulation).
      configuration.allowLowPrecisionAccumulationOnGPU = false
      if fastPrediction {
        configuration.optimizationHints.specializationStrategy = .fastPrediction
      }
      return configuration
    }

    private static func loadValidated(
      onnxURL: URL, cacheDirectory: URL, computeUnits: String, fastPrediction: Bool
    ) -> (model: MLModel, inputs: [TensorSpec], outputs: [TensorSpec])? {
      let models = CoreMLPlacement.compiledModels(under: cacheDirectory)
      guard models.count == 1, let compiledURL = models.first else { return nil }
      guard let onnxMeta = try? OnnxMeta.read(contentsOf: onnxURL) else { return nil }
      let config = configuration(computeUnits: computeUnits, fastPrediction: fastPrediction)
      guard let model = try? MLModel(contentsOf: compiledURL, configuration: config) else { return nil }
      let description = model.modelDescription
      guard let inputSpecs = matchSpecs(onnxMeta.inputs, with: description.inputDescriptionsByName),
        let outputSpecs = matchSpecs(onnxMeta.outputs, with: description.outputDescriptionsByName)
      else { return nil }
      return (model, inputSpecs, outputSpecs)
    }

    private static func matchSpecs(
      _ expected: [OnnxMeta.Tensor], with descriptions: [String: MLFeatureDescription]
    ) -> [TensorSpec]? {
      guard !expected.isEmpty, expected.count == descriptions.count else { return nil }
      var specs: [TensorSpec] = []
      specs.reserveCapacity(expected.count)
      for tensor in expected {
        guard let feature = descriptions[tensor.name],
          feature.type == .multiArray,
          let constraint = feature.multiArrayConstraint,
          let elementType = ElementType(rawValue: tensor.elemType),
          let expectedMLType = mlDataType(for: elementType),
          constraint.dataType == expectedMLType
        else { return nil }

        let onnxShape = tensor.dims.map { Int($0) }
        guard !onnxShape.isEmpty, onnxShape.allSatisfy({ $0 > 0 }) else { return nil }
        guard constraint.shape.map(\.intValue) == onnxShape else { return nil }

        specs.append(TensorSpec(name: tensor.name, type: elementType, shape: onnxShape))
      }
      return specs
    }

    static func mlDataType(for elementType: ElementType) -> MLMultiArrayDataType? {
      switch elementType {
      case .float16: .float16
      case .float: .float32
      case .int32: .int32
      default: nil
      }
    }
  }

  /// Zero-copy `MLMultiArray` inputs and `outputBackings` over `EngineCore`-owned buffers.
  final class CoreMLBinding: EngineBinding, @unchecked Sendable {
    private struct OutputTarget {
      let pointer: UnsafeMutableRawPointer
      let spec: TensorSpec
      let expectedStrides: [Int]
    }

    private let model: MLModel
    private let inputProvider: MLDictionaryFeatureProvider
    private let options: MLPredictionOptions
    private let outputTargets: [OutputTarget]

    init(
      model: MLModel,
      inputs: [(TensorSpec, UnsafeMutableRawPointer)],
      outputs: [(TensorSpec, UnsafeMutableRawPointer)]
    ) throws {
      self.model = model

      var inputFeatures: [String: MLFeatureValue] = [:]
      for (spec, pointer) in inputs {
        inputFeatures[spec.name] = MLFeatureValue(multiArray: try CoreMLBinding.array(spec, over: pointer))
      }
      self.inputProvider = try MLDictionaryFeatureProvider(dictionary: inputFeatures)

      var backings: [String: MLMultiArray] = [:]
      var targets: [OutputTarget] = []
      for (spec, pointer) in outputs {
        backings[spec.name] = try CoreMLBinding.array(spec, over: pointer)
        targets.append(OutputTarget(pointer: pointer, spec: spec, expectedStrides: CoreMLBinding.rowMajorStrides(for: spec.shape)))
      }
      let options = MLPredictionOptions()
      options.outputBackings = backings
      self.options = options
      self.outputTargets = targets
    }

    func run() throws {
      try autoreleasepool {
        let prediction = try model.prediction(from: inputProvider, options: options)
        for target in outputTargets {
          guard let array = prediction.featureValue(for: target.spec.name)?.multiArrayValue else {
            throw OrtError("CoreML-Native returned no multiArray output for \(target.spec.name)")
          }
          // Fast path: Core ML wrote directly into our outputBacking pointer.
          if UnsafeRawPointer(array.dataPointer) == UnsafeRawPointer(target.pointer) {
            continue
          }
          let actualStrides = array.strides.map(\.intValue)
          if actualStrides == target.expectedStrides {
            target.pointer.copyMemory(from: array.dataPointer, byteCount: target.spec.byteCount)
          } else {
            CoreMLBinding.copyStrided(
              from: UnsafeRawPointer(array.dataPointer),
              srcStrides: actualStrides,
              to: target.pointer,
              shape: target.spec.shape,
              elementSize: target.spec.type.size
            )
          }
        }
      }
    }

    /// A multi-array over an engine buffer, read or written in place.
    private static func array(_ spec: TensorSpec, over pointer: UnsafeMutableRawPointer) throws -> MLMultiArray {
      guard let dataType = CoreMLSession.mlDataType(for: spec.type) else {
        throw OrtError("CoreML-Native does not support type \(spec.type.name) for \(spec.name)")
      }
      return try MLMultiArray(
        dataPointer: pointer, shape: spec.shape.map { NSNumber(value: $0) }, dataType: dataType,
        strides: rowMajorStrides(for: spec.shape).map { NSNumber(value: $0) }, deallocator: nil)
    }

    /// Shapes are validated non-empty and positive at load.
    private static func rowMajorStrides(for shape: [Int]) -> [Int] {
      var strides = [Int](repeating: 1, count: shape.count)
      var running = 1
      for i in stride(from: shape.count - 1, through: 0, by: -1) {
        strides[i] = running
        running *= shape[i]
      }
      return strides
    }

    private static func copyStrided(
      from src: UnsafeRawPointer,
      srcStrides: [Int],
      to dst: UnsafeMutableRawPointer,
      shape: [Int],
      elementSize: Int
    ) {
      let rank = shape.count
      let innerCount = shape[rank - 1]
      let innerSrcStride = srcStrides[rank - 1]
      var indices = [Int](repeating: 0, count: rank)
      var dstOffset = 0
      while true {
        var srcOffset = 0
        for dim in 0..<(rank - 1) {
          srcOffset += indices[dim] * srcStrides[dim]
        }
        if innerSrcStride == 1 {
          (dst + dstOffset * elementSize).copyMemory(from: src + srcOffset * elementSize, byteCount: innerCount * elementSize)
        } else {
          for j in 0..<innerCount {
            (dst + (dstOffset + j) * elementSize).copyMemory(from: src + (srcOffset + j * innerSrcStride) * elementSize, byteCount: elementSize)
          }
        }
        dstOffset += innerCount
        if rank == 1 { break }
        var d = rank - 2
        while d >= 0 {
          indices[d] += 1
          if indices[d] < shape[d] { break }
          indices[d] = 0
          d -= 1
        }
        if d < 0 { break }
      }
    }
  }
#else
  enum CoreMLSession {
    static func make(plan: SessionPlan) -> (any EngineSession)? { nil }
    static func loadsNatively(_ plan: SessionPlan) -> Bool { false }
  }
#endif
