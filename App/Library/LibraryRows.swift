import CoreGraphics
import Foundation

/// The rows of the library grid: justified rows (`JustifiedRows`), and blocks of two rows in which a favourite is as high
/// as both. Pure layout math.
///
/// The photos keep their order. The upper row of a block goes on where the row before it stopped, and a favourite in it
/// reaches down to the end of the block. The next photos fill the lower row, from the left to the right:
///
///     1 2 ♥ 4 5        ♥ 2 3        1 2 ♥
///     6 7 ♥ 8 9        ♥ 4 5        3 4 ♥
///
/// The photos before, between and after the favourites are stacks: two rows of one width, each at the height that fills it.
/// So a block has no gaps and is as wide as the page. The search looks for the block whose rows are closest to the target
/// height. Without a good one (a narrow window, a panorama, the end of the photos) the favourite stays in a plain row.
///
/// One pass from the first photo to the last, and a block looks only at the photos of a few rows: photos that are added at
/// the end change nothing above them, and the time does not grow with the number of rows.
struct LibraryRows: Equatable, Sendable {
    /// A plain row or a block. Its photos follow each other in the order of the grid.
    struct Row: Equatable, Sendable {
        var items: Range<Int>
        var minY: Double
        var maxY: Double
        /// The favourites that are as high as the row's two lines; empty for a plain row.
        var tall: [Int] = []
        /// False only at the end, when the photos do not fill the width.
        var isFull = true
    }

    private(set) var rows: [Row] = []
    /// One frame per photo, from the top left corner of the grid, on whole points.
    private(set) var frames: [CGRect] = []
    /// The height of all rows and the gaps between them.
    var height: Double { rows.last?.maxY ?? 0 }

    /// How much a line of a block may differ from the target height.
    static let limits = 0.66...1.5
    /// The largest part of the width that one favourite may take.
    static let widestTall = 0.68

    /// - Parameters:
    ///   - aspects: width / height of each photo. Values that are not positive count as 1.
    ///   - favourites: the indexes of the photos that want to be two rows high, sorted.
    init(aspects: [Double], favourites: [Int] = [], width: Double, targetHeight: Double, gap: Double) {
        let width = max(width, 1), target = max(targetHeight, 1)
        frames.reserveCapacity(aspects.count)
        let search = BlockSearch(
            aspects: aspects, isFavourite: Set(favourites), width: width, target: target, gap: gap)
        var y = 0.0, start = 0, next = 0
        while start < aspects.count {
            let row = JustifiedRows.next(from: start, aspects: aspects, width: width, target: target, gap: gap)
            while next < favourites.count, favourites[next] < start { next += 1 }
            if next < favourites.count, favourites[next] < row.end, let found = search.best(from: start, before: row.end) {
                if let lead = found.lead {
                    y = add(start..<lead.end, height: lead.height, isFull: true, y: y, aspects, width, gap)
                }
                y = add(found.block, y: y, aspects, width, gap)
                start = found.block.items.upperBound
            } else {
                y = add(start..<row.end, height: row.height, isFull: row.isFull, y: y, aspects, width, gap)
                start = row.end
            }
        }
    }

    private mutating func add(
        _ items: Range<Int>, height: Double, isFull: Bool, y: Double, _ aspects: [Double], _ width: Double, _ gap: Double
    ) -> Double {
        let top = y.rounded(), bottom = (y + height).rounded()
        for edge in JustifiedRows.edges(items, aspects: aspects, height: height, from: 0, to: isFull ? width : nil, gap: gap) {
            frames.append(CGRect(x: edge.lowerBound, y: top, width: edge.upperBound - edge.lowerBound, height: bottom - top))
        }
        rows.append(Row(items: items, minY: top, maxY: bottom, isFull: isFull))
        return y + height + gap
    }

    private mutating func add(_ block: Block, y: Double, _ aspects: [Double], _ width: Double, _ gap: Double) -> Double {
        let top = y.rounded(), bottom = (y + block.height).rounded()
        let first = frames.count - block.items.lowerBound
        frames.append(contentsOf: repeatElement(.zero, count: block.items.count))
        func place(_ items: Range<Int>, _ height: Double, from left: Double, to right: Double, minY: Double, maxY: Double) {
            let edges = JustifiedRows.edges(items, aspects: aspects, height: height, from: left, to: right, gap: gap)
            for (item, edge) in zip(items, edges) {
                frames[first + item] = CGRect(
                    x: edge.lowerBound, y: minY, width: edge.upperBound - edge.lowerBound, height: maxY - minY)
            }
        }
        var x = 0.0
        for (index, part) in block.parts.enumerated() {
            let isLast = index == block.parts.count - 1
            let left = x.rounded(), right = isLast && block.isFull ? width : (x + part.width).rounded()
            switch part.kind {
            case .tall(let item):
                frames[first + item] = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            case .stack(let upper, let lower, let height):
                let middle = (y + height).rounded()
                place(upper, height, from: left, to: right, minY: top, maxY: middle)
                place(lower, block.height - height - gap, from: left, to: right, minY: middle + gap, maxY: bottom)
            }
            x += part.width + gap
        }
        rows.append(Row(items: block.items, minY: top, maxY: bottom, tall: block.tall, isFull: block.isFull))
        return y + block.height + gap
    }
}

/// Two rows with one or more favourites that are as high as both.
struct Block: Equatable, Sendable {
    struct Part: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case tall(Int)
            /// Two rows of one width; `height` is the one of the upper row.
            case stack(upper: Range<Int>, lower: Range<Int>, height: Double)
        }

        var kind: Kind
        var width: Double
    }

    var items: Range<Int>
    var parts: [Part]
    var height: Double
    var isFull: Bool
    /// How far the block is from two rows of the target height; 0 is best.
    var cost: Double

    var tall: [Int] {
        parts.compactMap { part in if case .tall(let item) = part.kind { item } else { nil } }
    }
}

/// Looks for the best block that begins with a photo.
private struct BlockSearch {
    let aspects: [Double]
    let isFavourite: Set<Int>
    let width: Double
    let target: Double
    let gap: Double

    /// The cost of a favourite that is in the block but not tall: rows at the limits are better.
    private static let smallFavourite = 0.25
    /// The cost of photos at both sides of a favourite: beside the edge of the page it is easier to read.
    private static let split = 0.04
    /// More favourites than this in one block are all tall or the block is not used.
    private static let mostChoices = 3
    /// The first stacks of a block try up to three counts for the lower row. More of them (a wide window with small photos
    /// and many favourites) take the closest count: each free one makes the search three times longer.
    private static let mostFreeStacks = 3

    /// The height of a block of two rows of the target height.
    private var fullHeight: Double { 2 * target + gap }

    private func aspect(_ item: Int) -> Double { JustifiedRows.aspect(aspects[item]) }

    /// A favourite that is too wide for two rows (a panorama, a narrow window) is a photo like the others.
    private func canBeTall(_ item: Int) -> Bool {
        isFavourite.contains(item)
            && aspect(item) * (2 * target * LibraryRows.limits.lowerBound + gap) <= width * LibraryRows.widestTall
    }

    private func cost(_ height: Double) -> Double {
        let ratio = log(height / target)
        return ratio * ratio
    }

    /// The best block from `start`, or a plain row up to a favourite and the best block from there.
    /// `end` is where the plain row from `start` ends.
    func best(from start: Int, before end: Int) -> (lead: (end: Int, height: Double)?, block: Block)? {
        guard let favourite = (start..<end).first(where: canBeTall) else { return nil }
        var best: (lead: (end: Int, height: Double)?, block: Block)?
        var bestCost = Double.infinity
        if let block = block(from: start, favourite: favourite) {
            best = (nil, block)
            bestCost = block.cost
        }
        if favourite > start {
            let sum = (start..<favourite).reduce(0) { $0 + aspect($1) }
            let height = (width - gap * Double(favourite - start - 1)) / sum
            if LibraryRows.limits.contains(height / target), let block = block(from: favourite, favourite: favourite) {
                // The mean of the three rows.
                let mean = (cost(height) + 2 * block.cost) / 3
                if mean < bestCost { best = ((favourite, height), block) }
            }
        }
        return best
    }

    /// The best block whose upper row goes from `start` to a photo after `favourite` (its first favourite) or to itself.
    private func block(from start: Int, favourite: Int) -> Block? {
        var best: Block?
        var tallest: [Int] = []
        // The width of the upper row with lines of the target height: a favourite takes the height of two.
        var upperWidth = -gap
        var end = start
        while end < aspects.count {
            if canBeTall(end) {
                tallest.append(end)
                upperWidth += aspect(end) * fullHeight + gap
            } else {
                upperWidth += aspect(end) * target + gap
            }
            end += 1
            if upperWidth > width * 1.6, best != nil || end > favourite + 1 { break }
            guard end > favourite else { continue }
            for tall in choices(tallest) {
                fill(start..<end, tall: tall) { block in
                    if block.cost < best?.cost ?? .infinity { best = block }
                }
            }
        }
        return best
    }

    /// Which of these favourites are tall: all, or all without some of them.
    private func choices(_ favourites: [Int]) -> [[Int]] {
        guard favourites.count > 1, favourites.count <= Self.mostChoices else { return favourites.isEmpty ? [] : [favourites] }
        return (1..<(1 << favourites.count)).reversed().map { mask in
            favourites.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)
        }
    }

    /// Two rows of one width: `width = slope * height + shift`, for the height of both and the gap.
    private struct Stack {
        var upper: Range<Int>
        var lower: Range<Int>
        var upperSum: Double
        var lowerSum: Double
        var slope: Double
        var shift: Double

        init(upper: Range<Int>, lower: Range<Int>, upperSum: Double, lowerSum: Double, gap: Double) {
            (self.upper, self.lower, self.upperSum, self.lowerSum) = (upper, lower, upperSum, lowerSum)
            slope = 1 / (1 / upperSum + 1 / lowerSum)
            shift = slope * gap * (Double(upper.count - 1) / upperSum + Double(lower.count - 1) / lowerSum - 1)
        }
    }

    /// Every good way to put the next photos below the stacks of an upper row.
    private func fill(_ upper: Range<Int>, tall: [Int], found: (Block) -> Void) {
        var runs: [Range<Int>] = []
        var from = upper.lowerBound
        for item in tall + [upper.upperBound] {
            if from < item { runs.append(from..<item) }
            from = item + 1
        }
        // Favourites alone fill the row together, not one of them.
        guard !runs.isEmpty || tall.count > 1 else { return }

        func next(_ index: Int, _ item: Int, _ stacks: [Stack]) {
            guard index < runs.count else {
                if let block = solve(upper, tall: tall, stacks: stacks, end: item) { found(block) }
                return
            }
            let run = runs[index]
            let upperSum = run.reduce(0) { $0 + aspect($1) }
            let wanted = upperSum * target + gap * Double(run.count - 1)
            // The lower row is about as wide as the upper one: the last count under it, and the first two over it.
            var lowerSum = 0.0, end = item, over = 0
            var closest: (end: Int, sum: Double, distance: Double)?
            func use(_ end: Int, _ sum: Double) {
                next(index + 1, end, stacks + [
                    Stack(upper: run, lower: item..<end, upperSum: upperSum, lowerSum: sum, gap: gap),
                ])
            }
            while end < aspects.count, over < 2 {
                lowerSum += aspect(end)
                end += 1
                let isOver = lowerSum * target + gap * Double(end - item - 1) >= wanted
                let nextIsOver = end < aspects.count
                    && (lowerSum + aspect(end)) * target + gap * Double(end - item) >= wanted
                if isOver { over += 1 }
                guard isOver || nextIsOver || end == aspects.count else { continue }
                if index < Self.mostFreeStacks {
                    use(end, lowerSum)
                } else {
                    let distance = abs(lowerSum * target + gap * Double(end - item - 1) - wanted)
                    if distance < closest?.distance ?? .infinity { closest = (end, lowerSum, distance) }
                }
            }
            if let closest { use(closest.end, closest.sum) }
        }
        next(0, upper.upperBound, [])
    }

    /// The height at which the parts fill the width, when every line is inside the limits.
    private func solve(_ upper: Range<Int>, tall: [Int], stacks: [Stack], end: Int) -> Block? {
        let gaps = gap * Double(tall.count + stacks.count - 1)
        let slope = tall.reduce(0) { $0 + aspect($1) } + stacks.reduce(0) { $0 + $1.slope }
        let shift = stacks.reduce(0) { $0 + $1.shift }
        var height = (width - gaps - shift) / slope
        // The last photos keep the target height when they do not fill the width.
        let isFull = end < aspects.count || height <= fullHeight
        if !isFull { height = fullHeight }

        let half = (height - gap) / 2
        guard LibraryRows.limits.contains(half / target) else { return nil }
        var total = cost(half) * Double(tall.count), lines = tall.count
        var parts: [Block.Part] = []
        parts.reserveCapacity(tall.count + stacks.count)
        for item in tall {
            guard aspect(item) * height <= width * LibraryRows.widestTall else { return nil }
            parts.append(Block.Part(kind: .tall(item), width: aspect(item) * height))
        }
        var middles: (low: Double, high: Double)?
        for stack in stacks {
            let width = stack.slope * height + stack.shift
            let high = (width - gap * Double(stack.upper.count - 1)) / stack.upperSum
            let low = (width - gap * Double(stack.lower.count - 1)) / stack.lowerSum
            guard LibraryRows.limits.contains(high / target), LibraryRows.limits.contains(low / target) else { return nil }
            total += cost(high) + cost(low)
            lines += 2
            middles = (min(middles?.low ?? high, high), max(middles?.high ?? high, high))
            parts.append(Block.Part(kind: .stack(upper: stack.upper, lower: stack.lower, height: high), width: width))
        }
        parts.sort { Self.first($0) < Self.first($1) }
        total /= Double(lines)
        // Lines that go on at the other side of a favourite are harder to follow, more so at another height.
        if stacks.count > 1, let middles { total += Self.split + cost(target + (middles.high - middles.low)) / 2 }
        let small = (upper.lowerBound..<end).count { canBeTall($0) } - tall.count
        total += Double(small) * Self.smallFavourite
        return Block(items: upper.lowerBound..<end, parts: parts, height: height, isFull: isFull, cost: total)
    }

    private static func first(_ part: Block.Part) -> Int {
        switch part.kind {
        case .tall(let item): item
        case .stack(let upper, _, _): upper.lowerBound
        }
    }
}
