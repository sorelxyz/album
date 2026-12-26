import CoreGraphics
import Foundation

/// The aspect lock of a crop.
public enum CropAspect: Hashable, Sendable, Codable {
    /// The photo's own ratio (after its quarter turns), Lightroom's "As shot" and "Original".
    case original
    /// No lock ("Custom" in Lightroom's handle drags): every handle moves freely.
    case free
    /// A fixed ratio. The two numbers say nothing about orientation: the crop's orientation decides
    /// which one is the width ("2 × 3" is 3:2 wide on a landscape crop).
    case ratio(width: Double, height: Double)

    /// The shapes of the Crop part, after Original and Free.
    public static let presets: [CropAspect] = [
        .ratio(width: 1, height: 1), .ratio(width: 4, height: 5), .ratio(width: 3, height: 2),
        .ratio(width: 16, height: 9), .ratio(width: 5, height: 7),
    ]

    /// True for the same shape, wide or tall: "2 × 3" is "3 × 2".
    public func isSameShape(as other: CropAspect) -> Bool {
        guard case .ratio(let width, let height) = self, case .ratio(let otherWidth, let otherHeight) = other else {
            return self == other
        }
        let ratio = max(width, height) / min(width, height)
        return abs(ratio - max(otherWidth, otherHeight) / min(otherWidth, otherHeight)) < 1e-9
    }

    /// The longest side may be at most this many times the shortest one.
    public static let maxRatio = 20.0

    /// A ratio the user typed, or nil when it is not usable (not a positive number, or longer
    /// than `maxRatio` to 1).
    public static func custom(width: Double, height: Double) -> CropAspect? {
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              max(width, height) / min(width, height) <= maxRatio
        else { return nil }
        return .ratio(width: width, height: height)
    }

    private enum CodingKeys: String, CodingKey { case kind, width, height }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "original": self = .original
        case "free": self = .free
        case "ratio":
            let width = try c.decode(Double.self, forKey: .width)
            let height = try c.decode(Double.self, forKey: .height)
            guard let aspect = Self.custom(width: width, height: height) else {
                throw DecodingError.dataCorruptedError(forKey: .width, in: c, debugDescription: "Unusable ratio")
            }
            self = aspect
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown aspect")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .original: try c.encode("original", forKey: .kind)
        case .free: try c.encode("free", forKey: .kind)
        case .ratio(let width, let height):
            try c.encode("ratio", forKey: .kind)
            try c.encode(width, forKey: .width)
            try c.encode(height, forKey: .height)
        }
    }
}

/// The orientation of a locked crop aspect.
public enum CropOrientation: String, Hashable, Sendable, Codable {
    case landscape, portrait

    public var toggled: CropOrientation { self == .landscape ? .portrait : .landscape }
}

/// A rectangle normalized to 0…1 (origin top left, y down).
public struct CropRect: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let full = CropRect(x: 0, y: 0, width: 1, height: 1)

    /// Smaller parts of the frame than this are not a crop: the rectangle becomes the full frame.
    static let minimumSide = 0.001

    /// The rectangle cut to the unit square; the full frame when it is not a finite, positive
    /// rectangle or almost nothing of it is in the square. Values within rounding of the full
    /// frame snap to it.
    public var validated: CropRect {
        guard [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else { return .full }
        let minX = max(0, x), minY = max(0, y)
        let maxX = min(1, x + width), maxY = min(1, y + height)
        guard maxX - minX >= Self.minimumSide, maxY - minY >= Self.minimumSide else { return .full }
        let snap = 1e-9
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < snap }
        if near(minX, 0), near(minY, 0), near(maxX, 1), near(maxY, 1) { return .full }
        // Inside already: unchanged (no rounding from the cut).
        if x >= 0, y >= 0, x + width <= 1, y + height <= 1 { return self }
        return CropRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// The rectangle in pixels of `frame`.
    public func pixels(in frame: CGSize) -> CGRect {
        CGRect(x: x * frame.width, y: y * frame.height, width: width * frame.width, height: height * frame.height)
    }

    /// `rect` (pixels of `frame`) normalized and validated.
    public init(pixels rect: CGRect, in frame: CGSize) {
        guard frame.width > 0, frame.height > 0 else {
            self = .full
            return
        }
        self = CropRect(
            x: rect.minX / frame.width, y: rect.minY / frame.height,
            width: rect.width / frame.width, height: rect.height / frame.height
        ).validated
    }
}

extension EditRecipe {
    /// Flip, then quarter turns, then perspective, then straighten, then crop, in that order (as the renderer applies
    /// them).
    ///
    /// The crop rectangle is normalized in the frame of the turned photo; the photo gets its perspective and is straightened
    /// inside that frame. The renderer always constrains the rectangle to the straightened photo
    /// (`CropGeometry`), so a recipe never renders empty corners, also when its stored rectangle is
    /// too large for its angle.
    public struct Crop: Codable, Hashable, Sendable {
        public var enabled = true
        /// The photo is mirrored left to right.
        public var flipped = false
        /// Quarter turns clockwise, 0…3 ("Rotate right" adds one).
        public var quarterTurns = 0
        /// The straighten angle in degrees; positive turns the photo clockwise.
        public var angle: Double = 0
        /// "Up and down" and "Left and right", −100…100 (see `CropTilt`). Only written to JSON when they are not 0, so a
        /// recipe without them is the same text as before they existed.
        public var vertical: Double = 0
        public var horizontal: Double = 0
        public var aspect: CropAspect = .original
        /// The orientation of the aspect lock; nil follows the turned photo.
        public var orientation: CropOrientation?
        /// The part to keep, in the frame of the turned photo.
        public var rect: CropRect = .full

        public init(
            quarterTurns: Int = 0, angle: Double = 0, vertical: Double = 0, horizontal: Double = 0,
            aspect: CropAspect = .original, orientation: CropOrientation? = nil, rect: CropRect = .full
        ) {
            self.quarterTurns = Self.normalizedTurns(quarterTurns)
            self.angle = angle.clamped(to: EditRecipe.angleRange)
            self.vertical = vertical.clamped(to: EditRecipe.signedRange)
            self.horizontal = horizontal.clamped(to: EditRecipe.signedRange)
            self.aspect = aspect
            self.orientation = orientation
            self.rect = rect.validated
        }

        /// True for the whole photo, not mirrored, unturned and straight. The aspect lock alone is no edit: it
        /// renders nothing, so a recipe with only an aspect choice is an identity (and is not saved).
        public var isDefault: Bool {
            !flipped && quarterTurns == 0 && tilt == .zero && rect == .full
        }

        /// The three sliders.
        public var tilt: CropTilt { CropTilt(angle: angle, vertical: vertical, horizontal: horizontal) }

        private enum CodingKeys: String, CodingKey {
            case enabled, flipped, quarterTurns, angle, vertical, horizontal, aspect, orientation, rect
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
            flipped = (try? c.decodeIfPresent(Bool.self, forKey: .flipped)) ?? false
            quarterTurns = Self.normalizedTurns((try? c.decodeIfPresent(Int.self, forKey: .quarterTurns)) ?? 0)
            angle = ((try? c.decodeIfPresent(Double.self, forKey: .angle)) ?? 0).clamped(to: EditRecipe.angleRange)
            vertical = ((try? c.decodeIfPresent(Double.self, forKey: .vertical)) ?? 0).clamped(to: EditRecipe.signedRange)
            horizontal = ((try? c.decodeIfPresent(Double.self, forKey: .horizontal)) ?? 0).clamped(to: EditRecipe.signedRange)
            aspect = (try? c.decodeIfPresent(CropAspect.self, forKey: .aspect)) ?? .original
            orientation = (try? c.decodeIfPresent(CropOrientation.self, forKey: .orientation)) ?? nil
            rect = ((try? c.decodeIfPresent(CropRect.self, forKey: .rect)) ?? .full).validated
        }

        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(enabled, forKey: .enabled)
            try c.encode(flipped, forKey: .flipped)
            try c.encode(quarterTurns, forKey: .quarterTurns)
            try c.encode(angle, forKey: .angle)
            if vertical != 0 { try c.encode(vertical, forKey: .vertical) }
            if horizontal != 0 { try c.encode(horizontal, forKey: .horizontal) }
            try c.encode(aspect, forKey: .aspect)
            try c.encodeIfPresent(orientation, forKey: .orientation)
            try c.encode(rect, forKey: .rect)
        }

        static func normalizedTurns(_ turns: Int) -> Int {
            ((turns % 4) + 4) % 4
        }

        // MARK: Geometry

        /// The size of the photo after the quarter turns.
        public func turnedSize(sourceSize: CGSize) -> CGSize {
            quarterTurns % 2 == 0 ? sourceSize : CGSize(width: sourceSize.height, height: sourceSize.width)
        }

        public func geometry(sourceSize: CGSize) -> CropGeometry {
            CropGeometry(
                frame: turnedSize(sourceSize: sourceSize), angle: angle, vertical: vertical, horizontal: horizontal)
        }

        /// The orientation the aspect lock has now: the set one, or the turned photo's.
        public func effectiveOrientation(sourceSize: CGSize) -> CropOrientation {
            if let orientation { return orientation }
            let frame = turnedSize(sourceSize: sourceSize)
            return frame.width >= frame.height ? .landscape : .portrait
        }

        /// The shape the orientation toggle shows: the locked aspect's orientation, or for Free the
        /// crop's own shape.
        public func shapeOrientation(sourceSize: CGSize) -> CropOrientation {
            guard aspect == .free else { return effectiveOrientation(sourceSize: sourceSize) }
            let rect = pixelRect(sourceSize: sourceSize)
            return rect.width >= rect.height ? .landscape : .portrait
        }

        /// The locked width / height in pixels; nil for Free.
        public func pixelRatio(sourceSize: CGSize) -> Double? {
            let frame = turnedSize(sourceSize: sourceSize)
            let orientation = effectiveOrientation(sourceSize: sourceSize)
            switch aspect {
            case .free:
                return nil
            case .original:
                guard frame.width > 0, frame.height > 0 else { return nil }
                let long = max(frame.width, frame.height), short = min(frame.width, frame.height)
                return orientation == .landscape ? long / short : short / long
            case .ratio(let width, let height):
                let long = max(width, height), short = min(width, height)
                return orientation == .landscape ? long / short : short / long
            }
        }

        /// The kept part in pixels of the turned photo, constrained to the straightened photo.
        public func pixelRect(sourceSize: CGSize) -> CGRect {
            let frame = turnedSize(sourceSize: sourceSize)
            return geometry(sourceSize: sourceSize).constrained(rect.validated.pixels(in: frame))
        }

        /// The size of the render at full resolution, in whole pixels.
        public func outputSize(sourceSize: CGSize) -> CGSize {
            let rect = pixelRect(sourceSize: sourceSize)
            return CGSize(width: max(1, rect.width.rounded()), height: max(1, rect.height.rounded()))
        }

        // MARK: Changes

        /// Locks a new aspect: the largest crop with it, centred in the photo. Free keeps the crop.
        public mutating func setAspect(_ aspect: CropAspect, sourceSize: CGSize) {
            self.aspect = aspect
            guard aspect != .free else { return }
            refit(ratio: pixelRatio(sourceSize: sourceSize), sourceSize: sourceSize)
        }

        /// Locks a shape the way its words say it: "4:5" is tall and "3:2" is wide, whatever the photo is.
        public mutating func setShape(_ aspect: CropAspect, sourceSize: CGSize) {
            orientation = if case .ratio(let width, let height) = aspect, width != height {
                width > height ? .landscape : .portrait
            } else {
                nil
            }
            setAspect(aspect, sourceSize: sourceSize)
        }

        /// Turns the aspect lock between landscape and portrait (Free: the crop's own shape), then
        /// fits the largest crop with it, centred in the photo.
        public mutating func toggleOrientation(sourceSize: CGSize) {
            if aspect == .free {
                let current = pixelRect(sourceSize: sourceSize)
                guard current.width > 0, current.height > 0 else { return }
                refit(ratio: current.height / current.width, sourceSize: sourceSize)
                return
            }
            orientation = effectiveOrientation(sourceSize: sourceSize).toggled
            refit(ratio: pixelRatio(sourceSize: sourceSize), sourceSize: sourceSize)
        }

        /// A quarter turn; the crop turns with the photo.
        public mutating func rotate(clockwise: Bool, sourceSize: CGSize) {
            let r = rect.validated
            quarterTurns = Self.normalizedTurns(quarterTurns + (clockwise ? 1 : -1))
            rect = clockwise
                ? CropRect(x: 1 - r.y - r.height, y: r.x, width: r.height, height: r.width).validated
                : CropRect(x: r.y, y: 1 - r.x - r.width, width: r.height, height: r.width).validated
            orientation = orientation?.toggled
            // What was up is now at the right, or at the left.
            (vertical, horizontal) = clockwise ? (horizontal, Self.negated(vertical)) : (Self.negated(horizontal), vertical)
            setPixelRect(rect.pixels(in: turnedSize(sourceSize: sourceSize)), sourceSize: sourceSize)
        }

        /// Mirrors what is on the screen left to right; the crop goes with the photo. The mirror is stored
        /// before the turns, so the turns and the angle change direction.
        public mutating func flip() {
            let r = rect.validated
            flipped.toggle()
            quarterTurns = Self.normalizedTurns(-quarterTurns)
            angle = Self.negated(angle)
            horizontal = Self.negated(horizontal)
            rect = CropRect(x: 1 - r.x - r.width, y: r.y, width: r.width, height: r.height).validated
        }

        /// Mirrors what is on the screen top to bottom: a mirror left to right and a half turn.
        public mutating func flipUpsideDown() {
            flip()
            let r = rect.validated
            quarterTurns = Self.normalizedTurns(quarterTurns + 2)
            vertical = Self.negated(vertical)
            horizontal = Self.negated(horizontal)
            rect = CropRect(x: 1 - r.x - r.width, y: 1 - r.y - r.height, width: r.width, height: r.height).validated
        }

        /// Never −0, which is another text in JSON.
        private static func negated(_ value: Double) -> Double { value == 0 ? 0 : -value }

        /// Sets the straighten angle (clamped). The crop is `base` (the crop when straightening
        /// started) constrained to the photo at the new angle, so turning back gives it back.
        public mutating func straighten(to angle: Double, base: CropRect, sourceSize: CGSize) {
            tilt(to: CropTilt(angle: angle, vertical: vertical, horizontal: horizontal), base: base, sourceSize: sourceSize)
        }

        /// Sets the three sliders (clamped), with `base` as in `straighten`.
        public mutating func tilt(to tilt: CropTilt, base: CropRect, sourceSize: CGSize) {
            angle = tilt.angle.clamped(to: EditRecipe.angleRange)
            vertical = tilt.vertical.clamped(to: EditRecipe.signedRange)
            horizontal = tilt.horizontal.clamped(to: EditRecipe.signedRange)
            setPixelRect(base.validated.pixels(in: turnedSize(sourceSize: sourceSize)), sourceSize: sourceSize)
        }

        /// The crop to straighten from when no earlier crop is known (a new session): when the
        /// stored crop is as large as the tilted photo allows around its centre (the constraint
        /// shrank it), the largest crop with its shape and centre on the straight photo; otherwise
        /// the stored crop. Straightening back to 0° from it gives the crop its full size again.
        public func straightenBase(sourceSize: CGSize) -> CropRect {
            let current = rect.validated
            guard angle != 0 else { return current }
            let pixels = pixelRect(sourceSize: sourceSize)
            guard pixels.width > 0, pixels.height > 0 else { return current }
            let ratio = pixels.width / pixels.height
            let centre = CGPoint(x: pixels.midX, y: pixels.midY)
            let largest = geometry(sourceSize: sourceSize).largest(ratio: ratio, centre: centre)
            guard abs(largest.width - pixels.width) <= 0.5 else { return current }
            let straight = CropGeometry(frame: turnedSize(sourceSize: sourceSize), angle: 0)
            return CropRect(pixels: straight.largest(ratio: ratio, centre: centre), in: turnedSize(sourceSize: sourceSize))
        }

        /// Sets the crop from pixels of the turned photo, constrained to the straightened photo.
        public mutating func setPixelRect(_ pixels: CGRect, sourceSize: CGSize) {
            let frame = turnedSize(sourceSize: sourceSize)
            let constrained = geometry(sourceSize: sourceSize).constrained(pixels)
            rect = CropRect(pixels: constrained, in: frame)
        }

        private mutating func refit(ratio: Double?, sourceSize: CGSize) {
            let frame = turnedSize(sourceSize: sourceSize)
            let centre = CGPoint(x: frame.width / 2, y: frame.height / 2)
            setPixelRect(geometry(sourceSize: sourceSize).largest(ratio: ratio, centre: centre), sourceSize: sourceSize)
        }
    }

    /// The straighten angle in degrees.
    public static let angleRange: ClosedRange<Double> = -45...45

    /// The size of the full-resolution render of a photo of `sourceSize` (after its orientation).
    public func outputSize(sourceSize: CGSize) -> CGSize {
        (crop.enabled ? crop : Crop()).outputSize(sourceSize: sourceSize)
    }
}
