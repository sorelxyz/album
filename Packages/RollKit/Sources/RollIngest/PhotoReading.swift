import CoreGraphics
import CoreImage
import Foundation
import RollCore
import simd

/// How many places of a picture have which brightness.
public struct Histogram: Equatable, Sendable {
    public static let binCount = 64
    /// Black to white, each 0…1: 1 is the highest one that is not a spike. Ready to draw: low ones are lifted a little, so
    /// they show.
    public var bins: [Double]
    /// The part of the picture that is plain black, or plain white, 0…1.
    public var lostInBlack: Double
    public var lostInWhite: Double

    /// Nil for a picture that cannot be read.
    public init?(_ picture: CGImage) {
        guard let small = SmallPicture(picture, width: 180, height: 120) else { return nil }
        var counts = [Double](repeating: 0, count: Self.binCount), black = 0.0, white = 0.0
        for value in small.brightness {
            counts[min(Self.binCount - 1, Int(value * 255 / 4))] += 1
            if value < 3.0 / 255 { black += 1 }
            if value > 252.0 / 255 { white += 1 }
        }
        let smooth = counts.indices.map { index -> Double in
            func near(_ step: Int) -> Double { counts[min(max(index + step, 0), Self.binCount - 1)] }
            return (near(-2) + 2 * near(-1) + 3 * near(0) + 2 * near(1) + near(2)) / 9
        }
        // The three highest can be spikes, such as a white wall: they end at the top.
        let top = max(smooth.sorted()[Self.binCount - 4] * 1.05, 1)
        bins = smooth.map { pow(min(1, $0 / top), 0.8) }
        (lostInBlack, lostInWhite) = (black / Double(small.brightness.count), white / Double(small.brightness.count))
    }
}

/// What "Auto" sets. `picture`: the photo without the section that Auto is for, about 512 pixels.
public enum AutoEdit {
    public static func light(for picture: CGImage) -> EditRecipe.Light {
        var light = EditRecipe.Light()
        guard let small = SmallPicture(picture, width: 120, height: 80) else { return light }
        let sorted = small.brightness.sorted()
        /// The light at a part of the way from the darkest to the brightest place.
        func at(_ part: Double) -> Double { max(SceneReader.sRGBLight(sorted[Int(Double(sorted.count) * part)]), 1e-4) }
        // The middle of the photo gets a middle light, as long as its brightest parts stay below white.
        let stops = min(max(log2(min(0.27 / at(0.5), 0.86 / at(0.985))), -1.2), 2.4)
        // A photo that is right already keeps its light.
        light.exposure = abs(stops) < 0.1 ? 0 : (stops * 20).rounded() / 20
        light.contrast = 14
        light.highlights = -16
        light.shadows = at(0.2) < 0.03 ? 26 : 12
        light.whites = 8
        light.blacks = -6
        return light
    }

    /// Temperature, tint and vibrance. The as-shot values are those of the photo (`EditRenderSource`).
    public static func colour(for picture: CGImage, asShotTemperature: Double, asShotTint: Double) -> EditRecipe.Color {
        var color = EditRecipe.Color()
        color.vibrance = 14
        guard let small = SmallPicture(picture, width: 120, height: 80) else { return color }
        // The brightest places have the colour of the light, without the very brightest ones: those can be plain white.
        let sorted = small.pixels.sorted { SmallPicture.brightness($0) < SmallPicture.brightness($1) }
        let bright = sorted[(sorted.count * 90 / 100)..<(sorted.count * 99 / 100)]
        let mean = bright.reduce(SIMD3(), +) / Double(bright.count)
        let cast = ColourCast(SIMD3(
            SceneReader.sRGBLight(mean.x), SceneReader.sRGBLight(mean.y), SceneReader.sRGBLight(mean.z)))
        // A weak cast can be the photo's own mood: half of it stays. A strong one is a wrong white balance.
        let share = abs(cast.blue) > 0.37 ? 0.92 : 0.45
        let change = cast.remedy * share
        guard abs(change.x) > 2 || abs(change.y) > 1 else { return color }
        color.temperature = EditRecipe.warmer(asShotTemperature, by: change.x).rounded()
        color.tint = min(max((asShotTint + change.y).rounded(), EditRecipe.tintRange.lowerBound), EditRecipe.tintRange.upperBound)
        return color
    }
}

/// How far a colour is from grey, in the two directions of a white balance.
private struct ColourCast {
    /// Blue against red, and green against both, as logarithms of light. Grey is 0 and 0.
    let blue, green: Double

    init(_ light: SIMD3<Double>) {
        func size(_ value: Double) -> Double { log(max(value, 1e-5)) }
        blue = size(light.z) - size(light.x)
        green = size(light.y) - (size(light.x) + size(light.z)) / 2
    }

    var size: Double { max(abs(blue), abs(green)) }

    /// How `blue` and `green` change with 1 mired warmer, and with 1 tint more. Measured on `CITemperatureAndTint` around
    /// 6500 K; the RAW decoder is close to it.
    static let effect = simd_double2x2(columns: (SIMD2(-0.0100, 0.0012), SIMD2(0, -0.0059)))

    /// About how many mired warmer, and how much more tint, make this colour grey.
    var remedy: SIMD2<Double> { Self.effect.inverse * -SIMD2(blue, green) }
}

/// A picture made small, to count its tones.
private struct SmallPicture {
    /// sRGB numbers, 0 to 1.
    let pixels: [SIMD3<Double>]
    var brightness: [Double] { pixels.map(Self.brightness) }

    static func brightness(_ c: SIMD3<Double>) -> Double { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    init?(_ picture: CGImage, width: Int, height: Int) {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        pixels = (0..<(width * height)).map { index in
            SIMD3(Double(bytes[index * 4]), Double(bytes[index * 4 + 1]), Double(bytes[index * 4 + 2])) / 255
        }
    }
}

extension EditRenderSource {
    /// The white balance with which the place (0…1 of the upright, uncropped photo) is grey; nil where no white balance
    /// can do that.
    ///
    /// It looks at the photo itself with one white balance after the other, a few small pictures: so it is right for every
    /// camera and for a small copy.
    public func whiteBalance(greyAt place: CGPoint, recipe: EditRecipe, context: CIContext) -> (temperature: Double, tint: Double)? {
        guard (0...1).contains(place.x), (0...1).contains(place.y), let asShotTemperature, let asShotTint else { return nil }
        // Only what moves the white balance counts: a preset can make the photo warmer. No other tool gives grey a colour,
        // but a look can, and a mask; those stay on top.
        var trial = EditRecipe()
        trial.optics = recipe.optics
        (trial.detail.enabled, trial.detail.enhanced) = (recipe.detail.enabled, recipe.detail.enhanced)
        if let preset = recipe.preset {
            var values = PresetValues()
            (values.warmth, values.tint) = (preset.values.warmth, preset.values.tint)
            trial.preset = preset
            trial.preset?.values = values
        }
        let own = recipe.color.enabled ? recipe.color : EditRecipe.Color()

        /// The light of the place with a white balance: mired and tint.
        func light(_ balance: SIMD2<Double>) -> SIMD3<Double>? {
            (trial.color.temperature, trial.color.tint) = (1e6 / balance.x, balance.y)
            return mean(of: image(recipe: trial, maxPixel: 1024), at: place, context: context)
        }
        let kelvin = EditRecipe.temperatureRange, tints = EditRecipe.tintRange
        let lowest = SIMD2(1e6 / kelvin.upperBound, tints.lowerBound), highest = SIMD2(1e6 / kelvin.lowerBound, tints.upperBound)
        var balance = SIMD2(1e6 / (own.temperature ?? asShotTemperature), own.tint ?? asShotTint)
            .clamped(lowerBound: lowest, upperBound: highest)

        // A place near white or black says little about its colour: look at it darker or brighter.
        guard var colour = light(balance) else { return nil }
        for _ in 0..<3 where colour.max() > 0.7 || colour.max() < 0.03 {
            trial.light.exposure += colour.max() > 0.7 ? -1.5 : 1.5
            guard let next = light(balance) else { return nil }
            colour = next
        }
        guard colour.max() > 0.003 else { return nil }

        // Steps towards grey. What each one really did says how long the next one has to be (Broyden's method). Mired fall
        // where it gets warmer.
        var cast = ColourCast(colour), effect = ColourCast.effect * simd_double2x2(diagonal: SIMD2(-1, 1))
        for _ in 0..<12 where cast.size > 0.005 {
            var step = effect.inverse * -SIMD2(cast.blue, cast.green)
            guard step.x.isFinite, step.y.isFinite else { break }
            step.clamp(lowerBound: SIMD2(-120, -80), upperBound: SIMD2(120, 80))
            let next = (balance + step).clamped(lowerBound: lowest, upperBound: highest)
            step = next - balance
            // At the end of both ranges.
            guard simd_length(step) > 0.01, let colour = light(next) else { break }
            let after = ColourCast(colour)
            let change = SIMD2(after.blue - cast.blue, after.green - cast.green), missed = change - effect * step
            effect += simd_double2x2(columns: (missed * step.x, missed * step.y)) * (1 / simd_length_squared(step))
            (balance, cast) = (next, after)
        }
        guard cast.size < 0.03 else { return nil }
        return (1e6 / balance.x, balance.y)
    }

    /// The light of a small square around a place of the whole photo. The mean is one of sRGB numbers: in rough places, such
    /// as grass, that is the colour that people see.
    private func mean(of image: CIImage, at place: CGPoint, context: CIContext) -> SIMD3<Double>? {
        let extent = image.extent.integral, side = 7
        guard !extent.isEmpty, !extent.isInfinite else { return nil }
        let square = CGRect(
            x: (extent.minX + place.x * extent.width).rounded(.down) - Double(side / 2),
            y: (extent.maxY - place.y * extent.height).rounded(.down) - Double(side / 2), width: Double(side), height: Double(side))
        var values = [Float](repeating: 0, count: side * side * 4)
        // Core Image keeps the square whole: beside the photo the border goes on.
        values.withUnsafeMutableBytes {
            context.render(
                image.clampedToExtent(), toBitmap: $0.baseAddress!, rowBytes: side * 16, bounds: square, format: .RGBAf,
                colorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!)
        }
        let sum = stride(from: 0, to: values.count, by: 4).reduce(SIMD3<Double>()) {
            $0 + SIMD3(Double(values[$1]), Double(values[$1 + 1]), Double(values[$1 + 2]))
        }
        let mean = sum / Double(side * side)
        return SIMD3(SceneReader.sRGBLight(mean.x), SceneReader.sRGBLight(mean.y), SceneReader.sRGBLight(mean.z))
    }
}
