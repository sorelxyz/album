import CoreGraphics
import Foundation

/// The wall of people: a squarified treemap where the area of a tile follows the number of photos. Pure, for tests.
///
/// Someone with few photos next to someone with thousands still gets a tile to look at: areas have a floor, and with
/// many people the wall grows taller than its usual shape.
struct FaceWall: Equatable {
    /// Width / height while the tiles are large enough.
    static let ratio: CGFloat = 1.92
    static let shortestSide: CGFloat = 72
    /// A tile is at most this many times longer than wide: a face needs some room.
    static let longestShape: CGFloat = 3.5

    var size: CGSize
    /// In the order of the counts.
    var tiles: [CGRect]

    /// - Parameter counts: the number of photos of each person, largest first.
    init(counts: [Int], width: CGFloat, gap: CGFloat = Theme.gap) {
        guard !counts.isEmpty, width > 0 else {
            size = .zero
            tiles = []
            return
        }
        let weights = counts.map { CGFloat(max(1, $0)) }
        var floor = Self.shortestSide * Self.shortestSide * 1.25
        var best: FaceWall?
        for _ in 0..<48 {
            let height = max(width / Self.ratio, CGFloat(counts.count) * floor / (0.75 * width)).rounded()
            let wall = FaceWall(weights: weights, floor: floor, size: CGSize(width: width, height: height), gap: gap)
            if wall.isRoomy(shape: Self.longestShape) {
                self = wall
                return
            }
            if best == nil, wall.isRoomy(shape: .infinity) { best = wall }
            floor *= 1.12
        }
        self = best ?? FaceWall(
            weights: weights, floor: floor, size: CGSize(width: width, height: (width / Self.ratio).rounded()), gap: gap)
    }

    private init(weights: [CGFloat], floor: CGFloat, size: CGSize, gap: CGFloat) {
        // Each tile gives half a gap on every side; the wall is one gap larger so that its edges are straight.
        let area = CGRect(x: -gap / 2, y: -gap / 2, width: size.width + gap, height: size.height + gap)
        let areas = Self.areas(weights, total: area.width * area.height, floor: floor)
        self.size = size
        tiles = Self.squarified(areas, in: area).map { rect in
            let left = rect.minX.rounded(), top = rect.minY.rounded()
            return CGRect(x: left, y: top, width: rect.maxX.rounded() - left, height: rect.maxY.rounded() - top)
                .insetBy(dx: gap / 2, dy: gap / 2)
        }
    }

    private func isRoomy(shape: CGFloat) -> Bool {
        tiles.allSatisfy { tile in
            let short = min(tile.width, tile.height), long = max(tile.width, tile.height)
            return short >= Self.shortestSide && long <= short * shape
        }
    }

    /// Shares `total` by weight. A share is never smaller than `floor` (or an equal share, when there is no room).
    static func areas(_ weights: [CGFloat], total: CGFloat, floor: CGFloat) -> [CGFloat] {
        let floor = min(floor, total / CGFloat(weights.count))
        var areas = weights
        var left = total, sum = weights.reduce(0, +)
        for index in weights.indices.sorted(by: { weights[$0] < weights[$1] }) {
            areas[index] = max(floor, weights[index] / sum * left)
            left -= areas[index]
            sum -= weights[index]
        }
        return areas
    }

    private static func squarified(_ areas: [CGFloat], in rect: CGRect) -> [CGRect] {
        var rest = rect
        var tiles: [CGRect] = []
        var start = 0
        while start < areas.count {
            let side = min(rest.width, rest.height)
            var end = start + 1
            var worst = worstShape(areas[start..<end], side: side)
            while end < areas.count {
                let next = worstShape(areas[start...end], side: side)
                guard next <= worst else { break }
                worst = next
                end += 1
            }
            let thickness = areas[start..<end].reduce(0, +) / side
            let column = rest.width >= rest.height
            var offset: CGFloat = 0
            for area in areas[start..<end] {
                let length = area / thickness
                tiles.append(column
                    ? CGRect(x: rest.minX, y: rest.minY + offset, width: thickness, height: length)
                    : CGRect(x: rest.minX + offset, y: rest.minY, width: length, height: thickness))
                offset += length
            }
            if column {
                rest.origin.x += thickness
                rest.size.width -= thickness
            } else {
                rest.origin.y += thickness
                rest.size.height -= thickness
            }
            start = end
        }
        return tiles
    }

    /// The largest long side / short side of tiles with these areas in one row along `side`.
    private static func worstShape(_ row: ArraySlice<CGFloat>, side: CGFloat) -> CGFloat {
        let sum = row.reduce(0, +)
        guard let largest = row.max(), let smallest = row.min(), sum > 0, smallest > 0 else { return .infinity }
        return max(side * side * largest / (sum * sum), sum * sum / (side * side * smallest))
    }
}

/// The name on a tile: larger for people with more photos, and never wider than the tile. A name of more words goes on two
/// lines when one line would be small. Pure, for tests.
struct WallLabel: Equatable {
    var text: String
    var fontSize: CGFloat
    var leading: CGFloat
    var bottom: CGFloat
    var showsCount: Bool

    /// - Parameters:
    ///   - share: the person's number of photos, as a part of the largest number on the wall.
    ///   - narrowest: a tile from this width on shows the number of photos.
    init(name: String, count: Int, share: Double, width: CGFloat, narrowest: CGFloat = 90) {
        let s = CGFloat(max(0, min(1, share)).squareRoot())
        let showsCount = width >= narrowest
        self.showsCount = showsCount
        leading = showsCount ? 10 + 12 * s : 9
        bottom = showsCount ? 8 + 8 * s : 8
        let largest = showsCount ? 11 + 33 * s : 20
        let beside: CGFloat = showsCount ? 42 + 8 * CGFloat(count.formatted().count - 1) : 18
        func size(_ letters: Int) -> CGFloat { min(largest, (width - beside) / (CGFloat(max(1, letters)) * 0.56)) }

        text = name
        fontSize = size(name.count)
        if fontSize < min(largest, 20), let lines = Self.halves(name) {
            text = "\(lines.0)\n\(lines.1)"
            fontSize = size(max(lines.0.count, lines.1.count))
        }
        // A long name in a small tile is cut, not tiny.
        fontSize = max(11, fontSize)
    }

    /// The name broken at the space that gives the shortest longer line.
    private static func halves(_ name: String) -> (String, String)? {
        let words = name.split(separator: " ")
        guard words.count > 1 else { return nil }
        return (1..<words.count)
            .map { (words[..<$0].joined(separator: " "), words[$0...].joined(separator: " ")) }
            .min { max($0.0.count, $0.1.count) < max($1.0.count, $1.1.count) }
    }
}
