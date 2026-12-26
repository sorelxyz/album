import CoreGraphics
import Foundation
import Metal
import MetalPerformanceShadersGraph

/// Turns aligned 112 × 112 face crops into embeddings. `FaceEmbedder` is the real one; tests use fakes.
public protocol FaceEmbedding: AnyObject {
    /// One L2-normalised vector per crop, in order.
    func embed(_ crops: [CGImage]) throws -> [[Float]]
}

/// Runs AuraFace-v1 (`glintr100.onnx`, an ArcFace ResNet-100) on the GPU with Metal Performance
/// Shaders Graph, read straight from the official ONNX file.
///
/// Input: `N×3×112×112` float32, RGB planes, `(pixel − 127.5) / 127.5`. Output: 512 floats per face,
/// L2-normalised. The graph holds about 260 MB of weights, so make one embedder and keep it. Not
/// thread-safe: use it from one actor or thread.
///
/// The model uses six ONNX operations (Conv, BatchNormalization, PRelu, Add, Flatten, Gemm); any
/// other operation makes `init` throw `FaceModelError.invalidModel`. The output matches ONNX Runtime
/// 1.32 (CPU) to about 3e-7 per value (`FaceEmbedderTests.testMatchesOnnxRuntimeReference`). Roll does
/// not use ONNX Runtime itself: its Swift package (`microsoft/onnxruntime-swift-package-manager`) was
/// removed from GitHub in November 2026, and this way needs no package at all.
public final class FaceEmbedder: FaceEmbedding {
    public static let inputSize = 112
    public static let dimension = 512
    /// Crops per GPU run.
    static let batchSize = 16

    private let graph: MPSGraph
    private let input: MPSGraphTensor
    private let output: MPSGraphTensor
    private let device: MPSGraphDevice
    private let queue: MTLCommandQueue

    public init(modelURL: URL) throws {
        guard let metal = MTLCreateSystemDefaultDevice(), let queue = metal.makeCommandQueue() else {
            throw FaceModelError.noMetalDevice
        }
        self.device = MPSGraphDevice(mtlDevice: metal)
        self.queue = queue
        let model = try ONNXModel(contentsOf: modelURL)
        let graph = MPSGraph()
        let size = NSNumber(value: Self.inputSize)
        let input = graph.placeholder(shape: [-1, 3, size, size], dataType: .float32, name: model.inputNames[0])
        self.graph = graph
        self.input = input
        self.output = try Self.build(model, in: graph, input: input)
    }

    public func embed(_ crops: [CGImage]) throws -> [[Float]] {
        guard !crops.isEmpty else { return [] }
        var vectors: [[Float]] = []
        for start in stride(from: 0, to: crops.count, by: Self.batchSize) {
            let batch = Array(crops[start..<min(crops.count, start + Self.batchSize)])
            var tensor: [Float] = []
            tensor.reserveCapacity(batch.count * 3 * Self.inputSize * Self.inputSize)
            for crop in batch { tensor += try Self.planes(crop) }
            vectors += try embed(tensor: tensor, batch: batch.count)
        }
        return vectors
    }

    /// Runs the model on `batch` inputs already laid out as `batch×3×112×112` and normalised.
    func embed(tensor: [Float], batch: Int) throws -> [[Float]] {
        let side = NSNumber(value: Self.inputSize)
        let shape: [NSNumber] = [NSNumber(value: batch), 3, side, side]
        let feed = tensor.withUnsafeBytes { bytes in
            MPSGraphTensorData(device: device, data: Data(bytes), shape: shape, dataType: .float32)
        }
        let results = graph.run(with: queue, feeds: [input: feed], targetTensors: [output], targetOperations: nil)
        guard let result = results[output] else { throw FaceModelError.invalidModel("The model gave no output.") }
        var raw = [Float](repeating: 0, count: batch * Self.dimension)
        raw.withUnsafeMutableBytes { result.mpsndarray().readBytes($0.baseAddress!, strideBytes: nil) }
        return (0..<batch).map { index in
            let vector = Array(raw[(index * Self.dimension)..<((index + 1) * Self.dimension)])
            let norm = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return norm > 0 ? vector.map { $0 / norm } : vector
        }
    }

    /// The crop as three planes (R, G, B), rows from the top, scaled to [−1, 1].
    static func planes(_ crop: CGImage) throws -> [Float] {
        let side = inputSize
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(crop, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { throw FaceModelError.invalidModel("The face crop could not be read.") }
        let count = side * side
        var planes = [Float](repeating: 0, count: 3 * count)
        for index in 0..<count {
            for channel in 0..<3 {
                planes[channel * count + index] = (Float(pixels[index * 4 + channel]) - 127.5) / 127.5
            }
        }
        return planes
    }

    // MARK: - Graph

    /// Builds the ONNX graph's nodes into `graph`, in file order (ONNX keeps them in dependency order).
    private static func build(_ model: ONNXModel, in graph: MPSGraph, input: MPSGraphTensor) throws -> MPSGraphTensor {
        var values: [String: MPSGraphTensor] = [model.inputNames[0]: input]
        var ranks: [String: Int] = [model.inputNames[0]: 4]

        func weight(_ name: String) throws -> ONNXModel.Tensor {
            guard let tensor = model.initializers[name] else { throw FaceModelError.invalidModel("No weights named \(name).") }
            return tensor
        }
        func constant(_ name: String, shape: [Int]) throws -> MPSGraphTensor {
            let tensor = try weight(name)
            guard shape.reduce(1, *) == tensor.dims.reduce(1, *) else {
                throw FaceModelError.invalidModel("\(name) has shape \(tensor.dims), expected \(shape).")
            }
            return graph.constant(tensor.data, shape: shape.map { NSNumber(value: $0) }, dataType: .float32)
        }
        func value(_ name: String) throws -> (MPSGraphTensor, Int) {
            guard let tensor = values[name], let rank = ranks[name] else {
                throw FaceModelError.invalidModel("The value \(name) is used before it is made.")
            }
            return (tensor, rank)
        }
        /// A per-channel parameter of `count` values, shaped to broadcast over a tensor of `rank`.
        func channelShape(_ count: Int, rank: Int) -> [Int] {
            rank == 4 ? [1, count, 1, 1] : [1, count]
        }

        for node in model.nodes {
            guard let out = node.outputs.first else { continue }
            let result: MPSGraphTensor
            var rank = 4
            switch node.opType {
            case "Conv":
                let (x, _) = try value(node.inputs[0])
                let w = try weight(node.inputs[1])
                guard w.dims.count == 4 else { throw FaceModelError.invalidModel("Conv weights must have rank 4.") }
                let strides = node.ints["strides"] ?? [1, 1]
                let pads = node.ints["pads"] ?? [0, 0, 0, 0]
                let dilations = node.ints["dilations"] ?? [1, 1]
                let groups = node.ints["group"]?.first ?? 1
                guard strides.count == 2, pads.count == 4, dilations.count == 2,
                      let descriptor = MPSGraphConvolution2DOpDescriptor(
                          strideInX: strides[1], strideInY: strides[0],
                          dilationRateInX: dilations[1], dilationRateInY: dilations[0], groups: groups,
                          paddingLeft: pads[1], paddingRight: pads[3], paddingTop: pads[0], paddingBottom: pads[2],
                          paddingStyle: .explicit, dataLayout: .NCHW, weightsLayout: .OIHW)
                else { throw FaceModelError.invalidModel("Unsupported Conv attributes.") }
                let weights = try constant(node.inputs[1], shape: w.dims)
                var y = graph.convolution2D(x, weights: weights, descriptor: descriptor, name: nil)
                if node.inputs.count > 2, !node.inputs[2].isEmpty {
                    y = graph.addition(y, try constant(node.inputs[2], shape: [1, w.dims[0], 1, 1]), name: nil)
                }
                result = y
            case "BatchNormalization":
                let (x, xRank) = try value(node.inputs[0])
                let count = try weight(node.inputs[1]).dims.reduce(1, *)
                let shape = channelShape(count, rank: xRank)
                result = graph.normalize(
                    x, mean: try constant(node.inputs[3], shape: shape), variance: try constant(node.inputs[4], shape: shape),
                    gamma: try constant(node.inputs[1], shape: shape), beta: try constant(node.inputs[2], shape: shape),
                    epsilon: node.floats["epsilon"] ?? 1e-5, name: nil)
                rank = xRank
            case "PRelu":
                let (x, xRank) = try value(node.inputs[0])
                let count = try weight(node.inputs[1]).dims.reduce(1, *)
                let slope = try constant(node.inputs[1], shape: channelShape(count, rank: xRank))
                let zero = graph.constant(0, dataType: .float32)
                result = graph.addition(
                    graph.maximum(x, zero, name: nil),
                    graph.multiplication(slope, graph.minimum(x, zero, name: nil), name: nil), name: nil)
                rank = xRank
            case "Add":
                let (a, aRank) = try value(node.inputs[0])
                let (b, _) = try value(node.inputs[1])
                result = graph.addition(a, b, name: nil)
                rank = aRank
            case "Flatten":
                guard (node.ints["axis"]?.first ?? 1) == 1 else { throw FaceModelError.invalidModel("Flatten needs axis 1.") }
                let (x, _) = try value(node.inputs[0])
                result = graph.reshape(x, shape: [-1, NSNumber(value: Self.flattenedCount(model, before: node))], name: nil)
                rank = 2
            case "Gemm":
                guard (node.floats["alpha"] ?? 1) == 1, (node.floats["beta"] ?? 1) == 1,
                      (node.ints["transA"]?.first ?? 0) == 0, (node.ints["transB"]?.first ?? 0) == 1
                else { throw FaceModelError.invalidModel("Only Gemm with transB = 1 is supported.") }
                let (x, _) = try value(node.inputs[0])
                let w = try weight(node.inputs[1])
                guard w.dims.count == 2 else { throw FaceModelError.invalidModel("Gemm weights must have rank 2.") }
                let weights = graph.transposeTensor(try constant(node.inputs[1], shape: w.dims), dimension: 0, withDimension: 1, name: nil)
                var y = graph.matrixMultiplication(primary: x, secondary: weights, name: nil)
                if node.inputs.count > 2, !node.inputs[2].isEmpty {
                    y = graph.addition(y, try constant(node.inputs[2], shape: [1, w.dims[0]]), name: nil)
                }
                result = y
                rank = 2
            default:
                throw FaceModelError.invalidModel("The operation \(node.opType) is not supported.")
            }
            values[out] = result
            ranks[out] = rank
        }
        guard let output = values[model.outputNames[0]] else {
            throw FaceModelError.invalidModel("The graph does not make its output \(model.outputNames[0]).")
        }
        return output
    }

    /// The width of the Flatten output: the input of the Gemm that reads it has that many columns.
    private static func flattenedCount(_ model: ONNXModel, before flatten: ONNXModel.Node) -> Int {
        let out = flatten.outputs.first ?? ""
        for node in model.nodes where node.opType == "Gemm" && node.inputs.first == out {
            if let w = model.initializers[node.inputs[1]], w.dims.count == 2 { return w.dims[1] }
        }
        return -1
    }
}
