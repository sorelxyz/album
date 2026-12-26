import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import XCTest

@testable import RollAI

enum Fixtures {
    static let rw2 = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/P1055415.RW2")

    /// The RW2 fixture as the app renders it, 8 bits. `scale` 1 is 24 megapixels.
    static func photo(scale: Float, space: CGColorSpace = .p3) throws -> CGImage {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: rw2.path), "Fixture is absent; run scripts/fetch-fixtures.sh")
        let filter = try XCTUnwrap(CIRAWFilter(imageURL: rw2))
        filter.scaleFactor = scale
        let image = try XCTUnwrap(filter.outputImage)
        // Whole pixels: the RAW decoder can return a fraction.
        let rect = image.extent.insetBy(dx: 1, dy: 1).integral
        return try XCTUnwrap(CIContext().createCGImage(image, from: rect, format: .RGBA8, colorSpace: space))
    }
}

extension CGColorSpace {
    static var srgb: CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB)! }
    static var p3: CGColorSpace { CGColorSpace(name: CGColorSpace.displayP3)! }
}

/// A picture drawn with Core Graphics; `body` draws with the origin at the top left.
func draw(_ width: Int, _ height: Int, space: CGColorSpace = .srgb, _ body: (CGContext) -> Void) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    body(context)
    return context.makeImage()!
}

/// Draws `image` the right way up in a context of `draw`.
func place(_ image: CGImage, in rect: CGRect, _ context: CGContext) {
    context.saveGState()
    context.translateBy(x: rect.minX, y: rect.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(image, in: CGRect(origin: .zero, size: rect.size))
    context.restoreGState()
}

func colour(_ red: Double, _ green: Double, _ blue: Double) -> CGColor {
    CGColor(colorSpace: .srgb, components: [red, green, blue, 1])!
}

/// The same numbers on every run.
struct Dice: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

/// A photo-like picture: a sky that gets lighter, a field with many small leaves, a wall with windows, and grain.
func scenery(_ width: Int, _ height: Int, space: CGColorSpace = .srgb, houseShift: Double = 0) -> CGImage {
    let picture = draw(width, height, space: space) { context in
        let w = Double(width), h = Double(height)
        let sky = CGGradient(
            colorsSpace: .srgb, colors: [colour(0.35, 0.5, 0.75), colour(0.75, 0.82, 0.88)] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: h * 0.5), options: .drawsAfterEndLocation)
        context.setFillColor(colour(0.3, 0.4, 0.2))
        context.fill(CGRect(x: 0, y: h * 0.5, width: w, height: h * 0.5))
        var dice = Dice(7)
        for _ in 0..<(width * height / 220) {
            let x = Double.random(in: 0..<w, using: &dice), y = Double.random(in: (h * 0.5)..<h, using: &dice)
            let shade = Double.random(in: 0.12...0.62, using: &dice)
            context.setFillColor(colour(shade * 0.85, shade, shade * 0.45))
            context.fill(CGRect(
                x: x, y: y, width: Double.random(in: 2...9, using: &dice), height: Double.random(in: 2...9, using: &dice)))
        }
        let x = w * 0.62 + houseShift
        context.setFillColor(colour(0.72, 0.62, 0.55))
        context.fill(CGRect(x: x, y: h * 0.2, width: w * 0.25, height: h * 0.4))
        context.setFillColor(colour(0.15, 0.17, 0.2))
        for column in 0..<3 {
            for row in 0..<2 {
                context.fill(CGRect(
                    x: x + w * (0.025 + 0.075 * Double(column)), y: h * (0.25 + 0.16 * Double(row)), width: w * 0.045, height: h * 0.09))
            }
        }
    }
    let raster = Bytes(picture)
    var dice = Dice(3)
    var bytes = raster.bytes
    for index in stride(from: 0, to: bytes.count, by: 4) {
        let grain = Int(truncatingIfNeeded: dice.next() % 7) - 3
        for channel in 0..<3 { bytes[index + channel] = UInt8(min(max(Int(bytes[index + channel]) + grain, 0), 255)) }
    }
    return Bytes(width: width, height: height, bytes: bytes).image(space)
}

/// The raw pixels of a picture: four bytes for each pixel, rows from the top, as they are in the picture. Nothing is
/// converted, so a difference of one step shows.
struct Bytes {
    let width: Int
    let height: Int
    var bytes: [UInt8]

    init(width: Int, height: Int, bytes: [UInt8]) {
        (self.width, self.height, self.bytes) = (width, height, bytes)
    }

    init(_ image: CGImage) {
        precondition(image.bitsPerPixel == 32 && image.bitsPerComponent == 8 && image.byteOrderInfo != .order32Little)
        width = image.width
        height = image.height
        let data = image.dataProvider!.data! as Data
        if image.bytesPerRow == width * 4 {
            bytes = [UInt8](data.prefix(width * height * 4))
        } else {
            bytes = []
            for row in 0..<height { bytes += data[(row * image.bytesPerRow)..<(row * image.bytesPerRow + width * 4)] }
        }
    }

    func image(_ space: CGColorSpace) -> CGImage {
        CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }

    /// Red, green and blue at one place.
    subscript(x: Int, y: Int) -> [Int] { (0..<3).map { Int(bytes[(y * width + x) * 4 + $0]) } }

    /// The largest difference of a channel between the two pictures in the places where `include` is true, the average
    /// and the share of places without any difference.
    func difference(to other: Bytes, where include: (Int, Int) -> Bool = { _, _ in true }) -> (most: Int, mean: Double, same: Double) {
        var most = 0, sum = 0, same = 0, count = 0
        bytes.withUnsafeBufferPointer { a in
            other.bytes.withUnsafeBufferPointer { b in
                for y in 0..<height {
                    for x in 0..<width where include(x, y) {
                        let index = (y * width + x) * 4
                        var here = 0
                        for channel in 0..<3 { here = max(here, abs(Int(a[index + channel]) - Int(b[index + channel]))) }
                        most = max(most, here)
                        sum += here
                        same += here == 0 ? 1 : 0
                        count += 1
                    }
                }
            }
        }
        return (most, Double(sum) / Double(max(1, count)), Double(same) / Double(max(1, count)))
    }
}

/// How the fine lines of `picture` compare with those of `ideal` inside `rect`: strength 1 and match 1 are the same.
func detail(_ picture: CGImage, against ideal: CGImage, in rect: CGRect, finerThan sigma: Double = 1.5) throws -> (strength: Double, match: Double) {
    func fine(_ image: CGImage) throws -> Plane {
        let raster = try Raster(try XCTUnwrap(image.cropping(to: rect)), space: CGColorSpace.ofResult(for: image))
        let luma = Plane.luma((0..<3).map(raster.plane))
        return luma - luma.blurred(sigma)
    }
    let a = try fine(picture), b = try fine(ideal)
    let powerA = Double(a.squared.sum), powerB = Double(b.squared.sum)
    return ((powerA / powerB).squareRoot(), Double((a * b).sum) / (powerA * powerB).squareRoot())
}

// MARK: - Image models

/// The usual faults of an image model: an answer in its own size, moved, larger, in other colours and softer.
struct Faults: Sendable {
    /// In pixels of the answer.
    var move = CGVector(dx: 3, dy: -2)
    var zoom = 1.004
    var contrast = 1.04
    var brightness = -4.0
    var blue = 3.0
    var blur = 0.6
    var size: CGSize?

    static let none = Faults(move: .zero, zoom: 1, contrast: 1, brightness: 0, blue: 0, blur: 0)
}

/// Answers with a picture that the test makes from the pictures it gets. It remembers what it was asked.
final class ScriptedModel: AIImageModel, @unchecked Sendable {
    struct Call { var prompt: String; var images: [Data]; var aspectRatio: String; var resolution: AIResolution }

    private let lock = NSLock()
    private var all: [Call] = []
    private let answer: @Sendable (Call) throws -> Data
    var calls: [Call] { lock.withLock { all } }

    init(_ answer: @escaping @Sendable (Call) throws -> Data) { self.answer = answer }

    func edit(prompt: String, images: [Data], aspectRatio: String, resolution: AIResolution) async throws -> Data {
        let call = Call(prompt: prompt, images: images, aspectRatio: aspectRatio, resolution: resolution)
        lock.withLock { all.append(call) }
        return try answer(call)
    }

    /// A model that makes exactly `ideal` of the whole photo, with its usual faults. It gets the crop of `plan`.
    static func knowing(_ ideal: CGImage, plan: CropPlan, faults: Faults) -> ScriptedModel {
        ScriptedModel { call in
            let sent = plan.sent
            let crop = draw(Int(sent.width), Int(sent.height), space: ideal.colorSpace!) { context in
                place(ideal, in: CGRect(x: -sent.minX, y: -sent.minY, width: CGFloat(ideal.width), height: CGFloat(ideal.height)), context)
            }
            let size = faults.size ?? realSize(call.aspectRatio, call.resolution)
            return try file(faulty(crop, faults, size: size))
        }
    }

    /// The sizes of the real model: about a megapixel for 1K, sides that divide by 16.
    static func realSize(_ ratio: String, _ resolution: AIResolution) -> CGSize {
        let parts = ratio.split(separator: ":").compactMap { Double($0) }, shape = (parts[0] / parts[1]).squareRoot()
        func side(_ value: Double) -> Double { (value * 1.01 / 16).rounded() * 16 }
        return CGSize(width: side(resolution.side * shape), height: side(resolution.side / shape))
    }

    static func file(_ image: CGImage) throws -> Data { try AIEditor.file(image, type: .jpeg, quality: 0.92) }

    static func picture(_ data: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private static func faulty(_ image: CGImage, _ faults: Faults, size: CGSize) -> CGImage {
        let scaleX = size.width / CGFloat(image.width), scaleY = size.height / CGFloat(image.height)
        var picture = CIImage(cgImage: image, options: [.colorSpace: NSNull()]).clampedToExtent()
        func blur(_ radius: Double) {
            guard radius > 0 else { return }
            let filter = CIFilter.gaussianBlur()
            filter.inputImage = picture
            filter.radius = Float(radius)
            picture = filter.outputImage!
        }
        if min(scaleX, scaleY) < 1 { blur(0.4 / min(scaleX, scaleY)) }
        picture = picture.transformed(by: CGAffineTransform(scaleX: scaleX * faults.zoom, y: scaleY * faults.zoom))
        // The zoom keeps the middle; Core Image counts from the bottom.
        picture = picture.transformed(by: CGAffineTransform(
            translationX: faults.move.dx - size.width * (faults.zoom - 1) / 2,
            y: -faults.move.dy - size.height * (faults.zoom - 1) / 2))
        blur(faults.blur)
        let colours = CIFilter.colorMatrix()
        colours.inputImage = picture
        colours.rVector = CIVector(x: faults.contrast, y: 0, z: 0, w: 0)
        colours.gVector = CIVector(x: 0, y: faults.contrast, z: 0, w: 0)
        colours.bVector = CIVector(x: 0, y: 0, z: faults.contrast, w: 0)
        colours.biasVector = CIVector(
            x: faults.brightness / 255, y: faults.brightness / 255, z: (faults.brightness + faults.blue) / 255, w: 0)
        let width = Int(size.width), height = Int(size.height)
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()]).render(
            colours.outputImage!, toBitmap: &bytes, rowBytes: width * 4, bounds: CGRect(origin: .zero, size: size), format: .RGBX8,
            colorSpace: nil)
        return Bytes(width: width, height: height, bytes: bytes).image(.srgb)
    }
}

/// Runs an edit with a model that knows the right answer.
func edit(_ photo: CGImage, mask: CGImage? = nil, ideal: CGImage, faults: Faults = Faults()) async throws -> CGImage {
    let painted = mask.flatMap { PaintedPart($0, photoWidth: photo.width, photoHeight: photo.height) }
    let plan = CropPlan(width: photo.width, height: photo.height, painted: painted?.box)
    let model = ScriptedModel.knowing(ideal, plan: plan, faults: faults)
    return try await AIEditor(model: model).run(AIEditRequest(image: photo, mask: mask, instruction: "Change it"))
}
