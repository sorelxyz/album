import Foundation

/// The parts of an ONNX model file (`ModelProto`, protobuf) that `FaceEmbedder` runs: the graph's
/// nodes in order, their attributes, and the float initializers. The weights stay in the
/// memory-mapped file until they are used.
struct ONNXModel {
    struct Node {
        var opType: String
        var inputs: [String]
        var outputs: [String]
        var ints: [String: [Int]] = [:]
        var floats: [String: Float] = [:]
    }

    struct Tensor {
        var dims: [Int]
        /// Little-endian float32 values.
        var data: Data
    }

    var nodes: [Node] = []
    var initializers: [String: Tensor] = [:]
    var inputNames: [String] = []
    var outputNames: [String] = []

    /// TensorProto.DataType FLOAT.
    private static let float32Type = 1

    init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        var model = ProtoReader(data, data.startIndex..<data.endIndex)
        var graph: Range<Data.Index>?
        while let field = try model.next() {
            if field.number == 7, case .bytes(let range) = field.value { graph = range }
        }
        guard let graph else { throw FaceModelError.invalidModel("The file has no graph.") }
        try readGraph(data, graph)
        guard !nodes.isEmpty, inputNames.count >= 1, outputNames.count == 1 else {
            throw FaceModelError.invalidModel("The graph has no nodes, inputs or single output.")
        }
    }

    private mutating func readGraph(_ data: Data, _ range: Range<Data.Index>) throws {
        var reader = ProtoReader(data, range)
        var valueInputs: [String] = []
        while let field = try reader.next() {
            guard case .bytes(let sub) = field.value else { continue }
            switch field.number {
            case 1: nodes.append(try Self.readNode(data, sub))
            case 5:
                let (name, tensor) = try Self.readTensor(data, sub)
                initializers[name] = tensor
            case 11: valueInputs.append(try Self.readName(data, sub))
            case 12: outputNames.append(try Self.readName(data, sub))
            default: break
            }
        }
        // Older files list the initializers as graph inputs too.
        inputNames = valueInputs.filter { initializers[$0] == nil }
    }

    private static func readName(_ data: Data, _ range: Range<Data.Index>) throws -> String {
        var reader = ProtoReader(data, range)
        while let field = try reader.next() {
            if field.number == 1, case .bytes(let sub) = field.value { return string(data, sub) }
        }
        throw FaceModelError.invalidModel("A value has no name.")
    }

    private static func readNode(_ data: Data, _ range: Range<Data.Index>) throws -> Node {
        var node = Node(opType: "", inputs: [], outputs: [])
        var reader = ProtoReader(data, range)
        while let field = try reader.next() {
            guard case .bytes(let sub) = field.value else { continue }
            switch field.number {
            case 1: node.inputs.append(string(data, sub))
            case 2: node.outputs.append(string(data, sub))
            case 4: node.opType = string(data, sub)
            case 5: try readAttribute(data, sub, into: &node)
            default: break
            }
        }
        return node
    }

    /// AttributeProto: name (1), f (2), i (3), floats (7), ints (8).
    private static func readAttribute(_ data: Data, _ range: Range<Data.Index>, into node: inout Node) throws {
        var name = ""
        var ints: [Int] = []
        var float: Float?
        var reader = ProtoReader(data, range)
        while let field = try reader.next() {
            switch (field.number, field.value) {
            case (1, .bytes(let sub)): name = string(data, sub)
            case (2, .fixed32(let bits)): float = Float(bitPattern: bits)
            case (3, .varint(let v)), (8, .varint(let v)): ints.append(Int(Int64(bitPattern: v)))
            case (8, .bytes(let sub)): ints.append(contentsOf: try packedVarints(data, sub))
            default: break
            }
        }
        if let float { node.floats[name] = float }
        if !ints.isEmpty { node.ints[name] = ints }
    }

    /// TensorProto: dims (1), data_type (2), float_data (4), name (8), raw_data (9).
    private static func readTensor(_ data: Data, _ range: Range<Data.Index>) throws -> (String, Tensor) {
        var dims: [Int] = []
        var type = 0
        var name = ""
        var raw: Data?
        var reader = ProtoReader(data, range)
        while let field = try reader.next() {
            switch (field.number, field.value) {
            case (1, .varint(let v)): dims.append(Int(Int64(bitPattern: v)))
            case (1, .bytes(let sub)): dims.append(contentsOf: try packedVarints(data, sub))
            case (2, .varint(let v)): type = Int(v)
            case (4, .bytes(let sub)): raw = data[sub]
            case (8, .bytes(let sub)): name = string(data, sub)
            case (9, .bytes(let sub)): raw = data[sub]
            default: break
            }
        }
        guard type == float32Type, let raw else {
            throw FaceModelError.invalidModel("The tensor \(name) is not stored as float32 values.")
        }
        let count = dims.reduce(1, *)
        guard raw.count == count * 4 else {
            throw FaceModelError.invalidModel("The tensor \(name) has \(raw.count) bytes for \(count) values.")
        }
        return (name, Tensor(dims: dims, data: raw))
    }

    private static func packedVarints(_ data: Data, _ range: Range<Data.Index>) throws -> [Int] {
        var reader = ProtoReader(data, range)
        var values: [Int] = []
        while !reader.atEnd { values.append(Int(Int64(bitPattern: try reader.varint()))) }
        return values
    }

    private static func string(_ data: Data, _ range: Range<Data.Index>) -> String {
        String(decoding: data[range], as: UTF8.self)
    }
}

/// Reads protobuf fields one after another from a range of `data`.
struct ProtoReader {
    enum Value {
        case varint(UInt64)
        case fixed64(UInt64)
        case bytes(Range<Data.Index>)
        case fixed32(UInt32)
    }

    struct Field {
        var number: Int
        var value: Value
    }

    private let data: Data
    private var position: Data.Index
    private let end: Data.Index

    init(_ data: Data, _ range: Range<Data.Index>) {
        self.data = data
        self.position = range.lowerBound
        self.end = range.upperBound
    }

    var atEnd: Bool { position >= end }

    mutating func next() throws -> Field? {
        guard !atEnd else { return nil }
        let key = try varint()
        let number = Int(key >> 3)
        switch key & 7 {
        case 0: return Field(number: number, value: .varint(try varint()))
        case 1: return Field(number: number, value: .fixed64(try fixed(8)))
        case 2:
            let length = Int(try varint())
            guard length >= 0, length <= end - position else { throw FaceModelError.invalidModel("A field runs past its end.") }
            let range = position..<(position + length)
            position += length
            return Field(number: number, value: .bytes(range))
        case 5: return Field(number: number, value: .fixed32(UInt32(try fixed(4))))
        default: throw FaceModelError.invalidModel("Unknown protobuf wire type \(key & 7).")
        }
    }

    mutating func varint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while position < end, shift < 64 {
            let byte = data[position]
            position += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        throw FaceModelError.invalidModel("A number is cut off.")
    }

    private mutating func fixed(_ size: Int) throws -> UInt64 {
        guard end - position >= size else { throw FaceModelError.invalidModel("A number is cut off.") }
        var result: UInt64 = 0
        for index in 0..<size { result |= UInt64(data[position + index]) << (8 * UInt64(index)) }
        position += size
        return result
    }
}
