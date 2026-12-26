import AppKit
import RollCore

/// What lies over the photo while it is edited, outside crop mode: the thirds lines while something moves (or while the
/// grid icon keeps them), the lines that the user draws, and the tag "Original" while the photo shows without its edits.
///
/// It takes the mouse only while the user draws lines. The library's photo view and the importer both have one.
final class PhotoMarksView: NSView {
    struct Content: Equatable {
        /// Where the photo is drawn, in this view (y down).
        var photo: CGRect
        var showsThirds = false
        /// The finer grid while a Crop slider moves.
        var showsFineGrid = false
        var showsOriginalTag = false
        /// The lines, in this view.
        var lines: [Line] = []
        var isDrawing = false

        struct Line: Equatable {
            var start: CGPoint
            var end: CGPoint
        }

        var isEmpty: Bool { !showsThirds && !showsOriginalTag && !isDrawing }
    }

    static let tag = "Original"
    /// From the top left corner of the photo to the tag.
    static let tagInset: CGFloat = 14
    /// How near the pointer takes the end of a line.
    static let reach: CGFloat = 14

    private(set) var content = Content(photo: .zero)
    private weak var model: EditPanelModel?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// - Parameters:
    ///   - photo: where the photo is drawn (y down).
    ///   - isEditing: the edit list is open: only there the grid icon keeps the lines on.
    func show(_ model: EditPanelModel?, photo: CGRect, isEditing: Bool) {
        self.model = model
        var next = Content(photo: photo)
        if let model, !model.isCropping, !photo.isEmpty {
            let moves = model.cropInteraction != nil
            next.showsOriginalTag = model.showsBefore && model.recipe != EditRecipe()
            next.showsThirds = !model.showsBefore && (moves || (model.keepsThirds && isEditing))
            next.showsFineGrid = moves
            if let lines = model.drawnLines, let geometry = model.lineGeometry, let size = model.sourceSize {
                next.isDrawing = true
                let crop = model.recipe.crop.pixelRect(sourceSize: size)
                next.lines = lines.lines.map {
                    Content.Line(
                        start: Self.viewPoint(geometry.framePoint(ofPhoto: $0.start), crop: crop, photo: photo),
                        end: Self.viewPoint(geometry.framePoint(ofPhoto: $0.end), crop: crop, photo: photo))
                }
            }
        }
        guard next != content else { return }
        let drawingChanged = next.isDrawing != content.isDrawing || next.photo != content.photo
        content = next
        isHidden = next.isEmpty
        needsDisplay = true
        if drawingChanged { window?.invalidateCursorRects(for: self) }
    }

    /// A point of the crop frame, in pixels, on the photo in this view: the photo shows the part `crop` of the frame.
    static func viewPoint(_ point: CGPoint, crop: CGRect, photo: CGRect) -> CGPoint {
        guard crop.width > 0, crop.height > 0 else { return .zero }
        return CGPoint(
            x: photo.minX + (point.x - crop.minX) / crop.width * photo.width,
            y: photo.minY + (point.y - crop.minY) / crop.height * photo.height)
    }

    static func framePoint(_ point: CGPoint, crop: CGRect, photo: CGRect) -> CGPoint {
        guard photo.width > 0, photo.height > 0 else { return .zero }
        return CGPoint(
            x: crop.minX + (point.x - photo.minX) / photo.width * crop.width,
            y: crop.minY + (point.y - photo.minY) / photo.height * crop.height)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let photo = content.photo.intersection(bounds)
        guard !photo.isEmpty else { return }
        if content.showsThirds { ThirdsLines.draw(in: photo, isMoving: content.showsFineGrid, isFine: content.showsFineGrid, context: context) }
        for line in content.lines { draw(line, context: context) }
        if content.showsOriginalTag { drawTag(at: CGPoint(x: photo.minX + Self.tagInset, y: photo.minY + Self.tagInset), context: context) }
    }

    /// White with a soft dark edge, so that it shows on every photo.
    private func draw(_ line: Content.Line, context: CGContext) {
        context.saveGState()
        context.setLineCap(.round)
        for (colour, width) in [(NSColor.black.withAlphaComponent(0.35), 5.0), (.white, 3.0)] {
            context.setStrokeColor(colour.cgColor)
            context.setLineWidth(width)
            context.move(to: line.start)
            context.addLine(to: line.end)
            context.strokePath()
        }
        for (colour, radius) in [(NSColor.black.withAlphaComponent(0.35), 6.0), (.white, 5.0)] {
            context.setFillColor(colour.cgColor)
            for end in [line.start, line.end] {
                context.fillEllipse(in: CGRect(x: end.x - radius, y: end.y - radius, width: 2 * radius, height: 2 * radius))
            }
        }
        context.restoreGState()
    }

    /// A black pill in light and in dark: it lies on the photo.
    private func drawTag(at origin: CGPoint, context: CGContext) {
        let text = NSAttributedString(string: Self.tag, attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        let pill = CGRect(x: origin.x, y: origin.y, width: (size.width + 24).rounded(.up), height: (size.height + 10).rounded(.up))
        context.setFillColor(NSColor.black.cgColor)
        context.addPath(CGPath(roundedRect: pill, cornerWidth: pill.height / 2, cornerHeight: pill.height / 2, transform: nil))
        context.fillPath()
        text.draw(at: CGPoint(x: pill.minX + 12, y: pill.midY - size.height / 2))
    }

    // MARK: Mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        content.isDrawing && !isHidden ? super.hitTest(point) : nil
    }

    override func resetCursorRects() {
        if content.isDrawing { addCursorRect(content.photo.intersection(bounds), cursor: .crosshair) }
    }

    /// The event's point in pixels of the crop frame, kept on the photo, and points per pixel.
    private func framePoint(_ event: NSEvent) -> (point: CGPoint, scale: Double)? {
        guard let model, let size = model.sourceSize else { return nil }
        let point = convert(event.locationInWindow, from: nil), photo = content.photo
        let crop = model.recipe.crop.pixelRect(sourceSize: size)
        guard !photo.isEmpty, crop.width > 0 else { return nil }
        let inside = CGPoint(
            x: min(max(point.x, photo.minX), photo.maxX), y: min(max(point.y, photo.minY), photo.maxY))
        return (Self.framePoint(inside, crop: crop, photo: photo), photo.width / crop.width)
    }

    override func mouseDown(with event: NSEvent) {
        guard let (point, scale) = framePoint(event),
              content.photo.insetBy(dx: -Self.reach, dy: -Self.reach).contains(convert(event.locationInWindow, from: nil))
        else { return }
        model?.pressLine(at: point, reach: Self.reach / scale)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let (point, _) = framePoint(event) else { return }
        model?.dragLine(to: point)
    }

    override func mouseUp(with event: NSEvent) {
        model?.releaseLine()
    }
}

/// The rule of thirds, and a finer grid while the photo is made straight.
enum ThirdsLines {
    static func draw(in rect: CGRect, isMoving: Bool, isFine: Bool, context: CGContext) {
        if isFine { grid(in: rect, divisions: 12, color: .white.withAlphaComponent(0.22), width: 0.5, context: context) }
        grid(in: rect, divisions: 3, color: .white.withAlphaComponent(isMoving ? 0.6 : 0.45), width: 1, context: context)
    }

    private static func grid(in rect: CGRect, divisions: Int, color: NSColor, width: CGFloat, context: CGContext) {
        context.saveGState()
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        for index in 1..<divisions {
            let t = CGFloat(index) / CGFloat(divisions)
            let x = (rect.minX + rect.width * t).rounded() + 0.5
            let y = (rect.minY + rect.height * t).rounded() + 0.5
            context.move(to: CGPoint(x: x, y: rect.minY))
            context.addLine(to: CGPoint(x: x, y: rect.maxY))
            context.move(to: CGPoint(x: rect.minX, y: y))
            context.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        context.strokePath()
        context.restoreGState()
    }
}
