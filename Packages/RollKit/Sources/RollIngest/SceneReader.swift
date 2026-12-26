import CoreImage
import Foundation
import simd

/// Reads from the RAW decoder what an editing copy needs of one photo: its scene light, and what the decoder does to
/// that light afterwards (`SceneLook`). Everything is measured on the decoder itself, so no camera needs a profile here.
///
/// It changes the settings of the decoder it is given while it works, and sets every one back.
struct SceneReader {
    private let raw: CIRAWFilter
    /// Keeps the decoded sensor data between the many small renders of one photo.
    private let context: CIContext
    /// The full size, upright.
    let size: CGSize
    let temperature: Double
    let tint: Double

    /// Nodes per side of the colour table, and the nodes of the white balance grid.
    static let toneSide = 25
    static let toneNodes = 1024
    static let temperatures: [Double] = [2000, 2200, 2500, 2900, 3400, 4100, 5200, 7000, 10000, 17000, 50000]
    static let tints: [Double] = [-150, -120, -90, -60, -30, 0, 30, 60, 90, 120, 150]

    init(raw: CIRAWFilter, context: CIContext) throws {
        self.raw = raw
        self.context = context
        guard let image = raw.outputImage, !image.extent.isEmpty, !image.extent.isInfinite
        else { throw EditingCopyError.cannotMake("The decoder gives no picture.") }
        size = image.extent.size
        temperature = Double(raw.neutralTemperature)
        tint = Double(raw.neutralTint)
    }

    // MARK: Scene light

    /// The light before the tone curve, Rec. 2020 numbers, at most `maxPixel` on the long edge. 1 is a full sensor.
    ///
    /// Below full size the decoder leaves its own noise reduction and sharpening out (as it does for the original in the
    /// edit panel), so the recipe's sliders find the same picture here as there.
    func light(maxPixel: Int) throws -> CIImage {
        let image = try withSceneSettings {
            raw.scaleFactor = Float(EditRenderSource.scale(fitting: size, maxPixel: maxPixel))
            return raw.outputImage
        }
        guard let light = image.matchedFromWorkingSpace(to: SceneSpace.linear)
        else { throw EditingCopyError.cannotMake("The scene light cannot be read.") }
        return light
    }

    /// Runs `body` with every look of the decoder switched off, then sets the decoder's own values back.
    private func withSceneSettings(_ body: () -> CIImage?) throws -> CIImage {
        let (boost, shadows, gamut, range) = (
            raw.boostAmount, raw.boostShadowAmount, raw.isGamutMappingEnabled, raw.extendedDynamicRangeAmount)
        raw.boostAmount = 0
        raw.boostShadowAmount = 0
        raw.isGamutMappingEnabled = false
        // Highlights above white are kept.
        raw.extendedDynamicRangeAmount = 2
        defer {
            raw.boostAmount = boost
            raw.boostShadowAmount = shadows
            raw.isGamutMappingEnabled = gamut
            raw.extendedDynamicRangeAmount = range
        }
        guard let image = body() else { throw EditingCopyError.cannotMake("The decoder gives no scene light.") }
        return image
    }

    // MARK: Tone

    /// The decoder's tone curve and colour mix. The decoder lets a filter work on its light just before them; this one
    /// puts known colours there and reads what comes out.
    func tone() throws -> SceneTone {
        let nodes = Self.toneNodes, side = Self.toneSide
        // Greys first. They show where white begins, and give the curve.
        let probeTop = 64.0
        func grey(_ index: Int, _ top: Double) -> Double { top * pow(Double(index) / Double(nodes - 1), 4) }
        let greys = try developed((0..<nodes).map { SIMD3(repeating: Float(grey($0, probeTop))) }).map { Double($0.y) }
        guard let white = greys.firstIndex(where: { $0 >= 0.9999 }), white > 0, greys[0] < 0.05
        else { throw EditingCopyError.cannotMake("The decoder's tone curve cannot be read.") }
        let whiteLight = grey(white, probeTop)

        /// The place in the table for one channel: evenly spaced for the eye up to white, which is exactly on a node,
        /// then on for light above it, because a strong colour is not white yet when its brightest channel is.
        let whitePlace = Double((side - 1) * 5 / 8) / Double(side - 1)
        func place(_ light: Double, _ finished: Double) -> Double {
            let extended = light <= whiteLight ? min(finished, 1) : 1 + 0.15 * (light / whiteLight - 1)
            return Self.sRGBCurve(extended) * whitePlace
        }
        // The light at which the last node is reached.
        let top = whiteLight * (1 + (Self.sRGBLight(1 / whitePlace) - 1) / 0.15)
        let lights = (0..<nodes).map { grey($0, top) }
        let finished = try developed(lights.map { SIMD3(repeating: Float($0)) }).map { Double($0.y) }
        var curve = zip(lights, finished).map { place($0, $1) }
        // Never flat and never falling, so every place has one light.
        for index in 1..<nodes { curve[index] = max(curve[index], curve[index - 1] + 1e-7) }
        let last = curve[nodes - 1]
        curve = curve.map { min(1, $0 / last) }

        let steps = (0..<side).map { Float(Self.light(at: Double($0) / Double(side - 1), curve: curve, lights: lights)) }
        var colours: [SIMD3<Float>] = []
        colours.reserveCapacity(side * side * side)
        for blue in steps { for green in steps { for red in steps { colours.append(SIMD3(red, green, blue)) } } }
        var table = Data(capacity: colours.count * 6)
        for colour in try developed(colours) {
            for channel in 0..<3 {
                let value = UInt16((min(max(Self.sRGBCurve(Double(colour[channel])), 0), 1) * 65535).rounded())
                table.append(UInt8(value & 0xff))
                table.append(UInt8(value >> 8))
            }
        }
        return SceneTone(top: top, curve: curve.map(Float.init), side: side, table: table)
    }

    /// The light whose place in the curve is `place`.
    private static func light(at place: Double, curve: [Double], lights: [Double]) -> Double {
        guard let upper = curve.firstIndex(where: { $0 >= place }) else { return lights[lights.count - 1] }
        guard upper > 0 else { return lights[0] }
        let share = (place - curve[upper - 1]) / (curve[upper] - curve[upper - 1])
        // Between two nodes the filter walks evenly over the fourth root.
        let root = pow(lights[upper - 1], 0.25) + share * (pow(lights[upper], 0.25) - pow(lights[upper - 1], 0.25))
        return pow(root, 4)
    }

    /// What the decoder, with its own settings, makes of these lights. Rec. 2020 numbers on both sides.
    private func developed(_ colours: [SIMD3<Float>]) throws -> [SIMD3<Float>] {
        // The decoder turns the picture after the filter: without a turn both sides have one layout.
        let orientation = raw.orientation
        raw.orientation = .up
        defer { raw.orientation = orientation }
        raw.scaleFactor = Float(EditRenderSource.scale(fitting: size, maxPixel: 512))
        guard let extent = raw.outputImage?.extent.integral, extent.width >= 1, extent.height >= 1
        else { throw EditingCopyError.cannotMake("The decoder gives no picture.") }
        let width = Int(extent.width), pixels = width * Int(extent.height)
        let probe = SceneProbe()
        raw.linearSpaceFilter = probe
        defer { raw.linearSpaceFilter = nil }
        var result: [SIMD3<Float>] = []
        result.reserveCapacity(colours.count)
        while result.count < colours.count {
            try Task.checkCancellation()
            let part = colours[result.count..<min(colours.count, result.count + pixels)]
            var values = [Float](repeating: 1, count: pixels * 4)
            for (index, colour) in part.enumerated() {
                for channel in 0..<3 { values[index * 4 + channel] = colour[channel] }
            }
            probe.replacement = CIImage(
                bitmapData: values.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16, size: extent.size,
                format: .RGBAf, colorSpace: SceneSpace.linear
            ).transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            guard let image = raw.outputImage, probe.isUsed
            else { throw EditingCopyError.cannotMake("The decoder's tone curve cannot be read.") }
            let output = floats(image, extent: extent)
            for index in 0..<part.count {
                let colour = SIMD3(output[index * 4], output[index * 4 + 1], output[index * 4 + 2])
                guard colour.x.isFinite, colour.y.isFinite, colour.z.isFinite
                else { throw EditingCopyError.cannotMake("The decoder's tone curve cannot be read.") }
                result.append(colour)
            }
        }
        return result
    }

    // MARK: White balance

    /// The decoder's white balance as matrices, fitted between small renders of the photo's own light.
    func whiteBalance() throws -> SceneWhiteBalance {
        defer {
            raw.neutralTemperature = Float(temperature)
            raw.neutralTint = Float(tint)
        }
        func small() throws -> [Float] {
            let image = try light(maxPixel: 128)
            return floats(image.matchedToWorkingSpace(from: SceneSpace.linear) ?? image, extent: image.extent.integral)
        }
        let recorded = try small()
        var matrices: [Float] = []
        for temperature in Self.temperatures {
            for tint in Self.tints {
                try Task.checkCancellation()
                raw.neutralTemperature = Float(temperature)
                raw.neutralTint = Float(tint)
                let rows = try Self.fit(from: recorded, to: small()).inverse.transpose
                for row in 0..<3 { for column in 0..<3 { matrices.append(Float(rows[row][column])) } }
            }
        }
        let result = SceneWhiteBalance(temperatures: Self.temperatures, tints: Self.tints, matrices: matrices)
        guard result.isComplete else { throw EditingCopyError.cannotMake("The white balance cannot be read.") }
        return result
    }

    /// The matrix that takes the pixels `from` to `to` (RGBA), by least squares. Where a photo has too few colours to say
    /// (a grey wall), it stays near one factor per channel.
    static func fit(from: [Float], to: [Float]) throws -> simd_double3x3 {
        var xx = simd_double3x3(0), yx = simd_double3x3(0)
        for index in stride(from: 0, to: min(from.count, to.count) - 3, by: 4) {
            let x = SIMD3(Double(from[index]), Double(from[index + 1]), Double(from[index + 2]))
            let y = SIMD3(Double(to[index]), Double(to[index + 1]), Double(to[index + 2]))
            // Black pixels say nothing, and where the sensor was full the decoder does more than a matrix.
            guard x.max() > 0.0005, x.max() < 0.8 else { continue }
            xx += simd_double3x3(x * x.x, x * x.y, x * x.z)
            yx += simd_double3x3(y * x.x, y * x.y, y * x.z)
        }
        let power = xx[0, 0] + xx[1, 1] + xx[2, 2]
        guard power > 0 else { throw EditingCopyError.cannotMake("The photo has no light to read the white balance from.") }
        let gains = SIMD3(yx[0, 0] / xx[0, 0], yx[1, 1] / xx[1, 1], yx[2, 2] / xx[2, 2])
        let hold = power * 1e-6
        return (yx + hold * simd_double3x3(diagonal: gains)) * (xx + hold * matrix_identity_double3x3).inverse
    }

    // MARK: Helpers

    /// RGBA float pixels with Rec. 2020 numbers, the top row first.
    private func floats(_ image: CIImage, extent: CGRect) -> [Float] {
        let width = Int(extent.width), height = Int(extent.height)
        var values = [Float](repeating: 0, count: width * height * 4)
        values.withUnsafeMutableBytes {
            context.render(
                image, toBitmap: $0.baseAddress!, rowBytes: width * 16, bounds: extent, format: .RGBAf,
                colorSpace: SceneSpace.linear)
        }
        return values
    }

    static func sRGBCurve(_ x: Double) -> Double {
        x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
    }

    static func sRGBLight(_ y: Double) -> Double {
        y <= 0.04045 ? y / 12.92 : pow((y + 0.055) / 1.055, 2.4)
    }
}

/// Stands in the decoder's linear step and puts another picture in place of the photo's light.
private final class SceneProbe: CIFilter {
    @objc dynamic var inputImage: CIImage?
    var replacement: CIImage?
    /// True once the decoder asked for it: a decoder without this step would ignore the filter.
    private(set) var isUsed = false

    override var outputImage: CIImage? {
        isUsed = true
        return replacement
    }
}
