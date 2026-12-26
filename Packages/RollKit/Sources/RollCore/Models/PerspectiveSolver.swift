import CoreGraphics
import Foundation

/// A line on the photo that should be upright or level, in pixels of the turned photo (origin top left, y down).
public struct StraightLine: Hashable, Sendable {
    public enum Axis: Hashable, Sendable { case vertical, horizontal }

    public var start: CGPoint
    public var end: CGPoint
    public var axis: Axis

    public init(start: CGPoint, end: CGPoint, axis: Axis) {
        self.start = start
        self.end = end
        self.axis = axis
    }

    /// A line drawn on the frame: it should be upright when it looks more upright than level.
    public init(_ from: CGPoint, _ to: CGPoint, in geometry: CropGeometry) {
        self.init(
            start: geometry.photoPoint(ofFrame: from), end: geometry.photoPoint(ofFrame: to),
            axis: abs(to.x - from.x) > abs(to.y - from.y) ? .horizontal : .vertical)
    }
}

/// Finds the sliders that make lines straight: the smallest change that puts every line on its axis as well as possible.
public enum PerspectiveSolver {
    /// Nil without a usable line. Upright lines alone never change "Left and right", and level ones never "Up and down".
    public static func tilt(lines: [StraightLine], frame: CGSize) -> CropTilt? {
        guard let solver = Solver(lines: lines.map { ($0, 1) }, frame: frame) else { return nil }
        return solver.solve(from: .zero).rounded
    }

    /// The same with a weight per line and a first guess, for the line detector. Not rounded. A slider that must not
    /// change is 0.
    public static func tilt(
        weighted lines: [(StraightLine, Double)], frame: CGSize, from start: CropTilt, changesVertical: Bool = true,
        changesHorizontal: Bool = true
    ) -> CropTilt? {
        Solver(lines: lines, frame: frame, changesVertical: changesVertical, changesHorizontal: changesHorizontal)?
            .solve(from: start)
    }

    /// Levenberg–Marquardt on three angles in degrees: straighten, up and down, left and right.
    private struct Solver {
        private struct Segment {
            var start: SIMD2<Double>
            var end: SIMD2<Double>
            var isVertical: Bool
            var weight: Double
        }

        /// The cost of a degree. Far smaller than the error of a line, it only chooses between equal solutions: a photo
        /// that is only turned gets the straighten angle, and no perspective.
        private static let cost = SIMD3(4e-5, 3e-4, 3e-4)

        private let segments: [Segment]
        private let limit: SIMD3<Double>

        init?(
            lines: [(StraightLine, Double)], frame: CGSize, changesVertical: Bool = true, changesHorizontal: Bool = true
        ) {
            let edge = max(frame.width, frame.height)
            guard edge > 0, edge.isFinite else { return nil }
            segments = lines.compactMap { line, weight in
                let start = SIMD2((line.start.x - frame.width / 2) / edge, (line.start.y - frame.height / 2) / edge)
                let end = SIMD2((line.end.x - frame.width / 2) / edge, (line.end.y - frame.height / 2) / edge)
                let way = end - start
                guard way.x * way.x + way.y * way.y > 1e-8, weight > 0 else { return nil }
                return Segment(start: start, end: end, isVertical: line.axis == .vertical, weight: weight.squareRoot())
            }
            guard !segments.isEmpty else { return nil }
            let most = EditRecipe.signedRange.upperBound * CameraTurn.degreesPerStep
            limit = SIMD3(
                EditRecipe.angleRange.upperBound, changesVertical && segments.contains(where: \.isVertical) ? most : 0,
                changesHorizontal && segments.contains { !$0.isVertical } ? most : 0)
        }

        func solve(from start: CropTilt) -> CropTilt {
            var x = clamped(SIMD3(
                start.angle, start.vertical * CameraTurn.degreesPerStep, start.horizontal * CameraTurn.degreesPerStep))
            var residuals = residuals(x)
            var damping = 1e-3
            for _ in 0..<60 {
                // Normal equations with numeric derivatives.
                var a = [[Double]](repeating: [0, 0, 0], count: 3), b = SIMD3<Double>(repeating: 0)
                let step = 1e-4
                let slopes: [[Double]] = (0..<3).map { index in
                    guard limit[index] > 0 else { return [Double](repeating: 0, count: residuals.count) }
                    var moved = x
                    moved[index] += step
                    return zip(self.residuals(moved), residuals).map { ($0 - $1) / step }
                }
                for i in 0..<3 {
                    for j in 0..<3 { a[i][j] = zip(slopes[i], slopes[j]).reduce(0) { $0 + $1.0 * $1.1 } }
                    b[i] = -zip(slopes[i], residuals).reduce(0) { $0 + $1.0 * $1.1 }
                }
                var better = false
                while damping < 1e9 {
                    var damped = a
                    for i in 0..<3 { damped[i][i] = limit[i] > 0 ? a[i][i] * (1 + damping) + 1e-15 : 1 }
                    let next = clamped(x + Self.solution(damped, b))
                    let nextResiduals = self.residuals(next)
                    if Self.sum(nextResiduals) < Self.sum(residuals) {
                        let moved = next - x
                        better = max(abs(moved.x), abs(moved.y), abs(moved.z)) > 1e-5
                        (x, residuals) = (next, nextResiduals)
                        damping = max(damping / 8, 1e-9)
                        break
                    }
                    damping *= 8
                }
                guard better else { break }
            }
            return CropTilt(
                angle: x.x, vertical: x.y / CameraTurn.degreesPerStep, horizontal: x.z / CameraTurn.degreesPerStep)
        }

        private func clamped(_ x: SIMD3<Double>) -> SIMD3<Double> {
            SIMD3(
                min(max(x.x, -limit.x), limit.x), min(max(x.y, -limit.y), limit.y), min(max(x.z, -limit.z), limit.z))
        }

        /// How far each line is from its axis (the sine), then the cost of the three angles.
        private func residuals(_ x: SIMD3<Double>) -> [Double] {
            let turn = CameraTurn(longEdge: 1, verticalDegrees: x.y, horizontalDegrees: x.z)
            let c = cos(x.x * .pi / 180), s = sin(x.x * .pi / 180)
            var values = segments.map { segment in
                let way = turn.map(segment.end) - turn.map(segment.start)
                let length = (way.x * way.x + way.y * way.y).squareRoot()
                let across = segment.isVertical ? c * way.x - s * way.y : s * way.x + c * way.y
                return segment.weight * across / length
            }
            for index in 0..<3 { values.append(Self.cost[index] * x[index]) }
            return values
        }

        private static func sum(_ values: [Double]) -> Double { values.reduce(0) { $0 + $1 * $1 } }

        /// Cramer's rule for the 3 × 3 system.
        private static func solution(_ a: [[Double]], _ b: SIMD3<Double>) -> SIMD3<Double> {
            func determinant(_ m: [[Double]]) -> Double {
                m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
                    + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
            }
            let whole = determinant(a)
            guard whole != 0, whole.isFinite else { return SIMD3(repeating: 0) }
            var result = SIMD3<Double>(repeating: 0)
            for column in 0..<3 {
                var m = a
                for row in 0..<3 { m[row][column] = b[row] }
                result[column] = determinant(m) / whole
            }
            return result
        }
    }
}
