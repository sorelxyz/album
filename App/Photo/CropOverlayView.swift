import AppKit
import RollCore

/// The crop overlay of the photo view in crop mode, over the whole turned photo (as
/// `PhotoImageView` fits it): the outside dimmed, the crop frame with corner and edge handles, and
/// the thirds lines while something moves (with a finer grid while straightening), or while the grid icon keeps them.
///
/// - Drag a handle: resize (a locked aspect stays locked).
/// - Drag inside the frame: move the crop over the photo.
/// - Drag outside the frame: straighten.
/// - Double-click inside the frame: Done.
///
/// It never takes the keys: the photo view keeps them (R, Return, Esc).
final class CropOverlayView: NSView {
    /// What the overlay draws.
    struct Content: Equatable {
        var crop: EditRecipe.Crop
        var sourceSize: CGSize
        var interaction: CropInteraction?
        /// The grid icon keeps the thirds lines.
        var keepsThirds = false
    }

    var content: Content? {
        didSet {
            guard content != oldValue else { return }
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }

    weak var model: EditPanelModel?
    /// A double-click inside the frame.
    var onDone: (() -> Void)?

    private enum Drag {
        case resize(CropHandle, start: CGRect)
        case move(start: CGRect, from: CGPoint)
        case rotate(startAngle: Double, from: CGPoint, centre: CGPoint)
    }

    private var drag: Drag?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isHidden || content == nil ? nil : super.hitTest(point)
    }

    // MARK: Geometry

    private var frameSize: CGSize {
        guard let content else { return .zero }
        return content.crop.turnedSize(sourceSize: content.sourceSize)
    }

    private var fitted: CGRect {
        CropOverlayGeometry.fittedRect(frame: frameSize, in: bounds)
    }

    /// The crop in pixels of the turned photo, constrained (what the render keeps).
    private var cropPixels: CGRect {
        guard let content else { return .zero }
        return content.crop.pixelRect(sourceSize: content.sourceSize)
    }

    private var cropInView: CGRect {
        CropOverlayGeometry.viewRect(cropPixels, frame: frameSize, fitted: fitted)
    }

    /// The smallest crop side: 32 view points, in pixels of the turned photo.
    private var minSide: Double {
        let fitted = fitted
        guard fitted.width > 0 else { return 1 }
        return 32 * frameSize.width / fitted.width
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let content, let context = NSGraphicsContext.current?.cgContext else { return }
        let fitted = fitted
        let crop = cropInView
        guard !fitted.isEmpty, !crop.isEmpty else { return }

        // The outside, dimmed.
        context.saveGState()
        context.addRect(fitted)
        context.addRect(crop)
        context.setFillColor(NSColor.black.withAlphaComponent(0.6).cgColor)
        context.fillPath(using: .evenOdd)
        context.restoreGState()

        if content.interaction != nil || content.keepsThirds {
            ThirdsLines.draw(
                in: crop, isMoving: content.interaction != nil, isFine: content.interaction == .straightening, context: context)
        }

        // The frame: a dark hairline under a white one, so it shows on light photos too.
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        context.setLineWidth(3)
        context.stroke(crop.insetBy(dx: -0.5, dy: -0.5))
        context.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
        context.setLineWidth(1)
        context.stroke(crop.insetBy(dx: -0.5, dy: -0.5))

        drawHandles(on: crop, context: context)
    }

    /// L-shaped corners and short bars at the middle of each edge, white with a soft dark edge.
    private func drawHandles(on rect: CGRect, context: CGContext) {
        let length = min(18, rect.width / 3, rect.height / 3)
        let path = CGMutablePath()
        for handle in CropHandle.allCases {
            let p = handle.point(on: rect)
            if handle.isCorner {
                path.move(to: CGPoint(x: p.x, y: p.y - handle.dy * length))
                path.addLine(to: p)
                path.addLine(to: CGPoint(x: p.x - handle.dx * length, y: p.y))
            } else if handle.dx != 0 {
                path.move(to: CGPoint(x: p.x, y: p.y - length / 2))
                path.addLine(to: CGPoint(x: p.x, y: p.y + length / 2))
            } else {
                path.move(to: CGPoint(x: p.x - length / 2, y: p.y))
                path.addLine(to: CGPoint(x: p.x + length / 2, y: p.y))
            }
        }
        context.saveGState()
        context.setLineCap(.square)
        context.setLineJoin(.miter)
        context.addPath(path)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.35).cgColor)
        context.setLineWidth(5)
        context.strokePath()
        context.addPath(path)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(3)
        context.strokePath()
        context.restoreGState()
    }

    // MARK: Cursors

    override func resetCursorRects() {
        guard content != nil else { return }
        let crop = cropInView
        guard !crop.isEmpty else { return }
        let size = 20.0
        addCursorRect(crop.insetBy(dx: size / 2, dy: size / 2), cursor: .openHand)
        for handle in CropHandle.allCases {
            let p = handle.point(on: crop)
            let rect: CGRect
            if handle.isCorner {
                rect = CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
            } else if handle.dx != 0 {
                rect = CGRect(x: p.x - size / 2, y: crop.minY + size / 2, width: size, height: max(0, crop.height - size))
            } else {
                rect = CGRect(x: crop.minX + size / 2, y: p.y - size / 2, width: max(0, crop.width - size), height: size)
            }
            addCursorRect(rect, cursor: NSCursor.frameResize(position: Self.position(handle), directions: .all))
        }
    }

    private static func position(_ handle: CropHandle) -> NSCursor.FrameResizePosition {
        switch handle {
        case .topLeft: .topLeft
        case .top: .top
        case .topRight: .topRight
        case .right: .right
        case .bottomRight: .bottomRight
        case .bottom: .bottom
        case .bottomLeft: .bottomLeft
        case .left: .left
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard let model, let content else { return }
        let point = convert(event.locationInWindow, from: nil)
        let crop = cropInView
        if event.clickCount == 2, crop.contains(point) {
            onDone?()
            return
        }
        if let handle = CropOverlayGeometry.handle(at: point, cropInView: crop) {
            drag = .resize(handle, start: cropPixels)
            model.beginCropInteraction(.resizing)
        } else if crop.contains(point) {
            drag = .move(start: cropPixels, from: point)
            model.beginCropInteraction(.moving)
            NSCursor.closedHand.push()
        } else {
            drag = .rotate(startAngle: content.crop.angle, from: point, centre: CGPoint(x: crop.midX, y: crop.midY))
            model.beginCropInteraction(.straightening)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let model, let content, let drag else { return }
        let point = convert(event.locationInWindow, from: nil)
        let frame = frameSize
        let geometry = content.crop.geometry(sourceSize: content.sourceSize)
        switch drag {
        case .resize(let handle, let start):
            let target = CropOverlayGeometry.pixelPoint(point, frame: frame, fitted: fitted)
            let rect = CropOverlayGeometry.resize(
                start, handle: handle, to: target, ratio: content.crop.pixelRatio(sourceSize: content.sourceSize),
                geometry: geometry, minSide: minSide)
            model.setCropPixelRect(rect)
        case .move(let start, let from):
            let scale = fitted.width > 0 ? frame.width / fitted.width : 1
            let delta = CGSize(width: (point.x - from.x) * scale, height: (point.y - from.y) * scale)
            model.setCropPixelRect(CropOverlayGeometry.move(start, by: delta, geometry: geometry))
        case .rotate(let startAngle, let from, let centre):
            let delta = CropOverlayGeometry.angleDelta(from: from, to: point, around: centre)
            let angle = min(max(startAngle + delta, EditRecipe.angleRange.lowerBound), EditRecipe.angleRange.upperBound)
            // Steps of 0.1°, like the slider.
            model.straighten(to: (angle * 10).rounded() / 10)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if case .move = drag { NSCursor.pop() }
        drag = nil
        model?.endCropInteraction()
    }
}
