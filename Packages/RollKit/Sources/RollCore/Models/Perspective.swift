import CoreGraphics
import Foundation

/// The three sliders that make lines straight.
public struct CropTilt: Hashable, Sendable {
    /// Straighten, in degrees; positive turns the photo clockwise.
    public var angle: Double
    /// "Up and down", −100…100: a positive value makes the top narrower. A house photographed from the street needs a
    /// negative one.
    public var vertical: Double
    /// "Left and right", −100…100: a positive value makes the left side narrower.
    public var horizontal: Double

    public init(angle: Double = 0, vertical: Double = 0, horizontal: Double = 0) {
        self.angle = angle
        self.vertical = vertical
        self.horizontal = horizontal
    }

    public static let zero = CropTilt()

    /// On the steps of the sliders and in their ranges (and never −0, which is another text in JSON).
    public var rounded: CropTilt {
        CropTilt(
            angle: ((angle * 10).rounded() / 10).clamped(to: EditRecipe.angleRange) + 0,
            vertical: vertical.rounded().clamped(to: EditRecipe.signedRange) + 0,
            horizontal: horizontal.rounded().clamped(to: EditRecipe.signedRange) + 0)
    }
}

/// The camera, turned up or down and left or right after the photo was taken.
///
/// The two values are one turn around one axis in the picture plane. So a quarter turn or a flip of the photo only swaps
/// or negates them, and shows exactly what was there before. Points are from the middle of the photo, y down, in any unit
/// that `longEdge` has too. The middle of the photo stays in the middle: the turn alone would move it out of the frame.
struct CameraTurn {
    /// One slider step, in degrees: 100 is enough for a house from the street with a 20 mm lens.
    static let degreesPerStep = 0.3
    /// A 35 mm lens on full frame, in long edges.
    static let focalLength = 35.0 / 36.0

    private let focal: Double
    /// The way in the picture plane that the turn follows.
    private let axis: SIMD2<Double>
    private let cosine: Double
    private let sine: Double
    /// Where the turn alone puts the middle.
    private let middle: SIMD2<Double>

    init(longEdge: Double, vertical: Double, horizontal: Double) {
        self.init(
            longEdge: longEdge, verticalDegrees: vertical * Self.degreesPerStep,
            horizontalDegrees: horizontal * Self.degreesPerStep)
    }

    init(longEdge: Double, verticalDegrees: Double, horizontalDegrees: Double) {
        focal = longEdge * Self.focalLength
        let degrees = (verticalDegrees * verticalDegrees + horizontalDegrees * horizontalDegrees).squareRoot()
        axis = degrees > 0 ? SIMD2(horizontalDegrees, verticalDegrees) / degrees : SIMD2(0, 0)
        cosine = cos(degrees * .pi / 180)
        sine = sin(degrees * .pi / 180)
        middle = axis * (focal * sine / cosine)
    }

    func map(_ point: SIMD2<Double>) -> SIMD2<Double> {
        let along = point.x * axis.x + point.y * axis.y
        let depth = cosine * focal - sine * along
        let moved = cosine * along + sine * focal
        return (point + axis * (moved - along)) * (focal / depth) - middle
    }

    func unmap(_ point: SIMD2<Double>) -> SIMD2<Double> {
        let seen = point + middle
        let moved = seen.x * axis.x + seen.y * axis.y
        let depth = cosine * focal + sine * moved
        let along = cosine * moved - sine * focal
        return (seen + axis * (along - moved)) * (focal / depth)
    }
}

/// `CameraTurn` for a photo in its frame, enlarged by the smallest factor that leaves no empty corner.
struct PerspectiveFrame {
    /// A side of the enlarged photo: the points with `normal · point <= distance` are on its inner side.
    struct Side {
        var normal: SIMD2<Double>
        var distance: Double
    }

    let turn: CameraTurn
    let scale: Double
    let sides: [Side]

    init(frame: CGSize, vertical: Double, horizontal: Double) {
        turn = CameraTurn(longEdge: max(frame.width, frame.height), vertical: vertical, horizontal: horizontal)
        let x = frame.width / 2, y = frame.height / 2
        let corners = [SIMD2(-x, -y), SIMD2(x, -y), SIMD2(x, y), SIMD2(-x, y)]
        let mapped = corners.map(turn.map)
        var scale = 0.0
        var sides: [Side] = []
        for index in 0..<4 {
            let from = mapped[index], way = mapped[(index + 1) % 4] - from
            let length = (way.x * way.x + way.y * way.y).squareRoot()
            // The middle is inside, so its side of the line is the inner one.
            var normal = SIMD2(way.y, -way.x) / max(length, .leastNonzeroMagnitude)
            var distance = normal.x * from.x + normal.y * from.y
            if distance < 0 { (normal, distance) = (-normal, -distance) }
            sides.append(Side(normal: normal, distance: distance))
            for corner in corners { scale = max(scale, (normal.x * corner.x + normal.y * corner.y) / distance) }
        }
        self.scale = scale
        self.sides = sides.map { Side(normal: $0.normal, distance: $0.distance * scale) }
    }

    func map(_ point: SIMD2<Double>) -> SIMD2<Double> { turn.map(point) * scale }
    func unmap(_ point: SIMD2<Double>) -> SIMD2<Double> { turn.unmap(point / scale) }
}
