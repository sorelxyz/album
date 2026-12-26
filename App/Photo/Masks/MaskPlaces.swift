import CoreGraphics
import Foundation
import RollCore

/// Where the photo is on the canvas: from a point there to a place in the photo, and back. A mask keeps places in the whole,
/// upright photo; the canvas shows it cropped, turned and zoomed.
struct MaskPlaces: Equatable {
    /// Where the photo is drawn, in points of the canvas (y down). It can be larger than the canvas.
    var photo: CGRect
    /// The crop that the photo is shown with.
    var crop: EditRecipe.Crop
    var sourceSize: CGSize

    /// The long edge of the whole photo, in points of the canvas: the unit of a brush and of a radius.
    var longEdge: Double {
        let shown = crop.pixelRect(sourceSize: sourceSize).width
        return shown > 0 ? max(sourceSize.width, sourceSize.height) * photo.width / shown : 0
    }

    /// 0…1 across and down the photo as it is shown.
    func shown(ofPhoto place: CGPoint) -> CGPoint { crop.shownPlace(ofPhoto: place, sourceSize: sourceSize) }

    func place(at point: CGPoint) -> CGPoint {
        crop.photoPlace(
            ofShown: CGPoint(x: (point.x - photo.minX) / photo.width, y: (point.y - photo.minY) / photo.height),
            sourceSize: sourceSize)
    }

    func point(of place: CGPoint) -> CGPoint {
        let shown = shown(ofPhoto: place)
        return CGPoint(x: photo.minX + shown.x * photo.width, y: photo.minY + shown.y * photo.height)
    }

    // MARK: Distances

    /// From one place to another, as parts of the photo's long edge.
    func way(from start: CGPoint, to end: CGPoint) -> CGVector {
        let long = max(sourceSize.width, sourceSize.height)
        return CGVector(dx: (end.x - start.x) * sourceSize.width / long, dy: (end.y - start.y) * sourceSize.height / long)
    }

    func place(_ start: CGPoint, going way: CGVector) -> CGPoint {
        let long = max(sourceSize.width, sourceSize.height)
        return CGPoint(x: start.x + way.dx * long / sourceSize.width, y: start.y + way.dy * long / sourceSize.height)
    }
}

extension CGVector {
    var length: Double { hypot(dx, dy) }
}

/// What the user can take hold of: the ends of a line and the line itself, the middle of an ellipse and its four sides.
enum MaskHandle: Equatable {
    case from, to, line, centre
    /// 0 is the right side of an ellipse that is not turned; then clockwise.
    case side(Int)
}

extension MaskPlaces {
    /// The dots of a gradient, on the canvas; nothing for a picture and a stroke.
    func handles(of shape: EditMask.Shape) -> [(handle: MaskHandle, point: CGPoint)] {
        switch shape {
        case .picture, .brush: []
        case .linear(let edge): [(.from, point(of: edge.from)), (.to, point(of: edge.to))]
        case .radial(let edge):
            [(.centre, point(of: edge.centre))] + (0..<4).map { (.side($0), point(on: edge, at: Double($0) * 90)) }
        }
    }

    /// The line of a gradient, or the edge of its ellipse.
    func outline(of shape: EditMask.Shape) -> [CGPoint] {
        switch shape {
        case .picture, .brush: []
        case .linear(let edge): [point(of: edge.from), point(of: edge.to)]
        case .radial(let edge): (0...72).map { point(on: edge, at: Double($0) * 5) }
        }
    }

    /// `degrees` clockwise from the right side of the ellipse.
    private func point(on edge: RadialEdge, at degrees: Double) -> CGPoint {
        let around = degrees * .pi / 180, turn = edge.angle * .pi / 180
        let x = cos(around) * edge.radiusX, y = sin(around) * edge.radiusY
        return point(of: place(
            edge.centre, going: CGVector(dx: x * cos(turn) - y * sin(turn), dy: x * sin(turn) + y * cos(turn))))
    }

    /// The gradient after its handle went from one place to another.
    func moved(_ shape: EditMask.Shape, _ handle: MaskHandle, from start: CGPoint, to end: CGPoint) -> EditMask.Shape {
        func moved(_ place: CGPoint) -> CGPoint { CGPoint(x: place.x + end.x - start.x, y: place.y + end.y - start.y) }
        switch (shape, handle) {
        case (.linear(var edge), _):
            if handle != .to { edge.from = moved(edge.from) }
            if handle != .from { edge.to = moved(edge.to) }
            return .linear(edge)
        case (.radial(var edge), .side(let side)):
            let way = way(from: edge.centre, to: end)
            let radius = max(way.length, Self.smallestRadius)
            if side.isMultiple(of: 2) { edge.radiusX = radius } else { edge.radiusY = radius }
            let angle = atan2(way.dy, way.dx) * 180 / .pi - Double(side) * 90
            // The user wants another width much more often than a small turn.
            if abs((angle - edge.angle).remainder(dividingBy: 360)) > Self.turnSlop { edge.angle = angle.remainder(dividingBy: 360) }
            return .radial(edge)
        case (.radial(var edge), _):
            edge.centre = moved(edge.centre)
            return .radial(edge)
        default: return shape
        }
    }

    private static let smallestRadius = 0.005
    private static let turnSlop = 6.0
}
