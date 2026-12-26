import CoreGraphics
import Foundation

/// Justified rows: items keep their aspect ratio, every row but the last fills the width
/// exactly, and the last row keeps the target height. Pure layout math, used by the library
/// grid (`LibraryLayout`) and the import grid.
struct JustifiedRows: Equatable, Sendable {
    struct Row: Equatable, Sendable {
        /// The item indexes of the row.
        var range: Range<Int>
        /// The top of the row, from the top of the layout.
        var y: Double
        var height: Double
        /// One frame per item, relative to the layout (x from the left edge, y = `y`).
        /// Edges are rounded to whole points, so items never blur on the pixel grid.
        var frames: [CGRect]
    }

    let rows: [Row]
    /// The height of all rows and the gaps between them.
    let height: Double

    /// - Parameters:
    ///   - aspects: width / height of each item. Values that are not positive count as 1.
    ///   - width: the width that full rows fill.
    ///   - targetHeight: the height that rows try to have. A full row is as close to it as
    ///     the items allow; the last row has exactly this height.
    ///   - gap: the space between items and between rows.
    init(aspects: [Double], width: Double, targetHeight: Double, gap: Double) {
        let width = max(width, 1)
        let target = max(targetHeight, 1)
        var rows: [Row] = []
        var y = 0.0
        var start = 0
        while start < aspects.count {
            let next = Self.next(from: start, aspects: aspects, width: width, target: target, gap: gap)
            let frames = Self.edges(
                start..<next.end, aspects: aspects, height: next.height, from: 0, to: next.isFull ? width : nil, gap: gap
            ).map { CGRect(x: $0.lowerBound, y: y, width: $0.upperBound - $0.lowerBound, height: next.height) }
            rows.append(Row(range: start..<next.end, y: y, height: next.height, frames: frames))
            y += next.height + gap
            start = next.end
        }
        self.rows = rows
        height = rows.last.map { $0.y + $0.height } ?? 0
    }

    /// Width / height of an item. Values that are not positive count as 1.
    static func aspect(_ value: Double) -> Double {
        value.isFinite && value > 0 ? value : 1
    }

    /// The row that begins with the item `start`: where it ends and how high it is. It is not full when the items run out.
    static func next(
        from start: Int, aspects: [Double], width: Double, target: Double, gap: Double
    ) -> (end: Int, height: Double, isFull: Bool) {
        /// The height at which `start..<end` fills the width exactly.
        func fillHeight(_ end: Int, _ aspectSum: Double) -> Double {
            (width - gap * Double(end - start - 1)) / aspectSum
        }
        var end = start
        var sum = 0.0
        while end < aspects.count {
            sum += aspect(aspects[end])
            end += 1
            let height = fillHeight(end, sum)
            guard height <= target else { continue }
            // The row is full. Keep the last item only if that puts the row height
            // closer to the target (ratios, so short and tall rows weigh the same).
            if end - start > 1 {
                let without = fillHeight(end - 1, sum - aspect(aspects[end - 1]))
                if without / target < target / height { return (end - 1, without, true) }
            }
            return (end, height, true)
        }
        return (end, target, false)
    }

    /// The left and right edge of each item of a row, on whole points with exactly `gap` between them. With `right` the last
    /// item ends there.
    static func edges(
        _ items: Range<Int>, aspects: [Double], height: Double, from left: Double, to right: Double?, gap: Double
    ) -> [Range<Double>] {
        var x = left, start = left.rounded()
        return items.map { index in
            x += aspect(aspects[index]) * height
            let end = max(right.flatMap { index == items.upperBound - 1 ? $0 : nil } ?? x.rounded(), start + 1)
            defer {
                x += gap
                start = end + gap
            }
            return start..<end
        }
    }
}

/// A calendar day (`day` set) or month (`day` nil).
struct SectionKey: Hashable, Sendable {
    var year: Int
    var month: Int
    var day: Int?
}
