import CoreGraphics

/// The part of a picture that the user painted: strokes of a round brush, in the order they were made. A stroke with ⌥
/// takes away.
///
/// The strokes live in the picture and not on the screen: a zoom, another window size and the full-size mask all
/// show the same part.
struct MaskPainting: Equatable, Sendable {
    struct Stroke: Equatable, Sendable {
        /// 0…1 across and down the picture.
        var points: [CGPoint]
        /// The width of the brush, as a part of the picture's width.
        var brush: Double
        var erases: Bool
    }

    /// Width divided by height of the picture.
    let aspect: Double
    private(set) var strokes: [Stroke] = []
    /// Nothing is painted, or all of it was taken away again.
    private(set) var isEmpty = true

    init(aspect: Double) { self.aspect = aspect > 0 ? aspect : 1 }

    var canUndo: Bool { !strokes.isEmpty }

    // MARK: Strokes

    mutating func begin(at point: CGPoint, brush: Double, erases: Bool) {
        strokes.append(Stroke(points: [point], brush: brush, erases: erases))
        // A stroke that paints is there at once; one that takes away is looked at when it ends.
        if !erases { isEmpty = false }
    }

    mutating func move(to point: CGPoint) {
        guard !strokes.isEmpty else { return }
        strokes[strokes.count - 1].points.append(point)
    }

    mutating func end() { look() }

    mutating func undo() {
        guard !strokes.isEmpty else { return }
        strokes.removeLast()
        look()
    }

    mutating func clear() {
        strokes = []
        isEmpty = true
    }

    private mutating func look() {
        isEmpty = !strokes.contains { !$0.erases } || !Self.hasWhite(image(longEdge: 256))
    }

    private static func hasWhite(_ image: CGImage?) -> Bool {
        guard let image, let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return false }
        for y in 0..<image.height {
            for x in 0..<image.width where bytes[y * image.bytesPerRow + x] >= 128 { return true }
        }
        return false
    }

    // MARK: Pictures

    /// The pixels of a mask with this long edge.
    func size(longEdge: Int) -> (width: Int, height: Int) {
        let edge = Double(longEdge)
        return aspect >= 1
            ? (longEdge, max(1, Int((edge / aspect).rounded()))) : (max(1, Int((edge * aspect).rounded())), longEdge)
    }

    /// Grey, white where it is painted: what `AIEditor` takes.
    func image(longEdge: Int) -> CGImage? {
        let (width, height) = size(longEdge: longEdge)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for stroke in strokes {
            context.setStrokeColor(gray: stroke.erases ? 0 : 1, alpha: 1)
            Self.add(stroke, to: context, width: width, height: height)
        }
        return context.makeImage()
    }

    /// Strokes the way of the brush from its point `first` on, in the colour and the mode of the context (y up).
    static func add(_ stroke: Stroke, from first: Int = 0, to context: CGContext, width: Int, height: Int) {
        let points = stroke.points.dropFirst(first).map {
            CGPoint(x: $0.x * Double(width), y: (1 - $0.y) * Double(height))
        }
        guard let start = points.first else { return }
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineWidth(stroke.brush * Double(width))
        context.beginPath()
        context.move(to: start)
        // A click without a move is a dot.
        if points.count == 1 { context.addLine(to: start) }
        for point in points.dropFirst() { context.addLine(to: point) }
        context.strokePath()
    }
}

/// What gets dark over a photo with a painted part: everything else. It draws only what is new of a stroke, so painting
/// stays fast however much is painted.
@MainActor
final class MaskShade {
    private let context: CGContext
    private var drawn: MaskPainting

    /// - Parameter longEdge: sharp enough for a large screen.
    init?(aspect: Double, longEdge: Int = 2048) {
        drawn = MaskPainting(aspect: aspect)
        let (width, height) = drawn.size(longEdge: longEdge)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
        else { return nil }
        self.context = context
        fill()
    }

    var aspect: Double { drawn.aspect }

    private func fill() {
        context.setBlendMode(.copy)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
    }

    /// Alpha 1 where it is dark, 0 in the painted part.
    func image(of painting: MaskPainting) -> CGImage? {
        if painting != drawn {
            let old = drawn.strokes, new = painting.strokes
            var same = zip(old, new).prefix { $0 == $1 }.count
            var first = 0
            if same == old.count - 1, same < new.count, let last = old.last, last.brush == new[same].brush,
               last.erases == new[same].erases, new[same].points.starts(with: last.points) {
                // The last stroke goes on: from its last point.
                first = last.points.count - 1
            } else if same < old.count {
                fill()
                same = 0
            }
            for (index, stroke) in new.enumerated().dropFirst(same) {
                context.setBlendMode(stroke.erases ? .copy : .clear)
                context.setStrokeColor(gray: 0, alpha: 1)
                MaskPainting.add(
                    stroke, from: index == same ? first : 0, to: context, width: context.width, height: context.height)
            }
            drawn = painting
        }
        return context.makeImage()
    }
}
