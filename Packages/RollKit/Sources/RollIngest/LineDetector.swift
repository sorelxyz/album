import CoreGraphics
import Foundation
import RollCore

/// "Auto" of the Crop part: finds the straight edges in a photo and the sliders that make them upright and level.
///
/// 1. Edge pixels that lie next to each other and point the same way grow into segments (as the LSD detector does).
/// 2. The segments near an axis vote: the straighten angle with the most length on both axes wins, with "Up and down" for
///    the upright lines and "Left and right" for the level ones. Lines that go elsewhere do not count.
/// 3. The solver of the drawn lines makes it exact.
///
/// It would rather find nothing than turn a photo of a forest: too few lines, or too few that agree, give nil.
public enum LineDetector {
    /// The long edge the detector works on; a larger picture is made smaller first.
    public static let workingEdge = 960

    /// The sliders for `image`: the photo after its mirror and quarter turns, without crop and tilt.
    public static func tilt(in image: CGImage) -> CropTilt? {
        guard let grey = GreyPicture(image, longEdge: workingEdge) else { return nil }
        let frame = CGSize(width: grey.width, height: grey.height)
        return Vote(segments: EdgeSegments.find(in: grey), frame: frame).tilt()
    }
}

/// Brightness, 0…255, rows from the top.
private struct GreyPicture {
    let width: Int
    let height: Int
    let values: [Float]

    init?(_ image: CGImage, longEdge: Int) {
        let scale = min(1, Double(longEdge) / Double(max(image.width, image.height, 1)))
        let width = Int((Double(image.width) * scale).rounded()), height = Int((Double(image.height) * scale).rounded())
        guard width >= 32, height >= 32 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.width = width
        self.height = height
        values = Self.softened(bytes, width: width, height: height)
    }

    /// 1-2-1 in both directions: less grain, and an edge that is a few pixels wide.
    private static func softened(_ bytes: [UInt8], width: Int, height: Int) -> [Float] {
        var rows = [Float](repeating: 0, count: bytes.count), result = rows
        bytes.withUnsafeBufferPointer { source in
            rows.withUnsafeMutableBufferPointer { rows in
                for y in 0..<height {
                    let line = y * width
                    for x in 0..<width {
                        let left = Float(source[line + max(0, x - 1)]), right = Float(source[line + min(width - 1, x + 1)])
                        rows[line + x] = (left + 2 * Float(source[line + x]) + right) / 4
                    }
                }
            }
        }
        rows.withUnsafeBufferPointer { rows in
            result.withUnsafeMutableBufferPointer { result in
                for y in 0..<height {
                    let above = max(0, y - 1) * width, line = y * width, below = min(height - 1, y + 1) * width
                    for x in 0..<width { result[line + x] = (rows[above + x] + 2 * rows[line + x] + rows[below + x]) / 4 }
                }
            }
        }
        return result
    }
}

/// A straight edge, in pixels of the picture.
private struct EdgeSegment {
    var start: CGPoint
    var end: CGPoint
    var length: Double

    /// How far it is from upright and from level, in degrees (0…90).
    var fromUpright: Double { atan2(abs(end.x - start.x), abs(end.y - start.y)) * 180 / .pi }
}

private enum EdgeSegments {
    /// Weaker edges than this are grain (brightness steps of the Sobel sum, which is 8 times the slope).
    static let weakest: Float = 28
    /// Pixels of one segment point the same way within this angle.
    static let tolerance = 22.5 * Double.pi / 180
    /// The shortest segment, in long edges of the picture.
    static let shortest = 0.04

    static func find(in picture: GreyPicture) -> [EdgeSegment] {
        let width = picture.width, height = picture.height, count = width * height
        var strength = [Float](repeating: 0, count: count), way = strength
        var strongest: Float = 0
        picture.values.withUnsafeBufferPointer { v in
            strength.withUnsafeMutableBufferPointer { strength in
                way.withUnsafeMutableBufferPointer { way in
                    for y in 1..<height - 1 {
                        for x in 1..<width - 1 {
                            let i = y * width + x, a = i - width, b = i + width
                            let gx = v[a + 1] + 2 * v[i + 1] + v[b + 1] - v[a - 1] - 2 * v[i - 1] - v[b - 1]
                            let gy = v[b - 1] + 2 * v[b] + v[b + 1] - v[a - 1] - 2 * v[a] - v[a + 1]
                            let size = (gx * gx + gy * gy).squareRoot()
                            guard size >= weakest else { continue }
                            strength[i] = size
                            way[i] = atan2(gy, gx)
                            strongest = max(strongest, size)
                        }
                    }
                }
            }
        }
        guard strongest > 0 else { return [] }

        // The strongest pixels start: they are in the middle of an edge.
        let steps = 256
        var buckets = [[Int32]](repeating: [], count: steps)
        for index in 0..<count where strength[index] > 0 {
            buckets[min(steps - 1, Int(strength[index] / strongest * Float(steps - 1)))].append(Int32(index))
        }

        var used = [Bool](repeating: false, count: count)
        var region: [Int32] = []
        var segments: [EdgeSegment] = []
        let shortest = Self.shortest * Double(max(width, height))
        for bucket in buckets.reversed() {
            for seed in bucket where !used[Int(seed)] {
                grow(from: seed, width: width, strength: strength, way: way, used: &used, region: &region)
                guard Double(region.count) >= shortest else { continue }
                if let segment = fit(region, width: width, strength: strength, shortest: shortest) { segments.append(segment) }
            }
        }
        return segments
    }

    private static func grow(
        from seed: Int32, width: Int, strength: [Float], way: [Float], used: inout [Bool], region: inout [Int32]
    ) {
        region.removeAll(keepingCapacity: true)
        region.append(seed)
        used[Int(seed)] = true
        var x = Double(cos(way[Int(seed)])), y = Double(sin(way[Int(seed)]))
        let limit = cos(tolerance)
        var next = 0
        while next < region.count {
            let index = Int(region[next])
            next += 1
            for step in [-width - 1, -width, -width + 1, -1, 1, width - 1, width, width + 1] {
                // The border pixels have no strength, so a neighbour is always in the picture.
                let other = index + step
                guard strength[other] > 0, !used[other] else { continue }
                let ox = Double(cos(way[other])), oy = Double(sin(way[other]))
                guard ox * x + oy * y >= limit * (x * x + y * y).squareRoot() else { continue }
                used[other] = true
                region.append(Int32(other))
                x += ox
                y += oy
            }
        }
    }

    /// The line through the region, weighted by strength; nil when it is short, thick for its length, or bent.
    private static func fit(_ region: [Int32], width: Int, strength: [Float], shortest: Double) -> EdgeSegment? {
        var sum = 0.0, mx = 0.0, my = 0.0
        for index in region {
            let w = Double(strength[Int(index)])
            sum += w
            mx += w * Double(Int(index) % width)
            my += w * Double(Int(index) / width)
        }
        mx /= sum
        my /= sum
        var xx = 0.0, yy = 0.0, xy = 0.0
        for index in region {
            let w = Double(strength[Int(index)]), dx = Double(Int(index) % width) - mx, dy = Double(Int(index) / width) - my
            xx += w * dx * dx
            yy += w * dy * dy
            xy += w * dx * dy
        }
        let angle = 0.5 * atan2(2 * xy, xx - yy)
        let ux = cos(angle), uy = sin(angle)
        var low = Double.infinity, high = -Double.infinity
        for index in region {
            let along = (Double(Int(index) % width) - mx) * ux + (Double(Int(index) / width) - my) * uy
            low = min(low, along)
            high = max(high, along)
        }
        let length = high - low
        guard length >= shortest else { return nil }

        // Where the edge is across the line, in its first, middle and last third.
        var across = [0.0, 0.0, 0.0], weight = [0.0, 0.0, 0.0], spread = 0.0
        for index in region {
            let w = Double(strength[Int(index)]), dx = Double(Int(index) % width) - mx, dy = Double(Int(index) / width) - my
            let third = min(2, Int((dx * ux + dy * uy - low) / length * 3)), off = dy * ux - dx * uy
            across[third] += w * off
            weight[third] += w
            spread += w * off * off
        }
        guard weight.allSatisfy({ $0 > 0 }) else { return nil }
        let bow = across[1] / weight[1] - (across[0] / weight[0] + across[2] / weight[2]) / 2
        guard abs(bow) <= max(0.7, 0.008 * length), (spread / sum).squareRoot() <= max(2, 0.06 * length) else { return nil }
        // The middle of a pixel is half a pixel in.
        return EdgeSegment(
            start: CGPoint(x: mx + low * ux + 0.5, y: my + low * uy + 0.5),
            end: CGPoint(x: mx + high * ux + 0.5, y: my + high * uy + 0.5), length: length)
    }
}

/// The segments near an axis agree on a tilt, or not.
private struct Vote {
    /// Lines that are farther from an axis than this are not meant to be on it.
    static let window = 28.0
    static let mostAngle = 15.0
    /// "Left and right" stays small: the level lines of a street that runs away are no mistake of the camera.
    static let mostHorizontal = 40.0
    /// A line agrees when it is this close to its axis, in degrees.
    static let close = 1.2
    /// What must agree: length in long edges, and a share of all the lines near that axis.
    static let leastLength = 0.35
    static let leastShare = 0.34
    /// One line can level a photo (a horizon) when it is this long.
    static let horizon = 0.45
    /// Upright lines at one place say nothing about "Up and down": their spread, in long edges.
    static let leastSpread = 0.09

    private struct Line {
        var line: StraightLine
        var length: Double
    }

    private let upright: [Line]
    private let level: [Line]
    private let frame: CGSize
    private let edge: Double

    init(segments: [EdgeSegment], frame: CGSize) {
        self.frame = frame
        let edge = max(frame.width, frame.height)
        self.edge = edge
        func lines(_ axis: StraightLine.Axis) -> [Line] {
            segments.filter { (axis == .vertical ? $0.fromUpright : 90 - $0.fromUpright) <= Self.window }
                .sorted { $0.length > $1.length }.prefix(300)
                .map { Line(line: StraightLine(start: $0.start, end: $0.end, axis: axis), length: $0.length / edge) }
        }
        upright = lines(.vertical)
        level = lines(.horizontal)
    }

    func tilt() -> CropTilt? {
        guard !upright.isEmpty || !level.isEmpty else { return nil }
        var tilt = firstGuess()
        var uprightAgrees = agreeing(upright, tilt, within: 3), levelAgrees = agreeing(level, tilt, within: 3)
        for closeness in [2.5, 1.8, Self.close, Self.close] {
            // Too few lines on one axis say nothing: they do not pull at the other one.
            let useful = (isEnough(uprightAgrees, of: upright) ? uprightAgrees : [])
                + (isEnough(levelAgrees, of: level) ? levelAgrees : [])
            guard let next = solve(useful, from: tilt) else { return nil }
            tilt = next
            uprightAgrees = agreeing(upright, tilt, within: closeness)
            levelAgrees = agreeing(level, tilt, within: closeness)
        }
        let uprightCounts = isEnough(uprightAgrees, of: upright), levelCounts = isEnough(levelAgrees, of: level)
        guard uprightCounts || levelCounts else { return nil }
        guard let last = solve((uprightCounts ? uprightAgrees : []) + (levelCounts ? levelAgrees : []), from: tilt),
              abs(last.angle) <= Self.mostAngle
        else { return nil }
        return last.rounded
    }

    /// The best straighten angle on a grid, with the best perspective of each axis for it.
    private func firstGuess() -> CropTilt {
        var best = CropTilt.zero, bestScore = 0.0
        for angle in stride(from: -Self.mostAngle, through: Self.mostAngle, by: 1) {
            var tilt = CropTilt(angle: angle), total = 0.0
            var most = 0.0
            for vertical in stride(from: -100.0, through: 100, by: 10) {
                let score = score(upright, CropTilt(angle: angle, vertical: vertical)) * (1 - abs(vertical) / 1000)
                if score > most { (most, tilt.vertical) = (score, vertical) }
            }
            total += most
            most = 0
            for horizontal in stride(from: -Self.mostHorizontal, through: Self.mostHorizontal, by: 10) {
                let score = score(level, CropTilt(angle: angle, horizontal: horizontal)) * (1 - abs(horizontal) / 500)
                if score > most { (most, tilt.horizontal) = (score, horizontal) }
            }
            total = (total + most) * (1 - abs(angle) / 200)
            if total > bestScore { (bestScore, best) = (total, tilt) }
        }
        return best
    }

    /// The length of the lines near their axis with `tilt`; a line counts less the farther it is, and not at all from 3°.
    private func score(_ lines: [Line], _ tilt: CropTilt) -> Double {
        let geometry = CropGeometry(frame: frame, angle: tilt.angle, vertical: tilt.vertical, horizontal: tilt.horizontal)
        return lines.reduce(0) { sum, line in
            let error = error(line, geometry) / 3
            return error < 1 ? sum + line.length * (1 - error * error) : sum
        }
    }

    private func agreeing(_ lines: [Line], _ tilt: CropTilt, within degrees: Double) -> [Line] {
        let geometry = CropGeometry(frame: frame, angle: tilt.angle, vertical: tilt.vertical, horizontal: tilt.horizontal)
        return lines.filter { error($0, geometry) <= degrees }
    }

    /// The angle between the line and its axis in the tilted photo, in degrees.
    private func error(_ line: Line, _ geometry: CropGeometry) -> Double {
        let from = geometry.framePoint(ofPhoto: line.line.start), to = geometry.framePoint(ofPhoto: line.line.end)
        let x = abs(to.x - from.x), y = abs(to.y - from.y)
        return (line.line.axis == .vertical ? atan2(x, y) : atan2(y, x)) * 180 / .pi
    }

    private func isEnough(_ agreeing: [Line], of all: [Line]) -> Bool {
        let length = agreeing.reduce(0) { $0 + $1.length }
        guard length >= Self.leastLength, length >= Self.leastShare * all.reduce(0, { $0 + $1.length }) else { return false }
        return agreeing.count >= 3 || agreeing.contains { $0.length >= Self.horizon }
    }

    private func solve(_ lines: [Line], from start: CropTilt) -> CropTilt? {
        guard !lines.isEmpty else { return nil }
        let useful = lines.map { ($0.line, $0.length) }
        guard var tilt = PerspectiveSolver.tilt(weighted: useful, frame: frame, from: start) else { return nil }
        // Without lines at two places the perspective is a guess.
        let vertical = isSpread(lines, .vertical), horizontal = isSpread(lines, .horizontal)
        if !vertical || !horizontal || abs(tilt.horizontal) > Self.mostHorizontal {
            guard let limited = PerspectiveSolver.tilt(
                weighted: useful, frame: frame, from: start, changesVertical: vertical,
                changesHorizontal: horizontal && abs(tilt.horizontal) <= Self.mostHorizontal)
            else { return nil }
            tilt = limited
        }
        return tilt
    }

    /// True when the lines of an axis are at different places across it.
    private func isSpread(_ lines: [Line], _ axis: StraightLine.Axis) -> Bool {
        let places = lines.filter { $0.line.axis == axis }.map { line in
            let middle = axis == .vertical
                ? (line.line.start.x + line.line.end.x) / 2 : (line.line.start.y + line.line.end.y) / 2
            return (place: middle / edge, weight: line.length)
        }
        let sum = places.reduce(0) { $0 + $1.weight }
        guard places.count >= 2, sum > 0 else { return false }
        let mean = places.reduce(0) { $0 + $1.place * $1.weight } / sum
        return (places.reduce(0) { $0 + ($1.place - mean) * ($1.place - mean) * $1.weight } / sum).squareRoot() >= Self.leastSpread
    }
}
