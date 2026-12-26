import Accelerate
import CoreGraphics
import Foundation

/// Finds where the photo is in the answer. The model often moves or scales the picture by a few pixels; edges that do
/// not lie on each other would show as double lines.
///
/// Both pictures are first made independent of light and contrast (each value against its neighbourhood), so a photo
/// that became evening still fits. A coarse search finds the place to about a hundredth of the width; then
/// least squares on finer and finer grids finds shift and scale to a part of a pixel. Things that the model changed
/// count little, because they fit badly.
struct Registration {
    /// The placement to use: the measured one, or the expected one when the measurement is not trustworthy.
    var placement: Placement
    var isTrusted: Bool
    /// How well the pictures agree at `placement`, from −1 to 1.
    var agreement: Double

    /// A correct placement never differs more than this from the expected one, as a share of the width or height.
    static let largestMove = 0.08
    /// Below this the pictures have too little in common.
    static let smallestAgreement = 0.3

    /// - Parameters:
    ///   - photo: the brightness of the photo on the measuring grid.
    ///   - weight: how much each pixel of that grid counts (0 in the painted part).
    ///   - answer: the answer, all of it.
    ///   - expected: the placements to start from, on the grid of `photo`; the first one is the most likely.
    static func measure(photo: Plane, weight: Plane, answer: Raster, expected: [Placement]) -> Registration {
        let fallback = expected[0]
        let grids = sizes(width: photo.width, height: photo.height)

        // The coarse search, over every expected placement.
        var best: (placement: Placement, score: Double)?
        let coarse = grids[0]
        let small = Level(photo: photo, weight: weight, size: coarse)
        for (index, start) in expected.enumerated() {
            let there = small.answer(answer, at: start)
            guard var found = small.search(there) else { continue }
            // The likely placement wins when another one is only a little better.
            found.score -= Double(index) * 0.05
            if found.score > best?.score ?? -1 { best = (small.compose(start, found.move), found.score) }
        }
        guard var placement = best?.placement else {
            return Registration(placement: fallback, isTrusted: false, agreement: 0)
        }

        // The fine search. Every grid measures against the picture at the placement of the grid before.
        var agreement = 0.0
        for size in grids.dropFirst() {
            let level = Level(photo: photo, weight: weight, size: size)
            let there = level.answer(answer, at: placement)
            let move = level.refine(there)
            placement = level.compose(placement, move)
            agreement = level.agreement(there, moved: move)
        }

        // Trust it only when it says more than the expected placement does.
        let last = Level(photo: photo, weight: weight, size: grids[grids.count - 1])
        let before = last.agreement(last.answer(answer, at: fallback), moved: Move())
        let start = nearest(to: placement, of: expected)
        let isNear = distance(placement, start, width: photo.width, height: photo.height) <= largestMove
        guard agreement >= smallestAgreement, agreement >= before, isNear else {
            return Registration(placement: fallback, isTrusted: false, agreement: before)
        }

        // A direction without texture (along a horizon) cannot be measured: it stays as expected.
        for keep in [\Move.isStillSideways, \Move.isStillUpAndDown] {
            var still = placement
            if keep == \Move.isStillSideways {
                (still.scaleX, still.offsetX) = (start.scaleX, start.offsetX)
            } else {
                (still.scaleY, still.offsetY) = (start.scaleY, start.offsetY)
            }
            let without = last.agreement(last.answer(answer, at: still), moved: Move())
            if without >= agreement - 0.002 {
                placement = still
                agreement = without
            }
        }
        return Registration(placement: placement, isTrusted: true, agreement: agreement)
    }

    /// The grids from coarse to fine: long edges of about 96, 192, 384 … up to the measuring grid.
    private static func sizes(width: Int, height: Int) -> [(width: Int, height: Int)] {
        let long = Double(max(width, height))
        var sizes: [(Int, Int)] = [(width, height)]
        var edge = long / 2
        while edge >= 80 {
            sizes.append((max(8, Int((Double(width) * edge / long).rounded())), max(8, Int((Double(height) * edge / long).rounded()))))
            edge /= 2
        }
        if sizes.count == 1 { sizes.append((width, height)) }
        return sizes.reversed()
    }

    private static func nearest(to placement: Placement, of list: [Placement]) -> Placement {
        list.min { distance(placement, $0, width: 1000, height: 1000) < distance(placement, $1, width: 1000, height: 1000) }!
    }

    /// The largest move of a corner between two placements, as a share of the picture.
    private static func distance(_ a: Placement, _ b: Placement, width: Int, height: Int) -> Double {
        func along(_ scaleA: Double, _ offsetA: Double, _ scaleB: Double, _ offsetB: Double, _ length: Double) -> Double {
            max(abs(offsetA - offsetB), abs((scaleA - scaleB) * length + offsetA - offsetB)) / (scaleB * length)
        }
        return max(
            along(a.scaleX, a.offsetX, b.scaleX, b.offsetX, Double(width)),
            along(a.scaleY, a.offsetY, b.scaleY, b.offsetY, Double(height)))
    }
}

/// A small move on one grid: the photo's pixel x shows the answer's x + `growX` × c + `x`, with c from −1 at the left
/// edge to 1 at the right edge. Both are in pixels of the grid.
private struct Move {
    var growX = 0.0
    var x = 0.0
    var growY = 0.0
    var y = 0.0

    var isStillSideways: Bool { growX == 0 && x == 0 }
    var isStillUpAndDown: Bool { growY == 0 && y == 0 }
}

/// The photo on one grid, ready to be compared.
private struct Level {
    let width: Int
    let height: Int
    /// The photo grid's pixels for each pixel of this grid.
    let stepX: Double
    let stepY: Double
    let photo: Plane
    let weight: Plane
    /// The size of the neighbourhood that each value is compared with.
    let reach: Double

    init(photo: Plane, weight: Plane, size: (width: Int, height: Int)) {
        width = size.width
        height = size.height
        stepX = Double(photo.width) / Double(width)
        stepY = Double(photo.height) / Double(height)
        reach = max(width, height) < 200 ? 3 : 5
        self.photo = Self.evened(photo.scaled(width: width, height: height), reach: reach)
        self.weight = weight.scaled(width: width, height: height).clipped(0...1)
    }

    /// Each value against the average and the contrast of its neighbourhood.
    static func evened(_ plane: Plane, reach: Double) -> Plane {
        let average = plane.blurred(reach)
        let detail = plane - average
        // Contrast below about 3 of 255 is noise and stays small.
        return detail / (detail.squared.blurred(reach) + 9).squareRoot
    }

    /// The answer on this grid. Outside of the answer the weight is 0.
    func answer(_ answer: Raster, at placement: Placement) -> (picture: Plane, weight: Plane) {
        let grid = placement.onGrid(x: stepX, y: stepY)
        let picture = answer.placed(grid, columns: 0..<width, rows: 0..<height)
        let luma = Plane.luma((0..<3).map(picture.plane))
        let covered = grid.covered(answerWidth: answer.width, answerHeight: answer.height)
        return (Self.evened(luma, reach: reach), weight.kept(inside: covered.insetBy(dx: 1, dy: 1)))
    }

    /// `placement` (on the photo's grid) after a move on this grid.
    func compose(_ placement: Placement, _ move: Move) -> Placement {
        // This grid's x becomes x + growX × (2 (x + 0.5) / width − 1) + move.x.
        func along(_ scale: Double, _ offset: Double, _ grow: Double, _ shift: Double, _ length: Int, _ step: Double) -> (Double, Double) {
            let factor = 1 + 2 * grow / Double(length)
            let start = (shift - grow) * step
            return (scale * factor, offset + scale * start)
        }
        let (scaleX, offsetX) = along(placement.scaleX, placement.offsetX, move.growX, move.x, width, stepX)
        let (scaleY, offsetY) = along(placement.scaleY, placement.offsetY, move.growY, move.y, height, stepY)
        return Placement(scaleX: scaleX, offsetX: offsetX, scaleY: scaleY, offsetY: offsetY)
    }

    private func moved(_ plane: Plane, _ move: Move) -> Plane {
        func along(_ grow: Double, _ shift: Double, _ length: Int) -> (Double, Double) {
            // Pixel centres are whole numbers here.
            (1 + 2 * grow / Double(length), grow * (1 / Double(length) - 1) + shift)
        }
        let (scaleX, offsetX) = along(move.growX, move.x, width)
        let (scaleY, offsetY) = along(move.growY, move.y, height)
        return plane.sampled(scaleX: scaleX, offsetX: offsetX, scaleY: scaleY, offsetY: offsetY)
    }

    /// The weighted correlation of the photo with the moved answer.
    func agreement(_ there: (picture: Plane, weight: Plane), moved move: Move) -> Double {
        let other = move.isStillSideways && move.isStillUpAndDown ? there.picture : moved(there.picture, move)
        return Self.correlation(photo.values[...], other.values[...], there.weight.values[...])
    }

    private static func correlation(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>, _ weight: ArraySlice<Float>) -> Double {
        let wa = vDSP.multiply(a, weight), wb = vDSP.multiply(b, weight)
        let product = Double(vDSP.dot(wa, b)), powerA = Double(vDSP.dot(wa, a)), powerB = Double(vDSP.dot(wb, b))
        // A picture without texture agrees with nothing.
        let floor = 0.02 * Double(vDSP.sum(weight))
        guard powerA > floor, powerB > floor * 0.25 else { return 0 }
        return product / (powerA * powerB).squareRoot()
    }

    /// The best of many shifts and a few scales.
    func search(_ there: (picture: Plane, weight: Plane)) -> (move: Move, score: Double)? {
        let far = max(2, Int((Double(max(width, height)) * 0.05).rounded()))
        guard width > far * 4, height > far * 4 else { return (Move(), agreement(there, moved: Move())) }
        var best: (move: Move, score: Double)?
        // The middle of the photo, so that every shift stays inside.
        let columns = far..<(width - far), rows = far..<(height - far)
        func cut(_ plane: Plane, _ dx: Int, _ dy: Int) -> [Float] {
            var part: [Float] = []
            part.reserveCapacity(columns.count * rows.count)
            for y in rows {
                let start = (y + dy) * width + columns.lowerBound + dx
                part.append(contentsOf: plane.values[start..<(start + columns.count)])
            }
            return part
        }
        let here = cut(photo, 0, 0), weights = cut(there.weight, 0, 0)
        for scale in [0.0, -0.03, 0.03, -0.06, 0.06] {
            var move = Move()
            move.growX = scale * Double(width) / 2
            move.growY = scale * Double(height) / 2
            let picture = scale == 0 ? there.picture : moved(there.picture, move)
            for dy in -far...far {
                for dx in -far...far {
                    var score = Self.correlation(here[...], cut(picture, dx, dy)[...], weights[...])
                    // Between equals (a fence, an empty sky) the smallest move wins.
                    score -= 0.02 * (Double(abs(dx) + abs(dy)) / Double(far) + abs(scale) / 0.06)
                    if score > best?.score ?? -1 {
                        best = (Move(growX: move.growX, x: Double(dx), growY: move.growY, y: Double(dy)), score)
                    }
                }
            }
        }
        return best
    }

    /// Least squares for shift and scale from a start that is about right.
    func refine(_ there: (picture: Plane, weight: Plane)) -> Move {
        var move = Move()
        // −1 at the first edge, 1 at the last one.
        let columns = (0..<width).map { 2 * (Float($0) + 0.5) / Float(width) - 1 }
        var across = Plane(width: width, height: height), down = across
        for y in 0..<height {
            let row = (y * width)..<((y + 1) * width)
            across.values.replaceSubrange(row, with: columns)
            down.values.replaceSubrange(row, with: repeatElement(2 * (Float(y) + 0.5) / Float(height) - 1, count: width))
        }
        for _ in 0..<8 {
            let picture = moved(there.picture, move)
            let miss = photo - picture
            // What fits badly was changed by the model and counts little.
            let trust = (miss.squared + 1).squared
            let weight = there.weight / trust
            let both = (picture + photo) * 0.5
            let slopeX = both.slope(sideways: true), slopeY = both.slope(sideways: false)
            let effects = [slopeX * across, slopeX, slopeY * down, slopeY]
            let weighted = effects.map { $0 * weight }
            var matrix = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
            var right = [Double](repeating: 0, count: 4)
            for i in 0..<4 {
                right[i] = Double(vDSP.dot(weighted[i].values, miss.values))
                for j in i..<4 {
                    matrix[i][j] = Double(vDSP.dot(weighted[i].values, effects[j].values))
                    matrix[j][i] = matrix[i][j]
                }
            }
            // Keeps a direction without texture where it is.
            let ridge = 0.001 * max(matrix[1][1], matrix[3][3]) + 1e-6
            for i in 0..<4 { matrix[i][i] += ridge }
            guard let step = solve(matrix, right) else { break }
            let limit = 2.0
            func held(_ value: Double) -> Double { min(max(value, -limit), limit) }
            move.growX += held(step[0])
            move.x += held(step[1])
            move.growY += held(step[2])
            move.y += held(step[3])
            if step.allSatisfy({ abs($0) < 0.005 }) { break }
        }
        return move
    }
}

extension Plane {
    /// The values inside `rect` (from the edge of the first pixel); 0 outside.
    func kept(inside rect: CGRect) -> Plane {
        guard rect.minX > 0 || rect.minY > 0 || rect.maxX < Double(width) || rect.maxY < Double(height) else { return self }
        var result = self
        let left = min(max(0, Int(rect.minX.rounded(.up))), width), right = min(max(left, Int(rect.maxX.rounded(.down))), width)
        for y in 0..<height {
            let row = y * width
            if Double(y) < rect.minY || Double(y + 1) > rect.maxY {
                for x in 0..<width { result.values[row + x] = 0 }
            } else {
                for x in 0..<left { result.values[row + x] = 0 }
                for x in right..<width { result.values[row + x] = 0 }
            }
        }
        return result
    }

    /// Half the difference of the two neighbours; 0 at the edges.
    func slope(sideways: Bool) -> Plane {
        var result = Plane(width: width, height: height)
        let step = sideways ? 1 : width
        let count = width * height - 2 * step
        guard count > 0 else { return result }
        values.withUnsafeBufferPointer { from in
            result.values.withUnsafeMutableBufferPointer { to in
                var half: Float = 0.5
                vDSP_vsbsm(from.baseAddress! + 2 * step, 1, from.baseAddress!, 1, &half, to.baseAddress! + step, 1, vDSP_Length(count))
                if sideways {
                    for y in 0..<height {
                        to[y * width] = 0
                        to[y * width + width - 1] = 0
                    }
                }
            }
        }
        return result
    }
}

/// Solves a small system of equations; nil when it has no clear answer.
func solve(_ matrix: [[Double]], _ right: [Double]) -> [Double]? {
    var a = matrix, b = right
    let count = b.count
    for column in 0..<count {
        guard let pivot = (column..<count).max(by: { abs(a[$0][column]) < abs(a[$1][column]) }), abs(a[pivot][column]) > 1e-12
        else { return nil }
        a.swapAt(column, pivot)
        b.swapAt(column, pivot)
        for row in (column + 1)..<count {
            let factor = a[row][column] / a[column][column]
            guard factor != 0 else { continue }
            for k in column..<count { a[row][k] -= factor * a[column][k] }
            b[row] -= factor * b[column]
        }
    }
    for row in stride(from: count - 1, through: 0, by: -1) {
        for k in (row + 1)..<count { b[row] -= a[row][k] * b[k] }
        b[row] /= a[row][row]
    }
    return b
}
