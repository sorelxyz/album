import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import simd

/// The colour spaces of an editing copy. Its numbers are scene light with Rec. 2020 primaries.
enum SceneSpace {
    /// The numbers of the picture filters: what a `CIContext` without its own working space uses.
    static let working = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)!
    /// The label of the stored picture. Another program shows it flat and pale; its numbers are `SceneCoding` codes.
    static let stored = CGColorSpace(name: CGColorSpace.itur_2020)!
}

/// How scene light becomes the numbers 0 to 1 of a 10-bit picture: a logarithm, so every stop gets as many steps. 1 is
/// where the camera's sensor is full; `top` leaves room for highlights the decoder rebuilds above it, and `floor` for
/// the noise around black.
struct SceneCoding: Codable, Equatable, Sendable {
    var gain = 512.0
    var top = 16.0
    var floor = 0.002

    private var span: Double { log2(1 + gain * (top + floor)) }

    func code(_ light: Double) -> Double {
        log2(1 + gain * (min(max(light, -floor), top) + floor)) / span
    }

    func light(_ code: Double) -> Double {
        (exp2(code * span) - 1) / gain - floor
    }

    /// Scene light to codes.
    func encode(_ image: CIImage) -> CIImage {
        // Multiplied first: `CIColorMatrix` drops a bias as small as `floor`. The curve filter needs its nodes where the
        // dark tones are, so it runs on the fourth root.
        let most = gain * (top + floor)
        let rooted = image.scaled(by: SIMD3(repeating: gain), bias: gain * floor).clamped(to: most).raised(to: 0.25)
        let table = CurveTable(count: 4096) { code(pow($0, 4) * most / gain - floor) }
        return rooted.mapped(through: table, upTo: pow(most, 0.25))
    }

    /// Codes to scene light.
    func decode(_ image: CIImage) -> CIImage {
        image.mapped(through: CurveTable(count: 4096) { light($0) })
    }
}

/// What the RAW decoder makes of scene light: its tone curve, then a small table for the way it mixes the colours of
/// strong tones, which no curve can do.
struct SceneTone: Codable, Equatable, Sendable {
    /// Light above this is white in every channel.
    var top: Double
    /// `curve[i]` is the place in `table` of the light `top * (i / (count - 1))^4`.
    var curve: [Float]
    /// Nodes per side of `table`.
    var side: Int
    /// Red, green, blue as 16-bit little-endian numbers, red fastest: the finished colour, Rec. 2020 primaries, with
    /// the sRGB transfer curve.
    var table: Data

    /// Light with Rec. 2020 primaries to the finished picture, in the working space.
    func apply(_ image: CIImage, curve prepared: CurveTable, cube: Data) -> CIImage {
        let places = image.scaled(by: SIMD3(repeating: 1 / top)).clamped(to: 1).raised(to: 0.25).mapped(through: prepared)
        let mixed = CIFilter.colorCube()
        mixed.inputImage = places
        mixed.cubeDimension = Float(side)
        mixed.cubeData = cube
        let linear = CIFilter.sRGBToneCurveToLinear()
        linear.inputImage = mixed.outputImage
        guard let result = linear.outputImage else { return image }
        return result.matchedToWorkingSpace(from: SceneSpace.linear) ?? result
    }

    /// The table as the filter wants it: float, with an alpha.
    var cubeData: Data {
        var values = [Float]()
        values.reserveCapacity(side * side * side * 4)
        table.withUnsafeBytes { bytes in
            for node in 0..<(side * side * side) {
                for channel in 0..<3 {
                    let low = UInt16(bytes[(node * 3 + channel) * 2]), high = UInt16(bytes[(node * 3 + channel) * 2 + 1])
                    values.append(Float(low | high << 8) / 65535)
                }
                values.append(1)
            }
        }
        return values.withUnsafeBytes { Data($0) }
    }

    var isComplete: Bool {
        top > 0 && curve.count > 1 && curve.allSatisfy(\.isFinite) && (2...128).contains(side)
            && table.count == side * side * side * 6
    }
}

/// The decoder's white balance as matrices on scene light, on a grid of temperatures and tints. Its step from the
/// recorded white balance to another one is linear before the tone curve, so a matrix is exact, where
/// `CITemperatureAndTint` breaks for very warm light.
///
/// The matrices lead back to the recorded light. Between the nodes these change evenly; the way there grows like 1/x for
/// warm light with a green tint, and no curve through a few nodes follows that.
struct SceneWhiteBalance: Codable, Equatable, Sendable {
    /// Rising temperatures in kelvin and rising tints; the matrices for `temperatures[0]` come first.
    var temperatures: [Double]
    var tints: [Double]
    /// Nine numbers per node, row by row: light with that white balance to light with the recorded one.
    var matrices: [Float]

    var isComplete: Bool {
        temperatures.count > 1 && tints.count > 1 && matrices.count == temperatures.count * tints.count * 9
            && matrices.allSatisfy(\.isFinite)
    }

    /// The step from the recorded white balance to another one.
    func matrix(temperature: Double, tint: Double, from recorded: (temperature: Double, tint: Double)) -> simd_double3x3 {
        // Both ends from the grid: at the recorded values the step is exactly nothing.
        back(temperature: temperature, tint: tint).inverse * back(temperature: recorded.temperature, tint: recorded.tint)
    }

    private func back(temperature: Double, tint: Double) -> simd_double3x3 {
        // Equal steps in 1/kelvin look equal.
        let row = Self.weights(1e6 / max(temperature, 1), in: temperatures.map { 1e6 / $0 })
        let column = Self.weights(tint, in: tints)
        var result = simd_double3x3(0)
        for (r, rowWeight) in row {
            for (c, columnWeight) in column {
                let start = (r * tints.count + c) * 9
                let m = matrices[start..<(start + 9)].map(Double.init)
                result += rowWeight * columnWeight * simd_double3x3(rows: [
                    SIMD3(m[0], m[1], m[2]), SIMD3(m[3], m[4], m[5]), SIMD3(m[6], m[7], m[8]),
                ])
            }
        }
        return result
    }

    /// The nodes around `value` and their shares: a cubic through the four nearest, a line where there are fewer.
    private static func weights(_ value: Double, in nodes: [Double]) -> [(Int, Double)] {
        let rising = nodes[1] > nodes[0]
        let value = min(max(value, min(nodes[0], nodes[nodes.count - 1])), max(nodes[0], nodes[nodes.count - 1]))
        let above = nodes.firstIndex { rising ? $0 >= value : $0 <= value } ?? nodes.count - 1
        let upper = max(1, above)
        let used = max(0, upper - 2)...min(nodes.count - 1, upper + 1)
        return used.map { i in
            (i, used.reduce(1.0) { $1 == i ? $0 : $0 * (value - nodes[$1]) / (nodes[i] - nodes[$1]) })
        }
    }
}

/// Everything that turns the stored scene light of a RAW photo into the picture its decoder would make.
struct SceneLook: Codable, Equatable, Sendable {
    var coding: SceneCoding
    var tone: SceneTone
    var whiteBalance: SceneWhiteBalance

    var isComplete: Bool { tone.isComplete && whiteBalance.isComplete }
}

/// A `SceneLook` with its tables ready for the filters: made once per open copy.
struct PreparedSceneLook {
    let look: SceneLook
    let recorded: (temperature: Double, tint: Double)
    private let curve: CurveTable
    private let cube: Data

    init(_ look: SceneLook, recorded: (temperature: Double, tint: Double)) {
        self.look = look
        self.recorded = recorded
        curve = CurveTable(values: look.tone.curve)
        cube = look.tone.cubeData
    }

    /// Scene light to the finished picture. Nil keeps the recorded temperature or tint; `exposure` is in stops. `lightTone`
    /// and `masks` work on the light before the tone curve, as `LightToneStep` does in the decoder.
    func develop(
        _ light: CIImage, temperature: Double?, tint: Double?, exposure: Double, lightTone: LightTone? = nil,
        masks: [MaskLight] = []
    ) -> CIImage {
        var step = matrix_identity_double3x3
        if temperature != nil || tint != nil {
            step = look.whiteBalance.matrix(
                temperature: temperature ?? recorded.temperature, tint: tint ?? recorded.tint, from: recorded)
        }
        step = exp2(exposure) * step
        var lit = step == matrix_identity_double3x3 ? light : light.multiplied(by: step)
        lit = MaskLight.apply(lightTone, masks, to: lit, light: .scene, luminance: LightTone.rec2020)
        return look.tone.apply(lit, curve: curve, cube: cube)
    }
}

/// A function on 0 to 1 as evenly spaced values, for `CIColorCurves`.
struct CurveTable {
    let data: Data

    init(values: [Float]) {
        data = values.flatMap { [$0, $0, $0] }.withUnsafeBytes { Data($0) }
    }

    init(count: Int, _ function: (Double) -> Double) {
        self.init(values: (0..<count).map { Float(function(Double($0) / Double(count - 1))) })
    }
}

/// Arithmetic on the working-space numbers of an image; no colour is converted.
extension CIImage {
    func scaled(by factors: SIMD3<Double>, bias: Double = 0) -> CIImage {
        multiplied(by: simd_double3x3(diagonal: factors), bias: bias)
    }

    func multiplied(by matrix: simd_double3x3, bias: Double = 0) -> CIImage {
        let filter = CIFilter.colorMatrix()
        let rows = matrix.transpose
        filter.inputImage = self
        filter.rVector = CIVector(x: rows[0].x, y: rows[0].y, z: rows[0].z, w: 0)
        filter.gVector = CIVector(x: rows[1].x, y: rows[1].y, z: rows[1].z, w: 0)
        filter.bVector = CIVector(x: rows[2].x, y: rows[2].y, z: rows[2].z, w: 0)
        filter.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        filter.biasVector = CIVector(x: bias, y: bias, z: bias, w: 0)
        return filter.outputImage ?? self
    }

    func clamped(to most: Double) -> CIImage {
        let filter = CIFilter.colorClamp()
        filter.inputImage = self
        filter.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        filter.maxComponents = CIVector(x: most, y: most, z: most, w: 1)
        return filter.outputImage ?? self
    }

    func raised(to power: Double) -> CIImage {
        let filter = CIFilter.gammaAdjust()
        filter.inputImage = self
        filter.power = Float(power)
        return filter.outputImage ?? self
    }

    /// `most` is the number at the last value of `table`.
    func mapped(through table: CurveTable, upTo most: Double = 1) -> CIImage {
        let filter = CIFilter.colorCurves()
        filter.inputImage = self
        filter.curvesData = table.data
        filter.curvesDomain = CIVector(x: 0, y: most)
        // The space these numbers are in already, so the filter converts nothing.
        filter.colorSpace = SceneSpace.working
        return filter.outputImage ?? self
    }
}
