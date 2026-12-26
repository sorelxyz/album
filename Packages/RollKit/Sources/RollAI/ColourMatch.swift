import Accelerate
import Foundation

/// The change of colour that brings the answer back to the photo: each channel from all three and a constant, on the
/// stored values from 0 to 255.
struct ColourMap: Equatable, Sendable {
    /// Three rows of red, green, blue and the constant.
    var rows: [[Float]]

    static let identity = ColourMap(rows: [[1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0]])

    func applied(to rgb: [Plane]) -> [Plane] {
        guard self != .identity else { return rgb }
        return rows.map { rgb[0] * $0[0] + rgb[1] * $0[1] + rgb[2] * $0[2] + $0[3] }
    }
}

enum ColourMatch {
    /// The colour map from `answer` to `photo` where `weight` says that both should be the same, and the part of that
    /// area where it holds (0 to 1). Places that do not fit (the model changed something there) do not count.
    ///
    /// The slopes stay near 1 unless the area has enough different colours to tell: a grey wall must not decide what
    /// happens to a red dress.
    static func fit(answer: [Plane], photo: [Plane], weight: Plane) -> (map: ColourMap, share: Double) {
        let known = vDSP.threshold(weight.values, to: 0.05, with: .zeroFill)
        guard known.reduce(0, { $0 + ($1 > 0 ? 1 : 0) }) >= 24 else { return (.identity, 0) }
        func usual(_ plane: Plane) -> Float { median(vDSP.compress(plane.values, gatingVector: known, nonZeroGatingCount: nil)) }
        var base = weight
        base.values = known
        let total = Double(base.sum)

        // The start: the usual difference of each channel.
        var map = ColourMap.identity
        for channel in 0..<3 { map.rows[channel][3] = usual(photo[channel] - answer[channel]) }

        let one = Plane(width: weight.width, height: weight.height, value: 1)
        let samples = answer + [one]
        // The difference to "no change", so that the ridge pulls towards it.
        let differences = (0..<3).map { photo[$0] - answer[$0] }
        var share = 0.0
        for _ in 0..<6 {
            // How far each place is off; the worst channel counts.
            let fitted = map.applied(to: answer)
            var miss = (fitted[0] - photo[0]).magnitude
            for channel in 1..<3 { miss = Plane.maximum(miss, (fitted[channel] - photo[channel]).magnitude) }
            let limit = 4 * min(max(1.5 * usual(miss), 1), 8)
            // 1 for a perfect fit, 0 from the limit on.
            let fit = (miss.squared * (-1 / (limit * limit)) + 1).clipped(0...1)
            var held = base
            held.values = vDSP.multiply(base.values, vDSP.clip(vDSP.threshold(fit.values, to: 1e-6, with: .signedConstant(1)), to: 0...1))
            share = Double(held.sum) / total

            let weighted = samples.map { $0 * (base * fit.squared) }
            var normal = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
            for i in 0..<4 {
                for j in 0..<4 { normal[i][j] = Double(vDSP.dot(weighted[i].values, samples[j].values)) }
            }
            guard normal[3][3] > 1 else { return (.identity, 0) }
            // A spread of 6 of 255 in the area is what a slope needs to move halfway.
            for i in 0..<3 { normal[i][i] += normal[3][3] * 36 }
            for channel in 0..<3 {
                let right = weighted.map { Double(vDSP.dot($0.values, differences[channel].values)) }
                guard let row = solve(normal, right) else { continue }
                for i in 0..<4 { map.rows[channel][i] = Float(row[i]) + (i == channel ? 1 : 0) }
            }
        }
        return (map, share)
    }

    /// Fills a small plane smoothly from the places that have a weight: near them it follows the values, between and
    /// beyond them it changes as little as possible. Without any weight it is 0.
    static func filled(_ values: Plane, weight: Plane) -> Plane {
        let width = values.width, height = values.height
        var result = Plane(width: width, height: height)
        let average = weight.sum > 0 ? (values * weight).sum / weight.sum : 0
        result.values.withUnsafeMutableBufferPointer { u in
            values.values.withUnsafeBufferPointer { v in
                weight.values.withUnsafeBufferPointer { w in
                    for index in 0..<(width * height) { u[index] = average }
                    let pace: Float = 1.85
                    for _ in 0..<200 {
                        for y in 0..<height {
                            for x in 0..<width {
                                let index = y * width + x
                                var sum = w[index] * v[index], parts = w[index]
                                if x > 0 { sum += u[index - 1]; parts += 1 }
                                if x < width - 1 { sum += u[index + 1]; parts += 1 }
                                if y > 0 { sum += u[index - width]; parts += 1 }
                                if y < height - 1 { sum += u[index + width]; parts += 1 }
                                u[index] += pace * (sum / parts - u[index])
                            }
                        }
                    }
                }
            }
        }
        return result
    }

    static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        var sorted = values
        vDSP.sort(&sorted, sortOrder: .ascending)
        return sorted[sorted.count / 2]
    }
}

/// Brings the colours of the answer back to those of the photo: one colour map for everything, and a small smooth
/// difference that changes over the picture.
struct Correction: Sendable {
    var map = ColourMap.identity
    /// Added after the map, one plane for each channel; nil for nothing.
    var rest: [Plane]?

    /// The rest is an accident of the model, so it is small.
    private static let largestRest: Float = 12

    /// Measures the correction where `weight` says that both pictures should be the same. `share` is the part of that
    /// area where they are, after the correction.
    static func measured(photo: [Plane], answer: [Plane], weight: Plane) -> (correction: Correction, share: Double) {
        let scale = min(1, 256 / Double(max(weight.width, weight.height)))
        let width = max(8, Int((Double(weight.width) * scale).rounded())), height = max(8, Int((Double(weight.height) * scale).rounded()))
        let here = photo.map { $0.scaled(width: width, height: height) }
        let there = answer.map { $0.scaled(width: width, height: height) }
        // Only full weight counts: a place at the border of the painted part has some of the change in it.
        let known = weight.scaled(width: width, height: height).clipped(0...1)
        let (map, share) = ColourMatch.fit(answer: there, photo: here, weight: known)
        guard share > 0 else { return (Correction(), 0) }

        let mapped = map.applied(to: there)
        let differences = (0..<3).map { here[$0] - mapped[$0] }
        var most = differences[0].magnitude
        for channel in 1..<3 { most = Plane.maximum(most, differences[channel].magnitude) }
        let sure = known * most.smoothstep(largestRest * 1.5, largestRest * 0.75)
        let small = (width: max(4, width / 4), height: max(4, height / 4))
        let sureNear = sure.blurred(2)
        let smallWeight = sureNear.scaled(width: small.width, height: small.height).clipped(0...1)
        let rest = differences.map { difference in
            let near = (difference * sure).blurred(2) / (sureNear + 0.001)
            return ColourMatch.filled(near.scaled(width: small.width, height: small.height), weight: smallWeight * 2)
                .clipped(-largestRest...largestRest)
                .scaled(width: weight.width, height: weight.height)
        }
        return (Correction(map: map, rest: rest), share)
    }

    func applied(to rgb: [Plane]) -> [Plane] {
        let mapped = map.applied(to: rgb)
        guard let rest else { return mapped }
        return zip(mapped, rest).map { $0 + $1 }
    }

    /// How much this changes the answer on average, in steps of 255.
    func size(on rgb: [Plane], weight: Plane) -> Double {
        let after = applied(to: rgb)
        var most = (after[0] - rgb[0]).magnitude
        for channel in 1..<3 { most = Plane.maximum(most, (after[channel] - rgb[channel]).magnitude) }
        return Double((most * weight).sum / max(1, weight.sum))
    }
}
