import CoreGraphics

/// The left and right edges of the photo, where a click goes to the previous or the next one.
enum PhotoEdge: CaseIterable, Hashable, Sendable {
    case previous, next

    /// The share of the photo area that one edge takes.
    static let share: CGFloat = 0.13
    /// The chevron, and its place from the outer side.
    static let chevron: CGFloat = 30
    static let inset: CGFloat = 4

    /// The edge at `x` in an area of `width`.
    static func at(x: CGFloat, width: CGFloat) -> PhotoEdge? {
        guard x >= 0, x <= width else { return nil }
        if x < width * share { return .previous }
        return x > width * (1 - share) ? .next : nil
    }

    func chevronFrame(in size: CGSize) -> CGRect {
        CGRect(
            x: self == .previous ? Self.inset : size.width - Self.inset - Self.chevron,
            y: (size.height - Self.chevron) / 2, width: Self.chevron, height: Self.chevron)
    }
}

/// The colour of a chevron: it can lie on the window or on any photo.
enum ChevronTone: Equatable, Sendable {
    /// On the window: ink.
    case ink
    case white, black

    /// - Parameters:
    ///   - chevron: its frame in the photo area, y down.
    ///   - photo: where `image` is drawn, in the same space.
    static func over(_ image: CGImage?, photo: CGRect, chevron: CGRect) -> ChevronTone {
        guard let image, photo.width > 0, photo.height > 0, photo.contains(CGPoint(x: chevron.midX, y: chevron.midY)) else {
            return .ink
        }
        let part = chevron.intersection(photo)
        let sx = CGFloat(image.width) / photo.width, sy = CGFloat(image.height) / photo.height
        let pixels = CGRect(
            x: (part.minX - photo.minX) * sx, y: (part.minY - photo.minY) * sy, width: part.width * sx, height: part.height * sy
        ).integral
        guard let crop = image.cropping(to: pixels), let light = meanLight(crop) else { return .ink }
        return light < 0.55 ? .white : .black
    }

    /// 0 (black) to 1 (white).
    static func meanLight(_ image: CGImage) -> Double? {
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? Double(pixels.reduce(0) { $0 + Int($1) }) / Double(side * side * 255) : nil
    }
}
