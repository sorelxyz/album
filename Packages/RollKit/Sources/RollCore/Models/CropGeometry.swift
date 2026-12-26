import CoreGraphics
import Foundation

/// The geometry of a crop: a frame (the photo after its quarter turns, in pixels, origin top left,
/// y down) and the photo inside it: first with its perspective (`PerspectiveFrame`, which fills the frame), then
/// straightened by `angle` degrees (positive turns clockwise, around the frame's centre).
///
/// A crop rectangle is valid when it is inside the frame and inside the straightened photo
/// ("constrain to image", as Lightroom does), so a render never shows empty corners.
public struct CropGeometry: Hashable, Sendable {
    public var frame: CGSize
    public var angle: Double
    /// "Up and down" and "Left and right" (`CropTilt`).
    public var vertical: Double
    public var horizontal: Double

    public init(frame: CGSize, angle: Double, vertical: Double = 0, horizontal: Double = 0) {
        self.frame = frame
        self.angle = angle
        self.vertical = vertical
        self.horizontal = horizontal
    }

    /// Nil without a perspective.
    private var perspective: PerspectiveFrame? {
        guard vertical != 0 || horizontal != 0, frame.width > 0, frame.height > 0 else { return nil }
        return PerspectiveFrame(frame: frame, vertical: vertical, horizontal: horizontal)
    }

    // MARK: Points

    /// Where a point of the turned photo is in the frame. Both are in pixels from the top left.
    public func framePoint(ofPhoto point: CGPoint) -> CGPoint {
        let fromCentre = SIMD2(point.x - centre.x, point.y - centre.y)
        let p = perspective?.map(fromCentre) ?? fromCentre
        let c = cos(radians), s = sin(radians)
        return CGPoint(x: centre.x + c * p.x - s * p.y, y: centre.y + s * p.x + c * p.y)
    }

    /// The point of the turned photo that is at `point` of the frame.
    public func photoPoint(ofFrame point: CGPoint) -> CGPoint {
        let p = local(point)
        let source = perspective?.unmap(SIMD2(p.x, p.y)) ?? SIMD2(p.x, p.y)
        return CGPoint(x: centre.x + source.x, y: centre.y + source.y)
    }

    /// Tolerance of the checks, in pixels: rounding in the maths never makes a rectangle invalid.
    static let tolerance = 1e-6

    private var radians: Double { angle * .pi / 180 }
    private var centre: CGPoint { CGPoint(x: frame.width / 2, y: frame.height / 2) }

    /// `point` in the straightened photo's own axes, relative to its centre.
    private func local(_ point: CGPoint) -> CGPoint {
        let dx = point.x - centre.x, dy = point.y - centre.y
        let c = cos(radians), s = sin(radians)
        return CGPoint(x: c * dx + s * dy, y: -s * dx + c * dy)
    }

    private var slack: Double { Self.tolerance * max(1, frame.width, frame.height) }

    /// True when `point` is on the straightened photo.
    public func photoContains(_ point: CGPoint) -> Bool {
        photoContains(point, perspective: perspective)
    }

    private func photoContains(_ point: CGPoint, perspective: PerspectiveFrame?) -> Bool {
        let p = local(point)
        if let perspective {
            return perspective.sides.allSatisfy { $0.normal.x * p.x + $0.normal.y * p.y <= $0.distance + slack }
        }
        return abs(p.x) <= frame.width / 2 + slack && abs(p.y) <= frame.height / 2 + slack
    }

    /// True when `point` is inside the frame.
    public func frameContains(_ point: CGPoint) -> Bool {
        point.x >= -slack && point.y >= -slack && point.x <= frame.width + slack && point.y <= frame.height + slack
    }

    /// True when the rectangle is inside the frame and on the straightened photo.
    public func contains(_ rect: CGRect) -> Bool {
        guard rect.width.isFinite, rect.height.isFinite, rect.width >= 0, rect.height >= 0 else { return false }
        let perspective = perspective
        return Self.corners(of: rect).allSatisfy { frameContains($0) && photoContains($0, perspective: perspective) }
    }

    static func corners(of rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
    }

    /// `point` moved toward the frame's centre until it is in the frame and on the photo.
    public func clampedCentre(_ point: CGPoint) -> CGPoint {
        guard point.x.isFinite, point.y.isFinite else { return centre }
        let perspective = perspective
        let inside: (CGPoint) -> Bool = { frameContains($0) && photoContains($0, perspective: perspective) }
        if inside(point) { return point }
        var low = 0.0, high = 1.0
        func at(_ t: Double) -> CGPoint {
            CGPoint(x: centre.x + (point.x - centre.x) * t, y: centre.y + (point.y - centre.y) * t)
        }
        for _ in 0..<50 {
            let mid = (low + high) / 2
            if inside(at(mid)) { low = mid } else { high = mid }
        }
        return at(low)
    }

    /// The largest factor (never above `limit`) by which a rectangle with these half extents,
    /// centred at `centre`, fits. `centre` must be valid (see `clampedCentre`).
    func maxScale(centre c: CGPoint, halfWidth a: Double, halfHeight b: Double, limit: Double = .infinity) -> Double {
        var scale = limit
        func bound(_ value: Double, _ extent: Double, _ half: Double) {
            // Keeps `|value + s * extent| <= half`.
            if extent > 1e-12 {
                scale = min(scale, (half - value) / extent)
            } else if extent < -1e-12 {
                scale = min(scale, (half + value) / -extent)
            }
        }
        // The frame.
        for sign in [-1.0, 1.0] {
            bound(c.x - frame.width / 2, sign * a, frame.width / 2)
            bound(c.y - frame.height / 2, sign * b, frame.height / 2)
        }
        // The straightened photo, corner by corner.
        let local = local(c)
        let cs = cos(radians), sn = sin(radians)
        let sides = perspective?.sides
        for sx in [-1.0, 1.0] {
            for sy in [-1.0, 1.0] {
                let dx = sx * a, dy = sy * b
                if let sides {
                    let corner = SIMD2(cs * dx + sn * dy, -sn * dx + cs * dy)
                    for side in sides {
                        let extent = side.normal.x * corner.x + side.normal.y * corner.y
                        guard extent > 1e-12 else { continue }
                        scale = min(scale, (side.distance - side.normal.x * local.x - side.normal.y * local.y) / extent)
                    }
                    continue
                }
                bound(local.x, cs * dx + sn * dy, frame.width / 2)
                bound(local.y, -sn * dx + cs * dy, frame.height / 2)
            }
        }
        return max(0, scale)
    }

    /// The rectangle with the same centre (moved inside when it is not) and the same aspect,
    /// shrunk until it is valid. A valid rectangle comes back unchanged.
    public func constrained(_ rect: CGRect) -> CGRect {
        guard frame.width > 0, frame.height > 0 else { return .zero }
        let standard = rect.standardized
        guard standard.width.isFinite, standard.height.isFinite, standard.width > 0, standard.height > 0 else {
            return largest(ratio: nil, centre: centre)
        }
        if contains(standard) { return standard }
        let c = clampedCentre(CGPoint(x: standard.midX, y: standard.midY))
        let scale = maxScale(centre: c, halfWidth: standard.width / 2, halfHeight: standard.height / 2, limit: 1)
        let width = standard.width * scale, height = standard.height * scale
        return CGRect(x: c.x - width / 2, y: c.y - height / 2, width: width, height: height)
    }

    /// The largest valid rectangle centred at `centre` with `ratio` (width / height, in pixels);
    /// nil keeps the frame's own ratio.
    public func largest(ratio: Double?, centre point: CGPoint) -> CGRect {
        guard frame.width > 0, frame.height > 0 else { return .zero }
        let ratio = ratio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? frame.width / frame.height
        let c = clampedCentre(point)
        let scale = maxScale(centre: c, halfWidth: ratio / 2, halfHeight: 0.5)
        let width = ratio * scale, height = scale
        return CGRect(x: c.x - width / 2, y: c.y - height / 2, width: width, height: height)
    }
}
