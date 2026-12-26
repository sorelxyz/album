import Accelerate
import CoreGraphics
import Foundation

/// The last step: writes the change into the photo's own pixels. A pixel whose `amount` is 0 is not touched.
struct Blend: Sendable {
    /// Where the photo is in the answer. It counts from the corner of the region.
    var placement: Placement
    var correction: Correction
    var detail: DetailTransfer
    var grain: Grain?
    /// How much of the change each place gets, on the measuring grid.
    var amount: Plane

    /// Changes `photo` inside `region`. The answer is resampled piece by piece, so this needs little memory.
    func apply(answer: Raster, to photo: Raster, region: CGRect) {
        guard let active = active(in: region) else { return }
        let piece = 64
        let count = (active.rows.count + piece - 1) / piece
        DispatchQueue.concurrentPerform(iterations: count) { index in
            let start = active.rows.lowerBound + index * piece
            let rows = start..<min(start + piece, active.rows.upperBound)
            write(rows: rows, columns: active.columns, answer: answer, to: photo, region: region)
        }
    }

    /// The rows and columns of the region that change.
    private func active(in region: CGRect) -> (rows: Range<Int>, columns: Range<Int>)? {
        var left = amount.width, right = -1, top = amount.height, bottom = -1
        for y in 0..<amount.height {
            let row = amount.values[(y * amount.width)..<((y + 1) * amount.width)]
            guard vDSP.maximum(row) > 0 else { continue }
            top = min(top, y)
            bottom = y
            left = min(left, row.firstIndex { $0 > 0 }! - row.startIndex)
            right = max(right, row.lastIndex { $0 > 0 }! - row.startIndex)
        }
        guard right >= left else { return nil }
        func range(_ first: Int, _ last: Int, _ grid: Int, _ length: Double) -> Range<Int> {
            // One step more to each side: values between two places of the grid.
            let step = length / Double(grid)
            return max(0, Int((Double(first - 1) * step).rounded(.down)))..<min(Int(length), Int((Double(last + 2) * step).rounded(.up)))
        }
        return (range(top, bottom, amount.height, region.height), range(left, right, amount.width, region.width))
    }

    private func write(rows: Range<Int>, columns: Range<Int>, answer: Raster, to photo: Raster, region: CGRect) {
        let count = columns.count, length = vDSP_Length(count)
        let grid = (width: amount.width, height: amount.height)
        let places = Plane.columns(columns, of: region.width, grid: grid.width)
        var scratch = [Float](repeating: 0, count: grid.width)
        func buffer() -> [Float] { [Float](repeating: 0, count: count) }
        var amounts = buffer(), trust = buffer(), gain = buffer(), base = buffer(), rest = buffer()
        var original = buffer(), changed = buffer()
        var sources = [buffer(), buffer(), buffer()]
        var placed: Raster?

        for row in rows {
            let y = (Double(row) + 0.5) * Double(grid.height) / region.height - 0.5
            func fill(_ target: inout [Float], from plane: Plane) {
                Plane.interpolateRow(
                    plane.values, width: grid.width, height: grid.height, y: y, columns: places, scratch: &scratch, into: &target)
            }
            fill(&amounts, from: amount)
            guard vDSP.maximum(amounts) > 0 else { continue }
            // Only pieces with something to change need the answer.
            let source = placed ?? answer.placed(placement, columns: columns, rows: rows)
            placed = source
            fill(&trust, from: detail.trust)

            let from = source.bytes + (row - rows.lowerBound) * source.rowBytes
            for channel in 0..<3 { vDSP_vfltu8(from + channel, 4, &sources[channel], 1, length) }
            let target = photo.bytes + (Int(region.minY) + row) * photo.rowBytes + (Int(region.minX) + columns.lowerBound) * 4
            for channel in 0..<3 {
                vDSP_vfltu8(target + channel, 4, &original, 1, length)
                fill(&gain, from: detail.gain[channel])
                fill(&base, from: detail.base[channel])

                // The answer in the colours of the photo.
                if correction.map == .identity {
                    vDSP.add(0, sources[channel], result: &changed)
                } else {
                    let map = correction.map.rows[channel]
                    vDSP.multiply(map[0], sources[0], result: &changed)
                    vDSP.add(multiplication: (sources[1], map[1]), changed, result: &changed)
                    vDSP.add(multiplication: (sources[2], map[2]), map[3], result: &rest)
                    vDSP.add(changed, rest, result: &changed)
                }
                if let smooth = correction.rest {
                    fill(&rest, from: smooth[channel])
                    vDSP.add(changed, rest, result: &changed)
                }

                if let grain {
                    grain.fill(&rest, channel: channel, row: row, columns: columns)
                    vDSP.add(changed, rest, result: &changed)
                }

                // With the photo's detail where it can be trusted: changed + trust × (gain × original + base − changed).
                vDSP.add(multiplication: (gain, original), base, result: &gain)
                move(&changed, towards: gain, by: trust)
                // And into the photo: original + amount × (changed − original).
                move(&original, towards: changed, by: amounts)
                vDSP.clip(original, to: 0...255, result: &original)
                vDSP_vfixru8(original, 1, target + channel, 4, length)
            }
        }
    }
}

/// `values` + `share` × (`goal` − `values`). With a share of 0 a value stays exactly the same.
private func move(_ values: inout [Float], towards goal: [Float], by share: [Float]) {
    let step = vDSP.multiply(share, vDSP.subtract(goal, values))
    vDSP.add(values, step, result: &values)
}
