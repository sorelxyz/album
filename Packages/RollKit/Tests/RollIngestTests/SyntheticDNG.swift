import Foundation

/// A small DNG written by hand: a RAW photo with known light, for what the RW2 fixture does not have (blown highlights,
/// another camera, a turned camera, few pixels).
enum SyntheticDNG {
    /// The sensor's numbers for full light.
    static let white = 16383.0

    /// `light(x, y)` is the camera's red, green and blue for a pixel of the sensor, 1 is a full sensor; more is cut
    /// off, as in a camera. `orientation` is the EXIF value. `noise` is in parts of a full sensor. `gains(u, v)` is a
    /// tone map that differs from place to place, as an iPhone writes it into a ProRAW file; places are 0 to 1.
    static func data(
        width: Int, height: Int, orientation: UInt16 = 1, noise: Double = 0.001, gains: ((Double, Double) -> Float)? = nil,
        light: (Int, Int) -> SIMD3<Double>
    ) -> Data {
        var random = SplitMix(state: 7)
        var pixels = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let colour = light(x, y)
                // Red and green in the even rows, green and blue in the odd ones.
                let value = y % 2 == 0 ? (x % 2 == 0 ? colour.x : colour.y) : (x % 2 == 0 ? colour.y : colour.z)
                let grain = noise * (Double(random.next() >> 11) / Double(1 << 53) - 0.5)
                pixels[y * width + x] = UInt16((min(max(value + grain, 0), 1) * white).rounded()).littleEndian
            }
        }

        var tags: [(UInt16, UInt16, UInt32, Data)] = []
        func bytes(_ tag: UInt16, _ values: [UInt8], type: UInt16 = 1) { tags.append((tag, type, UInt32(values.count), Data(values))) }
        func text(_ tag: UInt16, _ value: String) { bytes(tag, Array(value.utf8) + [0], type: 2) }
        func shorts(_ tag: UInt16, _ values: [UInt16]) { tags.append((tag, 3, UInt32(values.count), Data(values.flatMap { little($0) }))) }
        func longs(_ tag: UInt16, _ values: [UInt32]) { tags.append((tag, 4, UInt32(values.count), Data(values.flatMap { little($0) }))) }
        func ratios(_ tag: UInt16, signed: Bool, _ values: [Double]) {
            tags.append((tag, signed ? 10 : 5, UInt32(values.count), Data(values.flatMap {
                little(Int32(($0 * 10000).rounded())) + little(Int32(10000))
            })))
        }
        longs(254, [0])
        longs(256, [UInt32(width)])
        longs(257, [UInt32(height)])
        shorts(258, [16])
        shorts(259, [1])
        shorts(262, [32803])
        text(271, "Roll")
        text(272, "Test camera")
        longs(273, [0])  // The place of the pixels, filled in below.
        shorts(274, [orientation])
        shorts(277, [1])
        longs(278, [UInt32(height)])
        longs(279, [UInt32(width * height * 2)])
        shorts(33421, [2, 2])
        bytes(33422, [0, 1, 1, 2])
        bytes(50706, gains == nil ? [1, 4, 0, 0] : [1, 6, 0, 0])
        bytes(50707, [1, 1, 0, 0])
        text(50708, "Roll Test camera")
        longs(50714, [0])
        longs(50717, [UInt32(white)])
        ratios(50721, signed: true, [0.4716, 0.0603, -0.0830, -0.7798, 1.5474, 0.2480, -0.1496, 0.1937, 0.6651])
        ratios(50728, signed: false, neutral)
        shorts(50778, [21])
        if let gains {
            // ProfileGainTableMap (DNG 1.6): places, their distance and start, two gains for each place (dark and
            // bright, the same here), and the weights that make a brightness of a colour.
            let side = 32, step = 1 / Double(side)
            var map: [UInt8] = little(UInt32(side)) + little(UInt32(side))
            for number in [step, step, step / 2, step / 2] { map += little(number.bitPattern) }
            map += little(UInt32(2))
            for weight: Float in [0.1495, 0.2935, 0.057, 0, 0.5] { map += little(weight.bitPattern) }
            for v in 0..<side {
                for u in 0..<side {
                    let gain = gains((Double(u) + 0.5) * step, (Double(v) + 0.5) * step)
                    map += little(gain.bitPattern) + little(gain.bitPattern)
                }
            }
            bytes(52525, map, type: 7)
        }

        let start = 8, directory = 2 + tags.count * 12 + 4
        var extra = Data(), entries = Data(little(UInt16(tags.count)))
        var pixelPlace = 0
        for (tag, type, count, value) in tags {
            entries.append(contentsOf: little(tag) + little(type) + little(count))
            if tag == 273 { pixelPlace = entries.count }
            if value.count <= 4 {
                entries.append(value + Data(count: 4 - value.count))
            } else {
                entries.append(contentsOf: little(UInt32(start + directory + extra.count)))
                extra.append(value)
                if extra.count % 2 == 1 { extra.append(0) }
            }
        }
        entries.append(contentsOf: little(UInt32(0)))
        entries.replaceSubrange(pixelPlace..<(pixelPlace + 4), with: little(UInt32(start + directory + extra.count)))
        var file = Data([0x49, 0x49, 42, 0])
        file.append(contentsOf: little(UInt32(start)))
        file.append(entries)
        file.append(extra)
        pixels.withUnsafeBytes { file.append(contentsOf: $0) }
        return file
    }

    /// What the camera sees for grey light (its recorded white balance).
    static let neutral = [0.5, 1.0, 0.65]

    /// A landscape of soft tones: sky that is blown out in its middle, and coloured fields from dark to bright.
    static func scene(
        width: Int, height: Int, orientation: UInt16 = 1, gains: ((Double, Double) -> Float)? = nil
    ) -> Data {
        let fields: [SIMD3<Double>] = [
            SIMD3(1, 1, 1), SIMD3(1, 0.35, 0.2), SIMD3(0.3, 0.8, 0.25), SIMD3(0.2, 0.35, 0.9), SIMD3(0.95, 0.75, 0.2),
            SIMD3(0.8, 0.55, 0.42), SIMD3(0.5, 0.25, 0.6), SIMD3(0.2, 0.6, 0.6),
        ]
        let grey = SIMD3<Double>(neutral[0], neutral[1], neutral[2])
        let blue = SIMD3<Double>(0.21, 0.3, 0.45)
        return data(width: width, height: height, orientation: orientation, gains: gains) { x, y in
            let u = Double(x) / Double(width), v = Double(y) / Double(height)
            if v < 0.4 {
                let du = u - 0.6, dv = v - 0.15
                let sun = 3 * exp((du * du + dv * dv) * -30)
                return grey * blue + grey * sun
            }
            // Six stops from the horizon down.
            let strength = 0.012 * exp2((v - 0.4) / 0.6 * 6)
            return grey * fields[min(7, Int(u * 8))] * strength
        }
    }

    private static func little<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private struct SplitMix {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }
}
