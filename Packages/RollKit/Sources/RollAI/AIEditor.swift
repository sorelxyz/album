import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Makes one AI edit: sends what the image model has to see, and puts its answer into the photo (see `Merge`).
public struct AIEditor: Sendable {
    /// An answer with more pixels than this is not a picture that was asked for.
    private static let mostPixels = 120_000_000
    /// A photo needs at least this many pixels on each side.
    private static let smallestSide = 32

    private let model: any AIImageModel

    public init(model: any AIImageModel) {
        self.model = model
    }

    /// The photo with the change: the same size, 8 bits, in sRGB or Display P3 like the photo. It never runs on the
    /// main actor. Cancelling the task stops it, also while it waits for the model. Throws `AIEditError` only.
    @concurrent
    public func run(_ request: AIEditRequest) async throws -> CGImage {
        do {
            let image = request.image
            guard image.width >= Self.smallestSide, image.height >= Self.smallestSide else { throw AIEditError.unreadablePicture }
            let painted = request.mask.flatMap { PaintedPart($0, photoWidth: image.width, photoHeight: image.height) }
            let plan = CropPlan(width: image.width, height: image.height, painted: painted?.box)
            let pictures = try autoreleasepool { try Self.pictures(of: image, painted: painted, plan: plan) }
            try Task.checkCancellation()

            let data = try await model.edit(
                prompt: AIPrompt.text(instruction: request.instruction, hasMask: painted != nil), images: pictures,
                aspectRatio: plan.ratio.name, resolution: plan.resolution)
            try Task.checkCancellation()

            return try autoreleasepool {
                try Merge(plan: plan, painted: painted).run(photo: image, answer: Self.answer(data))
            }
        } catch let error as AIEditError {
            throw error
        } catch is CancellationError {
            throw AIEditError.cancelled
        } catch {
            throw OpenRouterService.error(for: error)
        }
    }

    // MARK: - What is sent

    /// The crop as JPEG and, with a painted part, a map of it as PNG. Both are new files with pixels only: no date, no
    /// place, no camera.
    static func pictures(of image: CGImage, painted: PaintedPart?, plan: CropPlan) throws -> [Data] {
        let size = plan.sentSize
        let space = CGColorSpace.ofResult(for: image)
        let raster = Raster(width: size.width, height: size.height)
        guard let context = raster.context(space: space) else { throw AIEditError.unreadablePicture }
        context.interpolationQuality = .high
        // Photo pixels from the top left.
        context.translateBy(x: 0, y: Double(size.height))
        context.scaleBy(x: Double(size.width) / plan.sent.width, y: -Double(size.height) / plan.sent.height)
        context.translateBy(x: -plan.sent.minX, y: -plan.sent.minY)
        let width = Double(image.width), height = Double(image.height)
        // Beyond the photo comes its mirror picture.
        let columns = plan.sent.width > width ? [-1, 1, 0] : [0], rows = plan.sent.height > height ? [-1, 1, 0] : [0]
        for row in rows {
            for column in columns {
                context.saveGState()
                context.translateBy(x: Double(column) * width, y: Double(row) * height)
                if column != 0 {
                    context.translateBy(x: width, y: 0)
                    context.scaleBy(x: -1, y: 1)
                }
                // Core Graphics draws upwards.
                if row == 0 {
                    context.translateBy(x: 0, y: height)
                    context.scaleBy(x: 1, y: -1)
                }
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                context.restoreGState()
            }
        }
        // The model reads the numbers and knows sRGB only. A Display P3 photo goes there and comes back with its own
        // numbers, so none of its colours is cut off on the way.
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        var pictures = [try file(raster.image(space: sRGB), type: .jpeg, quality: 0.95)]

        if let painted {
            let scale = min(1, 1024 / Double(max(size.width, size.height)))
            let width = max(1, Int((Double(size.width) * scale).rounded())), height = max(1, Int((Double(size.height) * scale).rounded()))
            let part = try painted.plane(of: plan.sent, width: width, height: height)
            var bytes = part.values.map { $0 > 0 ? UInt8(255) : 0 }
            let map = bytes.withUnsafeMutableBytes { bytes in
                CGContext(
                    data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage()
            }
            guard let map else { throw AIEditError.unreadablePicture }
            pictures.append(try file(map, type: .png, quality: 1))
        }
        return pictures
    }

    static func file(_ image: CGImage, type: UTType, quality: Double, properties: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { throw AIEditError.unreadablePicture }
        var properties = properties
        properties[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw AIEditError.unreadablePicture }
        return data as Data
    }

    // MARK: - What comes back

    /// The pixels of the answer, as the same kind of numbers as those that were sent.
    static func answer(_ data: Data) throws -> Raster {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              image.width >= 16, image.height >= 16, image.width * image.height <= mostPixels
        else { throw AIEditError.noPictureInAnswer }
        return try Raster(image, space: CGColorSpace(name: CGColorSpace.sRGB)!)
    }
}
