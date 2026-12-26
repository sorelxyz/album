import CoreGraphics
import Foundation
import RollCore

/// A handle of the crop frame: four corners and four edges.
enum CropHandle: CaseIterable, Hashable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    /// −1 for a left handle, +1 for a right one, 0 for the top and bottom edges.
    var dx: Double {
        switch self {
        case .topLeft, .left, .bottomLeft: -1
        case .topRight, .right, .bottomRight: 1
        case .top, .bottom: 0
        }
    }

    /// −1 for a top handle, +1 for a bottom one (y is down), 0 for the left and right edges.
    var dy: Double {
        switch self {
        case .topLeft, .top, .topRight: -1
        case .bottomLeft, .bottom, .bottomRight: 1
        case .left, .right: 0
        }
    }

    var isCorner: Bool { dx != 0 && dy != 0 }

    /// The handle's point on `rect`.
    func point(on rect: CGRect) -> CGPoint {
        CGPoint(x: rect.midX + dx * rect.width / 2, y: rect.midY + dy * rect.height / 2)
    }
}

/// What the crop overlay is doing; the grid shows while it is not nil.
enum CropInteraction: Equatable, Sendable {
    case resizing, moving, straightening
}

/// The pure geometry of the crop overlay. Rectangles are in pixels of the turned photo (origin top
/// left, y down), the space of `CropGeometry`, unless a name says "view".
enum CropOverlayGeometry {
    /// The frame (the turned photo) fitted into `bounds`, centred: where the photo view draws it.
    static func fittedRect(frame: CGSize, in bounds: CGRect) -> CGRect {
        guard frame.width > 0, frame.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / frame.width, bounds.height / frame.height)
        let size = CGSize(width: frame.width * scale, height: frame.height * scale)
        return CGRect(
            x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// `rect` (pixels of `frame`) in the view, where the frame is drawn at `fitted`.
    static func viewRect(_ rect: CGRect, frame: CGSize, fitted: CGRect) -> CGRect {
        guard frame.width > 0 else { return .zero }
        let scale = fitted.width / frame.width
        return CGRect(
            x: fitted.minX + rect.minX * scale, y: fitted.minY + rect.minY * scale,
            width: rect.width * scale, height: rect.height * scale)
    }

    /// A view point in pixels of `frame`.
    static func pixelPoint(_ point: CGPoint, frame: CGSize, fitted: CGRect) -> CGPoint {
        guard fitted.width > 0 else { return .zero }
        let scale = frame.width / fitted.width
        return CGPoint(x: (point.x - fitted.minX) * scale, y: (point.y - fitted.minY) * scale)
    }

    /// The handle within `tolerance` view points of `point`; corners win over edges.
    static func handle(at point: CGPoint, cropInView rect: CGRect, tolerance: Double = 10) -> CropHandle? {
        let corners = CropHandle.allCases.filter(\.isCorner)
        let edges = CropHandle.allCases.filter { !$0.isCorner }
        for handle in corners {
            let p = handle.point(on: rect)
            if abs(point.x - p.x) <= tolerance, abs(point.y - p.y) <= tolerance { return handle }
        }
        for handle in edges {
            if handle.dx != 0 {
                let x = handle.point(on: rect).x
                if abs(point.x - x) <= tolerance, point.y > rect.minY, point.y < rect.maxY { return handle }
            } else {
                let y = handle.point(on: rect).y
                if abs(point.y - y) <= tolerance, point.x > rect.minX, point.x < rect.maxX { return handle }
            }
        }
        return nil
    }

    // MARK: Drags

    /// The crop after dragging `handle` to `point`. The opposite corner (or edge) stays put. A
    /// locked `ratio` (width / height in pixels) is kept: a corner follows the longer pull, and an
    /// edge drag grows the other side around its centre. The result is never smaller than
    /// `minSide` and never leaves the frame or the straightened photo: it stops at their border.
    static func resize(
        _ rect: CGRect, handle: CropHandle, to point: CGPoint, ratio: Double?, geometry: CropGeometry,
        minSide: Double
    ) -> CGRect {
        let start = geometry.contains(rect) ? rect : geometry.constrained(rect)
        let target = proposed(start, handle: handle, to: point, ratio: ratio, minSide: minSide)
        if ratio != nil {
            // The proposal keeps the anchor and the ratio, so every step between keeps them too.
            return furthest(from: start, toward: target, geometry: geometry)
        }
        // Free: the two sides stop at the border one by one, so a corner can slide along it.
        var horizontal = start
        horizontal.origin.x = target.minX
        horizontal.size.width = target.width
        let afterX = furthest(from: start, toward: horizontal, geometry: geometry)
        var vertical = afterX
        vertical.origin.y = target.minY
        vertical.size.height = target.height
        return furthest(from: afterX, toward: vertical, geometry: geometry)
    }

    /// The rectangle `handle` asks for, before the border check.
    static func proposed(
        _ rect: CGRect, handle: CropHandle, to point: CGPoint, ratio: Double?, minSide: Double
    ) -> CGRect {
        let ratio = ratio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        if handle.isCorner {
            // The anchor is the opposite corner.
            let anchor = CGPoint(x: rect.midX - handle.dx * rect.width / 2, y: rect.midY - handle.dy * rect.height / 2)
            var width = max(minSide, handle.dx * (point.x - anchor.x))
            var height = max(minSide, handle.dy * (point.y - anchor.y))
            if let ratio {
                width = max(width, height * ratio, minSide * ratio, minSide)
                height = width / ratio
                if height < minSide {
                    height = minSide
                    width = height * ratio
                }
            }
            return CGRect(
                x: handle.dx > 0 ? anchor.x : anchor.x - width,
                y: handle.dy > 0 ? anchor.y : anchor.y - height,
                width: width, height: height)
        }
        if handle.dx != 0 {
            let anchorX = handle.dx > 0 ? rect.minX : rect.maxX
            var width = max(minSide, handle.dx * (point.x - anchorX))
            var height = rect.height
            var y = rect.minY
            if let ratio {
                height = max(minSide, width / ratio)
                width = height * ratio
                y = rect.midY - height / 2
            }
            return CGRect(x: handle.dx > 0 ? anchorX : anchorX - width, y: y, width: width, height: height)
        }
        let anchorY = handle.dy > 0 ? rect.minY : rect.maxY
        var height = max(minSide, handle.dy * (point.y - anchorY))
        var width = rect.width
        var x = rect.minX
        if let ratio {
            width = max(minSide, height * ratio)
            height = width / ratio
            x = rect.midX - width / 2
        }
        return CGRect(x: x, y: handle.dy > 0 ? anchorY : anchorY - height, width: width, height: height)
    }

    /// The crop moved by `delta` pixels, stopping at the border (each axis on its own, so it slides
    /// along an edge).
    static func move(_ rect: CGRect, by delta: CGSize, geometry: CropGeometry) -> CGRect {
        let start = geometry.contains(rect) ? rect : geometry.constrained(rect)
        let afterX = furthest(from: start, toward: start.offsetBy(dx: delta.width, dy: 0), geometry: geometry)
        return furthest(from: afterX, toward: afterX.offsetBy(dx: 0, dy: delta.height), geometry: geometry)
    }

    /// The last valid rectangle on the straight way from `start` (valid) to `target`. The valid
    /// rectangles on that way are one stretch from `start` (the constraints are convex), so a
    /// binary search finds its end.
    static func furthest(from start: CGRect, toward target: CGRect, geometry: CropGeometry) -> CGRect {
        if geometry.contains(target) { return target }
        func at(_ t: Double) -> CGRect {
            let minX = start.minX + (target.minX - start.minX) * t
            let minY = start.minY + (target.minY - start.minY) * t
            let maxX = start.maxX + (target.maxX - start.maxX) * t
            let maxY = start.maxY + (target.maxY - start.maxY) * t
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
        var low = 0.0, high = 1.0
        for _ in 0..<40 {
            let mid = (low + high) / 2
            if geometry.contains(at(mid)) { low = mid } else { high = mid }
        }
        return at(low)
    }

    /// The angle in degrees (positive: clockwise on screen, y down) that turns `from` to `to`
    /// around `centre`, between −180 and 180.
    static func angleDelta(from: CGPoint, to: CGPoint, around centre: CGPoint) -> Double {
        let a = atan2(from.y - centre.y, from.x - centre.x)
        let b = atan2(to.y - centre.y, to.x - centre.x)
        var degrees = (b - a) * 180 / .pi
        while degrees > 180 { degrees -= 360 }
        while degrees <= -180 { degrees += 360 }
        return degrees
    }
}

extension CropAspect {
    /// The aspect menu's text: "Original", "Free", "4 × 5".
    var title: String {
        switch self {
        case .original: "Original"
        case .free: "Free"
        case .ratio(let width, let height): "\(Self.number(width)) × \(Self.number(height))"
        }
    }

    private static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).grouping(.never).locale(Locale(identifier: "en_GB")))
    }
}

/// "+1.5°", "−12.0°", "0.0°".
enum CropFormat {
    static func angle(_ value: Double) -> String {
        let rounded = (value * 10).rounded() / 10
        let text = String(format: "%.1f°", abs(rounded))
        return rounded > 0 ? "+" + text : rounded < 0 ? "−" + text : text
    }
}
