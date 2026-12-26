import CoreImage
import Foundation
import ImageIO
import RollCore
@testable import RollIngest
import UniformTypeIdentifiers
import XCTest

/// Pictures with known colours for the tests of the picture engine, and ways to look at what became of them.
enum TestPictures {
    /// A picture in memory; `colour` gives sRGB numbers for a place from the top left. Above 1 is light above white.
    static func image(width: Int, height: Int, colour: (Int, Int) -> SIMD3<Float>) -> CIImage {
        var values = [SIMD4<Float>]()
        values.reserveCapacity(width * height)
        for y in 0..<height { for x in 0..<width { values.append(SIMD4(colour(x, y), 1)) } }
        return CIImage(
            bitmapData: values.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16, size: CGSize(width: width, height: height),
            format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB)!)
    }

    static func cgImage(width: Int, height: Int, colour: (Int, Int) -> SIMD3<Float>) throws -> CGImage {
        let picture = image(width: width, height: height, colour: colour)
        return try XCTUnwrap(CIContext(options: [.cacheIntermediates: false]).createCGImage(
            picture, from: picture.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
    }

    /// A field of texture in soft tones, with enough light and dark for every tool to do something.
    static func texture(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let wave = Float(sin(Double(x) / 23) * cos(Double(y) / 31)), fine: Float = (x / 4 + y / 4) % 2 == 0 ? 0.04 : -0.04
        return SIMD3(0.5 + 0.25 * wave + fine, 0.45 + 0.15 * wave + fine, 0.4 - 0.2 * wave + fine)
    }

    /// Writes a picture as the camera would: `orientation` is the EXIF value, the pixels stay as they are.
    static func file(_ image: CGImage, orientation: Int = 1, type: UTType = .png, _ testCase: XCTestCase) throws -> URL {
        let url = try makeTemporaryDirectory(testCase).appendingPathComponent("photo.\(type.preferredFilenameExtension!)")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.97, kCGImagePropertyOrientation: orientation,
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    static func editingCopy(of original: URL) throws -> EditRenderSource {
        let copy = original.deletingPathExtension().appendingPathExtension("copy")
        try EditingCopy.write(from: original, contentHash: contentHash(of: original), to: copy)
        return try EditRenderSource(editingCopy: copy)
    }

    /// HSV to RGB: a colour of the mixer at the middle of its band.
    static func colour(degrees: Double, saturation: Double = 0.7, value: Double = 0.7) -> SIMD3<Float> {
        func channel(_ shift: Double) -> Float {
            let p = abs((degrees / 360 + shift).truncatingRemainder(dividingBy: 1) * 6 - 3)
            return Float(value * (1 + saturation * (min(max(p - 1, 0), 1) - 1)))
        }
        return SIMD3(channel(1), channel(2.0 / 3), channel(1.0 / 3))
    }
}

extension ColorDifference.Pixels {
    /// The colour at a pixel from the top left.
    subscript(x: Int, y: Int) -> SIMD3<Float> {
        let i = (y * width + x) * 4
        return SIMD3(values[i], values[i + 1], values[i + 2])
    }

    /// The mean colour around a place, 0 to 1 from the top left.
    func mean(at place: CGPoint, radius: Int = 2) -> SIMD3<Float> {
        let cx = Int(place.x * Double(width)), cy = Int(place.y * Double(height))
        var sum = SIMD3<Float>(), count: Float = 0
        for y in max(0, cy - radius)...min(height - 1, cy + radius) {
            for x in max(0, cx - radius)...min(width - 1, cx + radius) { (sum, count) = (sum + self[x, y], count + 1) }
        }
        return sum / count
    }

    func brightness(at place: CGPoint, radius: Int = 2) -> Float { Self.brightness(mean(at: place, radius: radius)) }

    static func brightness(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    /// The largest difference of any number at places where `where` holds.
    func largestDifference(to other: Self, where holds: (CGPoint) -> Bool = { _ in true }) -> Float {
        guard width == other.width, height == other.height else { return .infinity }
        var largest: Float = 0
        for y in 0..<height {
            for x in 0..<width where holds(CGPoint(x: (Double(x) + 0.5) / Double(width), y: (Double(y) + 0.5) / Double(height))) {
                let d = self[x, y] - other[x, y]
                largest = max(largest, d.max(), -d.min())
            }
        }
        return largest
    }

    /// The middle of all that differs from `other`, 0 to 1 from the top left.
    func centreOfChange(from other: Self) -> CGPoint? {
        guard width == other.width, height == other.height else { return nil }
        var sum = SIMD2<Double>(), weight = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let d = self[x, y] - other[x, y], size = Double(abs(d.x) + abs(d.y) + abs(d.z))
                guard size > 0.02 else { continue }
                sum += size * SIMD2(Double(x) + 0.5, Double(y) + 0.5)
                weight += size
            }
        }
        return weight > 0 ? CGPoint(x: sum.x / weight / Double(width), y: sum.y / weight / Double(height)) : nil
    }
}

extension EditRecipe {
    /// A recipe with some values set.
    static func with(_ edit: (inout EditRecipe) -> Void) -> EditRecipe {
        var recipe = EditRecipe()
        edit(&recipe)
        return recipe
    }

    /// A photo with a preset that has only a look.
    static func look(_ edit: (inout PhotoLook) -> Void) -> EditRecipe {
        var values = PresetValues()
        edit(&values.look)
        return with { $0.preset = AppliedPreset(Preset(name: "Test", values: values)) }
    }
}
