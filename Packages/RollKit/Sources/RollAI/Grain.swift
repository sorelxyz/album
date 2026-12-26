import Accelerate
import CoreGraphics
import Foundation

/// The grain of the photo, for the places where the answer is used as it is. An answer has no grain, or another one, and
/// a smooth patch in a grainy photo looks like a patch.
///
/// The grain comes from the calmest place of the photo itself, cut into small pieces and mixed.
struct Grain: Sendable {
    /// The side of the pattern; it repeats without a border.
    static let side = 512
    /// Three channels, `side` × `side`, around 0.
    let pattern: [[Float]]

    private static let sample = 128
    private static let piece = 32

    /// The sizes of grain, in pixels of the photo: each is measured on its own, because an answer loses the finest first.
    private static let sizes = [1.0, 2.5, 6.0]

    /// Nil when there is no place that is calm in both pictures, or when the answer has as much grain as the photo.
    init?(photo: Raster, region: CGRect, answer: Raster, placement: Placement, here: [Plane], there: [Plane]) {
        let width = here[0].width, height = here[0].height
        guard Int(region.width) >= Self.sample * 2, Int(region.height) >= Self.sample * 2 else { return nil }
        let photoAverage = here.map { $0.blurred(DetailTransfer.reach) }, answerAverage = there.map { $0.blurred(DetailTransfer.reach) }
        let step = region.width / Double(width)
        let spread = Double(Self.sample) / 2 / step
        let power = Plane.maximum(
            DetailTransfer.power(here, average: photoAverage), DetailTransfer.power(there, average: answerAverage)).blurred(spread / 2)

        // Black and white have no grain, so they do not tell.
        let before = Plane.luma(photoAverage), after = Plane.luma(answerAverage)
        let border = Int(spread.rounded(.up)) + 1
        guard width > border * 2, height > border * 2 else { return nil }
        var calmest = (x: -1, y: -1, power: Float(40))
        for y in stride(from: border, to: height - border, by: 4) {
            for x in stride(from: border, to: width - border, by: 4) where (30...225).contains(before[x, y]) {
                if power[x, y] < calmest.power { calmest = (x, y, power[x, y]) }
            }
        }
        guard calmest.x >= 0 else { return nil }

        // That place at full size, in both pictures.
        let column = min(max(0, Int(Double(calmest.x) * step) - Self.sample / 2), Int(region.width) - Self.sample)
        let row = min(max(0, Int(Double(calmest.y) * step) - Self.sample / 2), Int(region.height) - Self.sample)
        let photoPlace = photo.scaled(
            CGRect(x: Int(region.minX) + column, y: Int(region.minY) + row, width: Self.sample, height: Self.sample),
            width: Self.sample, height: Self.sample)
        let answerPlace = answer.placed(placement, columns: column..<(column + Self.sample), rows: row..<(row + Self.sample))
        // A photo that became darker has less grain, and the answer's own grain shows that already.
        let light = min(1, (after[calmest.x, calmest.y] + 8) / (before[calmest.x, calmest.y] + 8))
        var most: Float = 0
        let fine = (0..<3).map { channel in
            var photo = photoPlace.plane(channel) * light, answer = answerPlace.plane(channel)
            var missing = Plane(width: Self.sample, height: Self.sample)
            for size in Self.sizes {
                let photoRest = photo.blurred(size), answerRest = answer.blurred(size)
                let grain = photo - photoRest, own = answer - answerRest
                let strength = (1 - min(1, own.squared.mean / max(grain.squared.mean, 0.0001))).squareRoot()
                missing = missing + grain * strength
                photo = photoRest
                answer = answerRest
            }
            most = max(most, missing.squared.mean)
            return missing
        }
        // Less than this is not seen.
        guard most > 0.1 else { return nil }

        var random = Steady()
        var pattern = [[Float]](repeating: [Float](repeating: 0, count: Self.side * Self.side), count: 3)
        for top in stride(from: 0, to: Self.side, by: Self.piece) {
            for left in stride(from: 0, to: Self.side, by: Self.piece) {
                let x = Int.random(in: 0...(Self.sample - Self.piece), using: &random)
                let y = Int.random(in: 0...(Self.sample - Self.piece), using: &random)
                let turned = Bool.random(using: &random)
                for line in 0..<Self.piece {
                    let from = (y + (turned ? Self.piece - 1 - line : line)) * Self.sample + x
                    let to = (top + line) * Self.side + left
                    for channel in 0..<3 {
                        pattern[channel].replaceSubrange(to..<(to + Self.piece), with: fine[channel].values[from..<(from + Self.piece)])
                    }
                }
            }
        }
        self.pattern = pattern
    }

    /// One row of the pattern, for the pixels `columns` of row `row` of the photo.
    func fill(_ target: inout [Float], channel: Int, row: Int, columns: Range<Int>) {
        let start = (row % Self.side) * Self.side
        pattern[channel].withUnsafeBufferPointer { from in
            target.withUnsafeMutableBufferPointer { to in
                var done = 0
                while done < to.count {
                    let offset = (columns.lowerBound + done) % Self.side
                    let count = min(Self.side - offset, to.count - done)
                    (to.baseAddress! + done).update(from: from.baseAddress! + start + offset, count: count)
                    done += count
                }
            }
        }
    }

    /// The same numbers every time: the same answer gives the same photo.
    private struct Steady: RandomNumberGenerator {
        private var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }
}
