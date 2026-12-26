import CoreGraphics
import Foundation

/// A part of the photo with its own tools. Every place in it is 0…1 across and down the upright photo, before the crop
/// section: a mask stays where it is in the photo when the crop or a turn changes.
public struct EditMask: Codable, Hashable, Sendable, Identifiable {
    /// A photo has at most this many.
    public static let most = 20

    /// One step of its area, in the order they were made.
    public struct Part: Codable, Hashable, Sendable {
        public var shape: Shape
        /// False: it takes away from the parts before it.
        public var adds: Bool

        public init(_ shape: Shape, adds: Bool = true) { (self.shape, self.adds) = (shape, adds) }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            shape = try c.decode(Shape.self, forKey: .shape)
            adds = try c.value(.adds, or: true, needed: decoder.needsWholeEdit)
        }
    }

    public enum Shape: Codable, Hashable, Sendable {
        case picture(MaskPicture)
        case brush(BrushStroke)
        case linear(LinearEdge)
        case radial(RadialEdge)
    }

    /// All from -100 to 100. Temperature 100 is 100 mired warmer (`EditRecipe.warmer`).
    public struct Colour: Codable, Hashable, Sendable {
        public var temperature: Double = 0
        public var tint: Double = 0
        public var vibrance: Double = 0
        public var saturation: Double = 0
        public init() {}
        public var isDefault: Bool { self == Colour() }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)?.clamped(to: EditRecipe.signedRange) ?? 0
            tint = try c.decodeIfPresent(Double.self, forKey: .tint)?.clamped(to: EditRecipe.signedRange) ?? 0
            vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance)?.clamped(to: EditRecipe.signedRange) ?? 0
            saturation = try c.decodeIfPresent(Double.self, forKey: .saturation)?.clamped(to: EditRecipe.signedRange) ?? 0
        }
    }

    public var id: UUID
    public var parts: [Part]
    /// "Everything else".
    public var isInverted = false
    public var light = EditRecipe.Light()
    public var color = Colour()
    /// `enhanced` has no meaning here.
    public var detail = EditRecipe.Detail()

    public init(id: UUID = UUID(), parts: [Part] = []) { (self.id, self.parts) = (id, parts) }

    /// Its tools are at zero: the photo is the same with and without it.
    public var isDefault: Bool { light.isDefault && color.isDefault && detail.isDefault }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), needed = decoder.needsWholeEdit
        // Without its own, the place in the list gives the id: the same at every reading, another one for each mask.
        let place = decoder.codingPath.last?.intValue ?? 0
        id = try c.decodeIfPresent(UUID.self, forKey: .id)
            ?? UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(clamping: place)))
        parts = try c.value(.parts, or: [], needed: needed)
        isInverted = try c.value(.isInverted, or: false, needed: needed)
        light = try c.value(.light, or: EditRecipe.Light(), needed: needed)
        color = try c.value(.color, or: Colour(), needed: needed)
        detail = try c.value(.detail, or: EditRecipe.Detail(), needed: needed)
    }
}

extension CGPoint {
    /// Beside the photo is a good place for an edge or a middle; this far away is a damaged one.
    fileprivate var clamped: CGPoint {
        let range = -100.0...100
        return CGPoint(x: Double(x).clamped(to: range), y: Double(y).clamped(to: range))
    }
}

/// An area as a small picture: grey, 8 bits, white is in the mask. PNG data; `RollIngest` makes and reads it.
public struct MaskPicture: Codable, Hashable, Sendable {
    /// The long edge of a new one, in pixels.
    public static let longEdge = 1536

    public var png: Data
    public init(png: Data) { self.png = png }
}

/// One stroke of a round brush with a soft edge.
public struct BrushStroke: Codable, Hashable, Sendable {
    public private(set) var points: [CGPoint]
    /// The width of the brush, as a part of the photo's long edge.
    public var size: Double

    public init(points: [CGPoint], size: Double) {
        self.points = points.map(Self.rounded)
        self.size = size
    }

    public mutating func add(_ point: CGPoint) { points.append(Self.rounded(point)) }

    /// Four digits are finer than a pixel on any screen, and keep the stored text short.
    private static func rounded(_ point: CGPoint) -> CGPoint {
        func short(_ value: Double) -> Double { (value * 10_000).rounded() / 10_000 }
        return CGPoint(x: short(point.x), y: short(point.y))
    }

    private enum CodingKeys: String, CodingKey { case xy, size }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let xy = try c.decode([Double].self, forKey: .xy)
        points = stride(from: 0, to: xy.count - 1, by: 2).map { CGPoint(x: xy[$0], y: xy[$0 + 1]) }
        size = try c.decode(Double.self, forKey: .size)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(points.flatMap { [Double($0.x), Double($0.y)] }, forKey: .xy)
        try c.encode(size, forKey: .size)
    }
}

/// Full on the side of `from`, gone from `to` on.
public struct LinearEdge: Codable, Hashable, Sendable {
    public var from, to: CGPoint
    public init(from: CGPoint, to: CGPoint) { (self.from, self.to) = (from, to) }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), needed = decoder.needsWholeEdit
        from = try c.value(.from, or: CGPoint(x: 0.5, y: 0), needed: needed).clamped
        to = try c.value(.to, or: CGPoint(x: 0.5, y: 1), needed: needed).clamped
    }
}

/// Full in the middle of an ellipse, gone at its edge.
public struct RadialEdge: Codable, Hashable, Sendable {
    public var centre: CGPoint
    /// Half of its width and height, both as a part of the photo's long edge.
    public var radiusX, radiusY: Double
    /// Clockwise, in degrees.
    public var angle: Double
    /// 0: a hard edge; 1: it fades from the middle on.
    public var softness: Double

    public init(centre: CGPoint, radiusX: Double, radiusY: Double, angle: Double = 0, softness: Double = 0.5) {
        (self.centre, self.radiusX, self.radiusY) = (centre, radiusX, radiusY)
        (self.angle, self.softness) = (angle, softness)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), needed = decoder.needsWholeEdit
        centre = try c.value(.centre, or: CGPoint(x: 0.5, y: 0.5), needed: needed).clamped
        radiusX = try c.value(.radiusX, or: 0.25, needed: needed).clamped(to: 0...100)
        radiusY = try c.value(.radiusY, or: 0.25, needed: needed).clamped(to: 0...100)
        angle = try c.value(.angle, or: 0, needed: needed).clamped(to: -360...360)
        softness = try c.value(.softness, or: 0.5, needed: needed).clamped(to: 0...1)
    }
}
