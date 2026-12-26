import Accelerate
import CoreGraphics
import Foundation

/// Puts the answer of the image model into the photo, so that the photo stays the photo.
///
/// - With a painted part: only pixels in the painted part and its soft edge can change.
/// - Without one: only what the model really changed is taken from the answer. When most of the photo changed, all of
///   the answer is used.
/// - In both cases the fine detail comes from the photo wherever the answer shows the same thing.
///
/// The measuring happens on a smaller grid; the last step runs once over the pixels of the photo that can change.
struct Merge {
    /// The long edge of the measuring grid, at most.
    static let longestGrid = 2048.0

    let plan: CropPlan
    let painted: PaintedPart?

    /// The photo with the change, in the size and the colour space of the photo.
    func run(photo image: CGImage, answer: Raster) throws -> CGImage {
        let space = CGColorSpace.ofResult(for: image)
        let photo = try Raster(image, space: space)
        try Task.checkCancellation()
        guard let blend = try measure(photo: photo, answer: answer) else { return try photo.image(space: space) }
        try Task.checkCancellation()
        blend.apply(answer: answer, to: photo, region: plan.region)
        return try photo.image(space: space)
    }

    /// How far, in photo pixels, a change can go beyond the painted part. `step` is the size of a pixel of the measuring
    /// grid.
    static func softEdge(for box: CGRect, step: Double) -> Double {
        min(max(0.08 * min(box.width, box.height), 8, 5 * step), max(48, 5 * step))
    }

    // MARK: - Measuring

    /// Everything that the last step needs; nil when nothing changed.
    private func measure(photo: Raster, answer: Raster) throws -> Blend? {
        let region = plan.region
        let expected = placements(answer)
        // Not finer than the answer: detail that it cannot have would look like a difference.
        let long = max(region.width, region.height)
        let density = min(1, max(expected[0].scaleX, expected[0].scaleY))
        let scale = min(1, Self.longestGrid / long, max(density, 64 / long))
        let width = max(16, Int((region.width * scale).rounded())), height = max(16, Int((region.height * scale).rounded()))
        let stepX = region.width / Double(width), stepY = region.height / Double(height)

        let small = photo.scaled(region, width: width, height: height)
        let here = (0..<3).map(small.plane)
        let paint = try painted.map { try Paint($0, region: region, width: width, height: height) }
        let anywhere = Plane(width: width, height: height, value: 1)
        try Task.checkCancellation()

        let registration = Registration.measure(
            photo: Plane.luma(here), weight: paint?.outside ?? anywhere, answer: answer,
            expected: expected.map { $0.onGrid(x: stepX, y: stepY) })
        let onGrid = registration.placement
        let placement = Placement(
            scaleX: onGrid.scaleX / stepX, offsetX: onGrid.offsetX, scaleY: onGrid.scaleY / stepY, offsetY: onGrid.offsetY)
        try Task.checkCancellation()

        let placed = answer.placed(onGrid, columns: 0..<width, rows: 0..<height)
        var there = (0..<3).map(placed.plane)
        let covered = onGrid.covered(answerWidth: answer.width, answerHeight: answer.height).insetBy(dx: 1, dy: 1)
        let inside = anywhere.kept(inside: covered)

        var correction = Correction()
        let amount: Plane
        if let paint {
            if paint.canCompare {
                correction = Correction.measured(photo: here, answer: there, weight: paint.ring * inside).correction
                there = correction.applied(to: there)
            }
            amount = paint.amount
        } else {
            let (found, share) = Correction.measured(photo: here, answer: there, weight: inside)
            // The model often shifts the colours of everything a little. Most of the photo must agree about it.
            var changed: Plane?
            if share >= 0.4, found.size(on: there, weight: inside) <= Self.largestDrift {
                let corrected = found.applied(to: there)
                let map = changes(photo: here, answer: corrected, inside: inside)
                // When the shift is all there is, it is what the person asked for ("a little warmer").
                if map.sum >= Self.smallestChange || found.size(on: there, weight: inside) < Self.smallestDrift {
                    changed = map
                    correction = found
                    there = corrected
                }
            }
            let map = changed ?? changes(photo: here, answer: there, inside: inside)
            if map.sum < Self.smallestChange { return nil }
            if map.mean > 0.6 {
                amount = anywhere
                there = extended(there, photo: here, inside: inside)
            } else {
                amount = ChangeMap.soft(map).stretched(width: width, height: height).extended(from: covered)
            }
        }
        try Task.checkCancellation()

        let detail = DetailTransfer(photo: here, answer: there)
        let grain = Grain(photo: photo, region: region, answer: answer, placement: placement, here: here, there: there)
        return Blend(placement: placement, correction: correction, detail: detail, grain: grain, amount: amount)
    }

    /// A shift of all colours up to this (of 255) is an accident of the model when something else changed too.
    private static let largestDrift = 8.0
    /// A smaller shift than this is not a change at all.
    private static let smallestDrift = 1.5

    /// Places of the change map (at most 1024 wide). Less than this is chance.
    private static let smallestChange: Float = 6

    /// Where the photo is expected in the answer, the most likely place first.
    private func placements(_ answer: Raster) -> [Placement] {
        let sent = plan.sent, region = plan.region
        let scaleX = Double(answer.width) / sent.width, scaleY = Double(answer.height) / sent.height
        func placed(_ x: Double, _ y: Double) -> Placement {
            // The middle of what was sent is the middle of the answer.
            Placement(
                scaleX: x, offsetX: Double(answer.width) / 2 + (region.minX - sent.midX) * x,
                scaleY: y, offsetY: Double(answer.height) / 2 + (region.minY - sent.midY) * y)
        }
        let stretched = placed(scaleX, scaleY)
        // The model's sizes are not exactly the shapes that they are named after (1264 × 848 for 3:2).
        guard abs(log(scaleX / scaleY)) > 0.03 else { return [stretched] }
        let cut = max(scaleX, scaleY), whole = min(scaleX, scaleY)
        return [placed(cut, cut), placed(whole, whole), stretched]
    }

    /// The change map on a grid of at most 1024 pixels: finer differences are not changes that a person sees.
    private func changes(photo: [Plane], answer: [Plane], inside: Plane) -> Plane {
        let width = photo[0].width, height = photo[0].height
        let scale = min(1, 1024 / Double(max(width, height)))
        let w = max(16, Int((Double(width) * scale).rounded())), h = max(16, Int((Double(height) * scale).rounded()))
        return ChangeMap.changed(
            photo: photo.map { $0.scaled(width: w, height: h) }, answer: answer.map { $0.scaled(width: w, height: h) },
            inside: inside.stretched(width: w, height: h))
    }

    /// Where the answer ends before the photo does (the model moved everything), the photo continues in the light of the
    /// answer.
    private func extended(_ answer: [Plane], photo: [Plane], inside: Plane) -> [Plane] {
        guard inside.sum < Float(inside.values.count) else { return answer }
        let width = photo[0].width, height = photo[0].height
        let w = min(64, width), h = min(64, height)
        let weight = inside.blurred(Double(width) / 128)
        let outside = inside * -1 + 1
        return (0..<3).map { channel in
            let ratio = ((answer[channel].blurred(4) + 8) / (photo[channel].blurred(4) + 8)).clipped(0...4)
            let small = ((ratio * inside).blurred(Double(width) / 128) / (weight + 0.001)).scaled(width: w, height: h)
            let light = ColourMatch.filled(small, weight: weight.scaled(width: w, height: h).clipped(0...1))
                .scaled(width: width, height: height)
            return answer[channel] * inside + ((photo[channel] + 8) * light + -8).clipped(0...255) * outside
        }
    }
}

/// The painted part on the measuring grid.
private struct Paint {
    /// How much each pixel may change: 1 in the painted part, 0 beyond its soft edge.
    let amount: Plane
    /// 1 where the answer must show the photo.
    let outside: Plane
    /// The same, with the most weight near the painted part: its border must fit.
    let ring: Plane
    /// False when nearly everything is painted: there is nothing left to compare with.
    let canCompare: Bool

    init(_ painted: PaintedPart, region: CGRect, width: Int, height: Int) throws {
        let part = try painted.plane(of: region, width: width, height: height)
        let step = max(region.width / Double(width), region.height / Double(height))
        // The reach on this grid, one step short of the promise: the last step draws lines between the grid's pixels.
        let reach = max(2, Int((Merge.softEdge(for: painted.box, step: step) / step).rounded(.down)) - 1)
        let out = (reach + 1) / 2, first = (reach - out + 1) / 2, second = reach - out - first
        amount = part.spread(out).averaged(first).averaged(second).ended

        let long = Double(max(width, height))
        let rest = part.spread(reach + max(2, Int(long / 200))) * -1 + 1
        canCompare = rest.mean > 0.03
        outside = canCompare ? rest : Plane(width: width, height: height, value: 1)
        let band = max(8, Int(0.35 * min(painted.box.width, painted.box.height) / step))
        ring = rest * (part.spread(min(reach + band, Int(long / 6))) * 0.9 + 0.1)
    }
}
