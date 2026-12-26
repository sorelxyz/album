import Accelerate
import CoreGraphics
import Foundation

/// Pixels in memory: 8 bits for red, green, blue and one unused byte, rows from the top. The merge works on the
/// stored (gamma) values, in the colour space of the photo.
///
/// Only one task writes to a raster, or several threads to different rows, so it can cross threads.
final class Raster: @unchecked Sendable {
    let width: Int
    let height: Int
    let bytes: UnsafeMutablePointer<UInt8>
    var rowBytes: Int { width * 4 }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        bytes = .allocate(capacity: width * height * 4)
        bytes.initialize(repeating: 255, count: width * height * 4)
    }

    deinit { bytes.deallocate() }

    /// The pixels of `image` in `space`. An 8-bit picture that is already in `space` comes in without any change.
    convenience init(_ image: CGImage, space: CGColorSpace) throws {
        self.init(width: image.width, height: image.height)
        guard let context = context(space: space) else { throw AIEditError.unreadablePicture }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// A drawing context on these pixels.
    func context(space: CGColorSpace) -> CGContext? {
        CGContext(
            data: bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }

    /// A picture that shows these pixels without a copy; the raster must not change afterwards.
    func image(space: CGColorSpace) throws -> CGImage {
        let owner = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(
            dataInfo: owner.toOpaque(), data: bytes, size: rowBytes * height,
            releaseData: { info, _, _ in info.map { Unmanaged<Raster>.fromOpaque($0).release() } })
        else {
            owner.release()
            throw AIEditError.unreadablePicture
        }
        guard let image = CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent)
        else { throw AIEditError.unreadablePicture }
        return image
    }

    /// The part `rect` (whole pixels, inside), made smaller or larger to `width` × `height`.
    func scaled(_ rect: CGRect, width: Int, height: Int) -> Raster {
        let result = Raster(width: width, height: height)
        var source = vImage_Buffer(
            data: bytes + Int(rect.minY) * rowBytes + Int(rect.minX) * 4,
            height: vImagePixelCount(rect.height), width: vImagePixelCount(rect.width), rowBytes: rowBytes)
        var target = result.buffer
        vImageScale_ARGB8888(&source, &target, nil, vImage_Flags(kvImageHighQualityResampling | kvImageEdgeExtend))
        return result
    }

    var buffer: vImage_Buffer {
        vImage_Buffer(data: bytes, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
    }

    /// One channel (0 red, 1 green, 2 blue) as numbers from 0 to 255.
    func plane(_ channel: Int) -> Plane {
        var plane = Plane(width: width, height: height)
        plane.values.withUnsafeMutableBufferPointer {
            vDSP_vfltu8(bytes + channel, 4, $0.baseAddress!, 1, vDSP_Length(width * height))
        }
        return plane
    }
}

extension CGColorSpace {
    /// The space the merge works in and the result has: Display P3 for a photo with wide colours, else sRGB.
    static func ofResult(for image: CGImage) -> CGColorSpace {
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let space = image.colorSpace, space.model == .rgb, space.name != CGColorSpace.sRGB, space.isWideGamutRGB
        else { return sRGB }
        return CGColorSpace(name: CGColorSpace.displayP3)!
    }
}

/// Where the photo is in the answer: pixel `u` of the photo is at `u × scale + offset` in the answer. Both count from
/// the edge of the first pixel, so a pixel's centre is at 0.5.
struct Placement: Equatable, Sendable {
    var scaleX: Double
    var offsetX: Double
    var scaleY: Double
    var offsetY: Double

    /// The same placement for a grid whose pixels are `x` × `y` photo pixels large.
    func onGrid(x: Double, y: Double) -> Placement {
        Placement(scaleX: scaleX * x, offsetX: offsetX, scaleY: scaleY * y, offsetY: offsetY)
    }

    /// The part of the photo that the answer shows, in photo pixels.
    func covered(answerWidth: Int, answerHeight: Int) -> CGRect {
        CGRect(
            x: -offsetX / scaleX, y: -offsetY / scaleY,
            width: Double(answerWidth) / scaleX, height: Double(answerHeight) / scaleY)
    }
}

extension Raster {
    /// This picture (the answer) resampled onto the photo's pixels: the `columns` and `rows` of the photo's grid.
    /// Beyond its edges the edge pixels repeat.
    func placed(_ placement: Placement, columns: Range<Int>, rows: Range<Int>) -> Raster {
        let result = Raster(width: columns.count, height: rows.count)
        // The source rows that these rows need, with room for the filter.
        let reach = 6 * max(1, placement.scaleY) + 2
        let first = min(max(0, Int((Double(rows.lowerBound) * placement.scaleY + placement.offsetY - reach).rounded(.down))), height - 1)
        let last = min(max(first + 1, Int((Double(rows.upperBound) * placement.scaleY + placement.offsetY + reach).rounded(.up))), height)
        let middle = Raster(width: columns.count, height: last - first)

        // First sideways. vImage maps a target x to the source at (x − translate) / scale.
        let flags = vImage_Flags(kvImageHighQualityResampling | kvImageEdgeExtend | kvImageDoNotTile)
        var background: [UInt8] = [0, 0, 0, 255]
        let growX = 1 / placement.scaleX
        var source = vImage_Buffer(
            data: bytes + first * rowBytes, height: vImagePixelCount(last - first), width: vImagePixelCount(width), rowBytes: rowBytes)
        var target = middle.buffer
        if let filter = vImageNewResamplingFilter(Float(growX), vImage_Flags(kvImageHighQualityResampling)) {
            let translate = -(Double(columns.lowerBound) + placement.offsetX * growX)
            vImageHorizontalShear_ARGB8888(&source, &target, 0, 0, Float(translate), 0, filter, &background, flags)
            vImageDestroyResamplingFilter(filter)
        }

        // Then up and down. vImage counts from the bottom here: with a target of `h` rows a target y shows the source
        // at h − (h − y − translate) / scale.
        let growY = 1 / placement.scaleY
        source = middle.buffer
        target = result.buffer
        if let filter = vImageNewResamplingFilter(Float(growY), vImage_Flags(kvImageHighQualityResampling)) {
            let start = Double(rows.lowerBound) * placement.scaleY + placement.offsetY - Double(first)
            let translate = start * growY - Double(rows.count) * (growY - 1)
            vImageVerticalShear_ARGB8888(&source, &target, 0, 0, Float(translate), 0, filter, &background, flags)
            vImageDestroyResamplingFilter(filter)
        }
        return result
    }
}
