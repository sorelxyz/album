import CoreGraphics
import Foundation

/// A shape that the image model knows.
struct AspectRatio: Equatable, Sendable {
    let name: String
    let value: Double

    private init(_ width: Double, _ height: Double) {
        name = "\(Int(width)):\(Int(height))"
        value = width / height
    }

    /// All shapes of `google/gemini-nano-banana-3`.
    static let all = [
        AspectRatio(1, 1), AspectRatio(1, 4), AspectRatio(1, 8), AspectRatio(2, 3), AspectRatio(3, 2), AspectRatio(3, 4),
        AspectRatio(4, 1), AspectRatio(4, 3), AspectRatio(4, 5), AspectRatio(5, 4), AspectRatio(8, 1), AspectRatio(9, 16),
        AspectRatio(16, 9), AspectRatio(21, 9),
    ]
}

/// Which part of the photo goes to the model, in which shape and size. All rectangles are in photo pixels from the top
/// left.
struct CropPlan: Equatable, Sendable {
    /// What the model sees. Only when the whole photo is sent and has a shape that the model does not know, this is a
    /// little larger than the photo; the rest is filled with the mirrored edge.
    let sent: CGRect
    /// The part of the photo inside `sent`: nothing outside of it can change.
    let region: CGRect
    let ratio: AspectRatio
    let resolution: AIResolution

    /// The long edge of the picture that is sent, at most this: the model reads no more.
    static let longestSentEdge = 4096.0
    /// A crop is at least this large (or the whole photo): the model must see where it is.
    private static let smallestSide = 1024.0

    /// `painted`: the box around the painted part, nil for a change of the whole photo.
    init(width: Int, height: Int, painted: CGRect?) {
        let photo = CGRect(x: 0, y: 0, width: width, height: height)
        let crop = painted.flatMap { Self.crop(around: $0, in: photo) } ?? Self.whole(photo)
        sent = crop.rect
        ratio = crop.ratio
        region = crop.rect.intersection(photo)
        // The smallest answer that has as many pixels as the crop.
        let edge = max(sent.width, sent.height), shape = crop.ratio.value
        resolution = AIResolution.allCases.first { $0.longEdge(ratio: shape) >= edge * 0.97 } ?? .fourK
    }

    /// The size of the picture that is sent.
    var sentSize: (width: Int, height: Int) {
        let scale = min(1, Self.longestSentEdge / max(sent.width, sent.height))
        return (max(1, Int((sent.width * scale).rounded())), max(1, Int((sent.height * scale).rounded())))
    }

    /// The smallest crop with a known shape that has the painted part and room around it. Nil when it would be most of
    /// the photo.
    private static func crop(around painted: CGRect, in photo: CGRect) -> (rect: CGRect, ratio: AspectRatio)? {
        let room = max(0.5 * max(painted.width, painted.height), 128)
        let wanted = painted.insetBy(dx: -room, dy: -room).intersection(photo)
        let needWidth = max(wanted.width, min(smallestSide, photo.width))
        let needHeight = max(wanted.height, min(smallestSide, photo.height))
        var best: (rect: CGRect, ratio: AspectRatio)?
        for ratio in AspectRatio.all {
            let width = max(needWidth, needHeight * ratio.value).rounded(.up)
            let height = max(needHeight, needWidth / ratio.value).rounded(.up)
            guard width <= photo.width, height <= photo.height else { continue }
            if let best, best.rect.width * best.rect.height <= width * height { continue }
            let x = min(max((wanted.midX - width / 2).rounded(), 0), photo.width - width)
            let y = min(max((wanted.midY - height / 2).rounded(), 0), photo.height - height)
            best = (CGRect(x: x, y: y, width: width, height: height), ratio)
        }
        guard let best, best.rect.width * best.rect.height <= 0.7 * photo.width * photo.height else { return nil }
        return best
    }

    /// The whole photo in the nearest known shape.
    private static func whole(_ photo: CGRect) -> (rect: CGRect, ratio: AspectRatio) {
        let shape = photo.width / photo.height
        let ratio = AspectRatio.all.min { abs(log($0.value / shape)) < abs(log($1.value / shape)) }!
        let width = max(photo.width, (photo.height * ratio.value).rounded())
        let height = max(photo.height, (photo.width / ratio.value).rounded())
        let x = -((width - photo.width) / 2).rounded(.down), y = -((height - photo.height) / 2).rounded(.down)
        return (CGRect(x: x, y: y, width: width, height: height), ratio)
    }
}
