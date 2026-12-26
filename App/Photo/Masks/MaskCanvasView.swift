import AppKit
import QuartzCore
import RollCore

/// The tools of a mask over the photo: it takes the mouse while one is on (`MaskPointer`), darkens what is not in the area,
/// and shows the brush and the handles of a gradient. Without a tool it only shows an area, and the photo keeps the mouse.
/// The trackpad always goes to the photo below (`ZoomPhotoView`).
final class MaskCanvasView: NSView {
    /// How dark the photo gets outside of the area, and how fast.
    private static let dark: Float = 0.45
    private static let fade = 0.12
    /// How long the area stays after a change of it.
    private static let moment: Duration = .milliseconds(900)
    private static let dot = 6.0

    let pointer = MaskPointer()

    private let shadeLayer = CALayer()
    private let shadeMask = CALayer()
    private let ring = CALayer()
    /// The dark one lies under the light one, so that a line shows on every photo.
    private let ringShapes = [CAShapeLayer(), CAShapeLayer()]
    private let minus = CAShapeLayer()
    private let edgeShapes = [CAShapeLayer(), CAShapeLayer()]
    private let dotShapes = [CAShapeLayer(), CAShapeLayer()]

    private(set) var isDark = false
    private(set) var outlines: [MaskOutline] = []
    /// The picture that is dark over the photo, or was the last time.
    private(set) var shade: CGImage?

    /// The ring says that the brush takes away.
    var showsMinus: Bool { !minus.isHidden }

    private var place: CGPoint?
    private var takesAway = false
    private var ringSize = 0.0
    private var isStroking = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        shadeLayer.backgroundColor = .black
        shadeLayer.opacity = 0
        shadeMask.contentsGravity = .resize
        shadeLayer.mask = shadeMask
        layer?.addSublayer(shadeLayer)
        for (parent, shapes) in [(layer, edgeShapes), (ring, ringShapes)] {
            for (shape, isLight) in zip(shapes, [false, true]) {
                shape.fillColor = nil
                shape.strokeColor = isLight ? .white : CGColor(gray: 0, alpha: 0.5)
                shape.lineWidth = isLight ? 1.5 : 3.5
                parent?.addSublayer(shape)
            }
        }
        for (shape, isLight) in zip(dotShapes, [false, true]) {
            shape.fillColor = isLight ? .white : CGColor(gray: 0, alpha: 0.5)
            layer?.addSublayer(shape)
        }
        let line = CGMutablePath()
        line.move(to: CGPoint(x: -5, y: 0))
        line.addLine(to: CGPoint(x: 5, y: 0))
        minus.path = line
        minus.strokeColor = .white
        minus.lineWidth = 1.5
        minus.lineCap = .round
        minus.isHidden = true
        ring.addSublayer(minus)
        ring.isHidden = true
        layer?.addSublayer(ring)
        pointer.onChange = { [weak self] in self?.refresh() }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Follows the edit. The photo view calls it from an `ObservationLoop`, so every choice in the panel comes here.
    /// - Parameters:
    ///   - photo: where the photo is drawn (y down).
    ///   - isEditing: the Edit part is on the screen.
    func show(_ model: EditPanelModel?, photo: CGRect, isEditing: Bool) {
        pointer.use(model, photo: photo, isEditing: isEditing)
        // The renderer had none while it opened the photo: something changed, so ask again.
        if answer?.picture == nil { answer = nil }
        refresh()
    }

    private func refresh() {
        watchAreas(pointer.model)
        updateMouse()
        updateShade()
        LayerMotion.still {
            placeOutlines()
            placeRing()
        }
    }

    // MARK: Area

    /// All that an area on the screen depends on.
    private struct Area: Equatable {
        var parts: [EditMask.Part]
        var isInverted: Bool
        var crop: EditRecipe.Crop

        init(_ mask: EditMask, _ recipe: EditRecipe) {
            (parts, isInverted, crop) = (mask.parts, mask.isInverted, recipe.crop)
        }
    }

    private struct Shape: Equatable {
        var id: EditMask.ID
        var parts: [EditMask.Part]
        var isInverted: Bool
    }

    private var known: (model: ObjectIdentifier, shapes: [Shape])?
    private var isMoment = false
    private var momentTask: Task<Void, Never>?

    /// What the canvas needs now, and the last answer of the renderer.
    private var needed: (area: Area, mask: EditMask)?
    private var answer: (area: Area, picture: CGImage?)?
    private var isAsking = false
    /// `answer` is of the gradient that is drawn now.
    private var isLive = false
    private var stroke: (shade: AreaShade, base: CGImage?, painted: Int)?

    /// Another area of the selected mask shows for a moment. One of its values changes the photo and not the area.
    private func watchAreas(_ model: EditPanelModel?) {
        guard let model else { return known = nil }
        let shapes = model.recipe.masks.map { Shape(id: $0.id, parts: $0.parts, isInverted: $0.isInverted) }
        defer { known = (ObjectIdentifier(model), shapes) }
        guard let known, known.model == ObjectIdentifier(model) else {
            // Another photo: its first frame shows no area of the one before.
            needed = nil
            answer = nil
            return endMoment()
        }
        guard known.shapes != shapes, let selected = shapes.first(where: { $0.id == model.mask.selected }),
              !known.shapes.contains(selected)
        else { return }
        isMoment = true
        momentTask?.cancel()
        momentTask = Task { [weak self] in
            guard (try? await Task.sleep(for: Self.moment)) != nil, let self else { return }
            endMoment()
            refresh()
        }
    }

    private func endMoment() {
        momentTask?.cancel()
        isMoment = false
    }

    private func updateShade() {
        if let places = pointer.places {
            LayerMotion.still {
                shadeLayer.frame = places.photo
                shadeMask.frame = shadeLayer.bounds
            }
        }
        guard let model = pointer.model else { return setDark(false) }
        if pointer.draft == nil { isLive = false }
        let recipe = model.previewRecipe, shown = pointer.area(afterChange: isMoment)
        // A stroke starts on the area that its mask has: the brush gets it before the button goes down.
        let mask = shown ?? (pointer.hasMouse && model.mask.tool == .brush ? model.selectedMask : nil)
        needed = mask.map { (Area($0, recipe), $0) }
        ask()
        if case .stroke(let stroke, let adds) = pointer.draft {
            paint(stroke, takesAway: !adds)
            setDark(true)
            return
        }
        stroke = nil
        guard let shown else { return setDark(false) }
        // The answer for another area: what is on the screen stays until the right one is here. A gradient that is drawn
        // now takes every answer, else it would stand still while the pointer moves.
        guard let answer, answer.area == Area(shown, recipe) || isLive else { return }
        guard let picture = answer.picture else { return setDark(false) }
        if shadedAnswer !== picture {
            setShade(AreaShade(area: picture, size: .zero)?.picture)
            shadedAnswer = picture
        }
        setDark(true)
    }

    /// The answer that `shade` was made of; nil while it is a stroke.
    private var shadedAnswer: CGImage?

    /// One question at a time, always about what is needed then.
    private func ask() {
        guard !isAsking, let needed, needed.area != answer?.area, let model = pointer.model, let maskArea = model.maskArea
        else { return }
        isAsking = true
        let isDrawing = pointer.draft != nil
        Task { [weak self] in
            let picture = await maskArea(needed.mask, model.previewRecipe, MaskPicture.longEdge)
            guard let self else { return }
            isAsking = false
            isLive = isDrawing && pointer.draft != nil
            if model === pointer.model { answer = (needed.area, picture) }
            refresh()
        }
    }

    private func paint(_ drawn: BrushStroke, takesAway: Bool) {
        guard let model = pointer.model, let places = pointer.places, places.photo.width > 0 else { return }
        let base = model.selectedMask.flatMap { mask in
            answer.flatMap { $0.area == Area(mask, model.previewRecipe) ? $0.picture : nil }
        }
        if stroke == nil || stroke?.base !== base || stroke.map({ $0.painted > drawn.points.count }) == true {
            let scale = Double(MaskPicture.longEdge) / max(places.photo.width, places.photo.height)
            guard let shade = AreaShade(
                area: base, size: CGSize(width: places.photo.width * scale, height: places.photo.height * scale))
            else { return }
            stroke = (shade, base, 0)
        }
        guard let stroke, stroke.painted < drawn.points.count else { return }
        // From the last point that is painted.
        let new = drawn.points[max(0, stroke.painted - 1)...].map(places.shown(ofPhoto:))
        stroke.shade.paint(new[...], brush: drawn.size * places.longEdge / places.photo.width, takesAway: takesAway)
        self.stroke?.painted = drawn.points.count
        setShade(stroke.shade.picture)
        shadedAnswer = nil
    }

    private func setShade(_ picture: CGImage?) {
        shade = picture
        LayerMotion.still { shadeMask.contents = picture }
    }

    private func setDark(_ isDark: Bool) {
        guard isDark != self.isDark else { return }
        self.isDark = isDark
        let opacity = isDark ? Self.dark : 0
        LayerMotion.still {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                shadeLayer.removeAnimation(forKey: "dark")
            } else {
                let motion = CABasicAnimation(keyPath: "opacity")
                motion.fromValue = shadeLayer.presentation()?.opacity ?? shadeLayer.opacity
                motion.duration = Self.fade
                shadeLayer.add(motion, forKey: "dark")
            }
            shadeLayer.opacity = opacity
        }
    }

    // MARK: Handles

    private func placeOutlines() {
        let places = pointer.places
        let outlines = pointer.edges.compactMap { edge in
            places.map { MaskOutline(line: $0.outline(of: edge.shape), dots: $0.handles(of: edge.shape).map(\.point)) }
        }
        guard outlines != self.outlines else { return }
        self.outlines = outlines
        let lines = CGMutablePath()
        for outline in outlines { lines.addLines(between: outline.line) }
        for shape in edgeShapes { shape.path = lines }
        for (shape, radius) in zip(dotShapes, [Self.dot + 1, Self.dot]) {
            let dots = CGMutablePath()
            for dot in outlines.flatMap(\.dots) {
                dots.addEllipse(in: CGRect(x: dot.x - radius, y: dot.y - radius, width: 2 * radius, height: 2 * radius))
            }
            shape.path = dots
        }
    }

    // MARK: Brush

    /// The brush under the pointer. While "Size" moves the pointer is in the panel: then it is in the middle of the photo.
    private func placeRing() {
        guard let model = pointer.model, let places = pointer.places, pointer.hasMouse, model.mask.tool == .brush else {
            ring.isHidden = true
            return
        }
        let seen = places.photo.intersection(bounds)
        let under = place.flatMap { isStroking || seen.contains($0) ? $0 : nil }
        let centre = model.mask.isSizing ? CGPoint(x: seen.midX, y: seen.midY) : under
        ring.isHidden = centre == nil
        minus.isHidden = !takesAway
        guard let centre else { return }
        ring.position = centre
        let size = model.mask.brushSize * places.longEdge
        guard size != ringSize else { return }
        ringSize = size
        let circle = CGPath(ellipseIn: CGRect(x: -size / 2, y: -size / 2, width: size, height: size), transform: nil)
        for shape in ringShapes { shape.path = circle }
    }

    // MARK: Mouse

    private var mouse: (tool: MaskTool, photo: CGRect)?

    /// The cursor follows the tool.
    private func updateMouse() {
        let next = pointer.hasMouse ? pointer.model?.mask.tool.map { ($0, pointer.places?.photo ?? .zero) } : nil
        guard next?.0 != mouse?.tool || next?.1 != mouse?.photo else { return }
        mouse = next.map { (tool: $0.0, photo: $0.1) }
        if next == nil { (place, isStroking) = (nil, false) }
        window?.invalidateCursorRects(for: self)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        pointer.hasMouse ? super.hitTest(point) : nil
    }

    override func resetCursorRects() {
        guard let mouse else { return }
        switch mouse.tool {
        case .click: addCursorRect(bounds, cursor: .arrow)
        case .brush: addCursorRect(mouse.photo.intersection(bounds), cursor: AICanvasView.noCursor)
        case .linear, .radial: addCursorRect(bounds, cursor: .crosshair)
        }
    }

    private var keyMonitor: Any?

    /// ⌥ changes the ring without a move of the mouse. The keys go to the view below, so this one watches them. The monitor
    /// goes when the view leaves its window, as in `ZoomPhotoView`.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            keyMonitor.map(NSEvent.removeMonitor)
            keyMonitor = nil
        } else if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                MainActor.assumeIsolated { self?.setTakesAway(event.modifierFlags.contains(.option)) }
                return event
            }
        }
    }

    private func setTakesAway(_ takesAway: Bool) {
        guard takesAway != self.takesAway else { return }
        self.takesAway = takesAway
        LayerMotion.still { placeRing() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard trackingAreas.isEmpty else { return }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func movePointer(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        place = point
        takesAway = event.modifierFlags.contains(.option)
        LayerMotion.still { placeRing() }
        return point
    }

    override func mouseMoved(with event: NSEvent) { pointer.move(to: movePointer(event)) }
    override func mouseEntered(with event: NSEvent) { pointer.move(to: movePointer(event)) }

    override func mouseExited(with event: NSEvent) {
        guard !isStroking else { return }
        place = nil
        LayerMotion.still { placeRing() }
        pointer.move(to: nil)
    }

    override func mouseDown(with event: NSEvent) {
        isStroking = true
        let flags = event.modifierFlags
        pointer.press(at: movePointer(event), adds: flags.contains(.shift), takesAway: flags.contains(.option))
    }

    override func mouseDragged(with event: NSEvent) { pointer.drag(to: movePointer(event)) }

    override func mouseUp(with event: NSEvent) {
        isStroking = false
        pointer.release(at: movePointer(event))
    }
}

/// A gradient on the canvas: its line or the edge of its ellipse, and what the user can take hold of.
struct MaskOutline: Equatable {
    var line: [CGPoint]
    var dots: [CGPoint]
}
