import CoreGraphics
import RollCore

/// What gets dark over a photo: all that is outside of an area. A stroke that is painted now goes on top of it, and only
/// what is new of the stroke is drawn (as `MaskShade` does for the AI), so painting stays fast.
@MainActor
final class AreaShade {
    /// The part of the brush's radius where its edge is soft, as the renderer draws it.
    private static let softPart = 0.35
    private static let steps = 8

    /// Two contexts on the same bytes, 255 is dark: one draws with the blend modes of grey, the other makes the picture
    /// with alpha that a layer needs.
    private let grey: CGContext
    private let alpha: CGContext

    /// - Parameter area: grey, white is in the area; nil: nothing is in it.
    init?(area: CGImage?, size: CGSize) {
        let width = area?.width ?? Int(size.width.rounded()), height = area?.height ?? Int(size.height.rounded())
        guard width > 0, height > 0, let grey = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let alpha = CGContext(
                data: grey.data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: grey.bytesPerRow,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        else { return nil }
        (self.grey, self.alpha) = (grey, alpha)
        let all = CGRect(x: 0, y: 0, width: width, height: height)
        grey.setFillColor(gray: 1, alpha: 1)
        grey.fill(all)
        // The numbers of the area as they are, whatever grey they say they are.
        guard let plain = area.flatMap({ $0.copy(colorSpace: CGColorSpaceCreateDeviceGray()) }) else { return }
        grey.setBlendMode(.difference)
        grey.draw(plain, in: all)
    }

    /// Alpha 1 where it is dark.
    var picture: CGImage? { alpha.makeImage() }

    /// Paints along `points` (0…1 across and down); `brush` is a part of the width.
    func paint(_ points: ArraySlice<CGPoint>, brush: Double, takesAway: Bool) {
        let width = Double(grey.width), height = Double(grey.height)
        let line = points.map { CGPoint(x: $0.x * width, y: (1 - $0.y) * height) }
        guard let start = line.first else { return }
        // Each place keeps the strongest of all that goes over it: a stroke that crosses itself has no seam.
        grey.setBlendMode(takesAway ? .lighten : .darken)
        grey.setLineCap(.round)
        grey.setLineJoin(.round)
        for step in 0..<Self.steps {
            let part = Double(step + 1) / Double(Self.steps), strength = part * part * (3 - 2 * part)
            grey.setStrokeColor(gray: takesAway ? strength : 1 - strength, alpha: 1)
            grey.setLineWidth(brush * width * (1 - Self.softPart * Double(step) / Double(Self.steps - 1)))
            grey.move(to: start)
            // A click without a move is a dot.
            if line.count == 1 { grey.addLine(to: start) }
            for point in line.dropFirst() { grey.addLine(to: point) }
            grey.strokePath()
        }
    }
}
