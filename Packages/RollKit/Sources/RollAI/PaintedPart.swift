import Accelerate
import CoreGraphics
import Foundation

/// The painted part: a grey picture of any size that covers the whole photo, white where the photo may change.
struct PaintedPart: @unchecked Sendable {
    private let mask: CGImage
    private let photoSize: CGSize
    /// The box around the white part, in photo pixels.
    let box: CGRect

    /// Nil when nothing is painted.
    init?(_ mask: CGImage, photoWidth: Int, photoHeight: Int) {
        self.mask = mask
        photoSize = CGSize(width: photoWidth, height: photoHeight)
        let photo = CGRect(origin: .zero, size: photoSize)
        let step = max(1, Double(max(photoWidth, photoHeight)) / 1500)
        let width = max(1, Int((Double(photoWidth) / step).rounded(.up))), height = max(1, Int((Double(photoHeight) / step).rounded(.up)))
        guard let plane = Self.plane(mask, photoSize: photoSize, rect: photo, width: width, height: height) else { return nil }
        var left = width, right = -1, top = height, bottom = -1
        for y in 0..<height {
            let row = plane.values[(y * width)..<((y + 1) * width)]
            guard vDSP.maximum(row) >= 0.5 else { continue }
            left = min(left, row.firstIndex { $0 >= 0.5 }! - row.startIndex)
            right = max(right, row.lastIndex { $0 >= 0.5 }! - row.startIndex)
            top = min(top, y)
            bottom = y
        }
        guard right >= left else { return nil }
        let stepX = photoSize.width / Double(width), stepY = photoSize.height / Double(height)
        box = CGRect(
            x: Double(left - 1) * stepX, y: Double(top - 1) * stepY,
            width: Double(right - left + 3) * stepX, height: Double(bottom - top + 3) * stepY
        ).integral.intersection(photo)
    }

    /// The part `rect` of the photo on a grid: 1 where it is painted, 0 elsewhere.
    func plane(of rect: CGRect, width: Int, height: Int) throws -> Plane {
        guard var plane = Self.plane(mask, photoSize: photoSize, rect: rect, width: width, height: height)
        else { throw AIEditError.unreadablePicture }
        // −1 and 1, then 0 and 1.
        plane.values = vDSP.clip(vDSP.threshold(plane.values, to: 0.5, with: .signedConstant(1)), to: 0...1)
        return plane
    }

    private static func plane(_ mask: CGImage, photoSize: CGSize, rect: CGRect, width: Int, height: Int) -> Plane? {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let scaleX = Double(width) / rect.width, scaleY = Double(height) / rect.height
        // Core Graphics counts from the bottom.
        context.draw(mask, in: CGRect(
            x: -rect.minX * scaleX, y: Double(height) - (photoSize.height - rect.minY) * scaleY,
            width: photoSize.width * scaleX, height: photoSize.height * scaleY))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var plane = Plane(width: width, height: height)
        vDSP_vfltu8(bytes, 1, &plane.values, 1, vDSP_Length(width * height))
        return plane * (1 / 255)
    }
}
