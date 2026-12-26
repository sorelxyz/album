import AppKit
import QuartzCore

/// The photo on the black screen: it shows the picture, takes the strokes of the brush, and darkens what is not painted.
/// Everything is a layer, also the light that goes over the photo while the AI works.
///
/// It fills the window. `place(stage:photo:black:)` puts the photo; the stage cuts it when it is zoomed.
final class AICanvasView: NSView {
    enum Stroke {
        /// 0…1 across and down the photo, the brush as a part of its width.
        case begin(CGPoint, brush: Double, erases: Bool)
        case move(CGPoint)
        case end
    }

    static let brushRange: ClosedRange<CGFloat> = 8...400
    /// How dark the photo gets where it is not painted.
    private static let dark: Float = 0.62

    private let backdrop = CALayer()
    private let stageLayer = CALayer()
    private let photo = CALayer()
    private let light = CAGradientLayer()
    private let shade = CALayer()
    private let shadeMask = CALayer()
    private let ring = CALayer()
    private let ringDark = CAShapeLayer()
    private let ringLight = CAShapeLayer()
    private let minus = CAShapeLayer()
    private let pill = CALayer()
    private let pillText = CATextLayer()

    /// The zoom of the picture in the stage.
    var zoom = PhotoZoom(contentSize: .zero, viewSize: .zero, backingScale: 2)
    private(set) var stage = CGRect.zero
    private(set) var photoFrame = CGRect.zero
    private var shadeMaker: MaskShade?
    private var isStroking = false
    private var pointer: CGPoint?
    private var erases = false

    /// The width of the brush on the screen: when the photo is zoomed, the same brush paints a smaller part.
    var brush: CGFloat = 64 {
        didSet {
            brush = min(max(brush, Self.brushRange.lowerBound), Self.brushRange.upperBound)
            LayerMotion.still { placeRing() }
        }
    }
    var canPaint = false {
        didSet {
            guard canPaint != oldValue else { return }
            LayerMotion.still { placeRing() }
            window?.invalidateCursorRects(for: self)
        }
    }
    var onStroke: ((Stroke) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        backdrop.backgroundColor = .black
        backdrop.opacity = 0
        stageLayer.masksToBounds = true
        photo.contentsGravity = .resize
        photo.minificationFilter = .trilinear
        photo.masksToBounds = true
        light.colors = [0, 0.26, 0].map { CGColor(gray: 1, alpha: $0) }
        light.startPoint = CGPoint(x: 0, y: 0.3)
        light.endPoint = CGPoint(x: 1, y: 0.7)
        light.locations = Self.lightStart
        light.opacity = 0
        shade.backgroundColor = .black
        shade.opacity = 0
        shadeMask.contentsGravity = .resize
        shade.mask = shadeMask
        for layer in [backdrop, stageLayer] { self.layer?.addSublayer(layer) }
        stageLayer.addSublayer(photo)
        photo.addSublayer(light)
        photo.addSublayer(shade)
        setUpRing()
        setUpTag()
        LayerMotion.still {
            stageLayer.isHidden = true
            ring.isHidden = true
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // MARK: Picture

    var picture: CGImage? {
        guard let contents = photo.contents else { return nil }
        // swiftlint:disable:next force_cast
        return CFGetTypeID(contents as CFTypeRef) == CGImage.typeID ? (contents as! CGImage) : nil
    }

    /// - Parameters:
    ///   - size: of the whole picture in pixels, for the zoom.
    ///   - fades: an answer comes over the picture that was there.
    func show(_ picture: CGImage?, size: CGSize?, fades: Bool = false) {
        if fades {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.45
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            photo.add(fade, forKey: "answer")
        }
        LayerMotion.still { photo.contents = picture }
        if let size { zoom.setContentSize(size) }
    }

    /// The photo is here, or the one of the page below shows.
    var showsPhoto: Bool {
        get { !stageLayer.isHidden }
        set { LayerMotion.still { stageLayer.isHidden = !newValue } }
    }

    func place(stage: CGRect, photo frame: CGRect, black: CGFloat) {
        self.stage = stage
        photoFrame = frame
        backdrop.frame = bounds
        backdrop.opacity = Float(black)
        stageLayer.frame = stage
        photo.frame = frame.offsetBy(dx: -stage.minX, dy: -stage.minY)
        light.frame = photo.bounds
        shade.frame = photo.bounds
        shadeMask.frame = shade.bounds
        placeRing()
        placeTag()
        window?.invalidateCursorRects(for: self)
    }

    var parts: [LayerMotion.Part] {
        [
            LayerMotion.Part(backdrop, "opacity"), .frame(stageLayer), .frame(photo),
            LayerMotion.Part(light, "position", "bounds"), .frame(shade), LayerMotion.Part(shadeMask, "position", "bounds"),
            .frame(pill),
        ]
    }

    // MARK: The painted part

    func show(_ mask: MaskPainting, visible: Bool) {
        let isVisible = visible && !mask.isEmpty
        if isVisible {
            if shadeMaker?.aspect != mask.aspect { shadeMaker = MaskShade(aspect: mask.aspect) }
            let picture = shadeMaker?.image(of: mask)
            LayerMotion.still { shadeMask.contents = picture }
        }
        let opacity = isVisible ? Self.dark : 0
        guard shade.opacity != opacity else { return }
        let motion = CABasicAnimation(keyPath: "opacity")
        motion.fromValue = shade.presentation()?.opacity ?? shade.opacity
        motion.duration = 0.15
        LayerMotion.still {
            shade.opacity = opacity
            shade.add(motion, forKey: "dark")
        }
    }

    // MARK: Light

    private static let lightStart: [NSNumber] = [-0.8, -0.4, 0]
    private static let lightEnd: [NSNumber] = [1, 1.4, 1.8]

    /// A quiet light goes over the photo while the AI works. With Reduce Motion it comes and goes in its place.
    var isWorking = false {
        didSet {
            guard isWorking != oldValue else { return }
            LayerMotion.still {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = light.presentation()?.opacity ?? light.opacity
                fade.duration = 0.2
                light.opacity = isWorking ? 1 : 0
                light.add(fade, forKey: "fade")
                guard isWorking else {
                    CATransaction.setCompletionBlock { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, !self.isWorking else { return }
                            self.light.removeAnimation(forKey: "light")
                        }
                    }
                    return
                }
                let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                let move = CABasicAnimation(keyPath: still ? "opacity" : "locations")
                if still {
                    light.locations = [0, 0.5, 1]
                    move.fromValue = 0
                    move.toValue = 1
                    move.autoreverses = true
                } else {
                    light.locations = Self.lightStart
                    move.fromValue = Self.lightStart
                    move.toValue = Self.lightEnd
                }
                move.duration = 2.4
                move.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                move.repeatCount = .infinity
                light.add(move, forKey: "light")
            }
        }
    }

    // MARK: Brush

    private func setUpRing() {
        for (shape, colour, width) in [(ringDark, CGColor(gray: 0, alpha: 0.7), 3.5), (ringLight, CGColor.white, 1.5)] {
            shape.fillColor = nil
            shape.strokeColor = colour
            shape.lineWidth = width
            ring.addSublayer(shape)
        }
        minus.strokeColor = .white
        minus.lineWidth = 1.5
        minus.lineCap = .round
        let line = CGMutablePath()
        line.move(to: CGPoint(x: -5, y: 0))
        line.addLine(to: CGPoint(x: 5, y: 0))
        minus.path = line
        ring.addSublayer(minus)
        layer?.addSublayer(ring)
    }

    private func placeRing() {
        let shown = pointer.map { canPaint && photoFrame.contains($0) && stage.contains($0) || isStroking } ?? false
        ring.isHidden = !shown
        guard shown, let pointer else { return }
        ring.position = pointer
        minus.isHidden = !erases
        guard ringLight.path?.boundingBox.width != brush else { return }
        let circle = CGPath(ellipseIn: CGRect(x: -brush / 2, y: -brush / 2, width: brush, height: brush), transform: nil)
        ringDark.path = circle
        ringLight.path = circle
    }

    /// The pointer is here, or nowhere on the screen.
    func movePointer(to point: CGPoint?) {
        pointer = point
        LayerMotion.still { placeRing() }
    }

    /// ⌥ is down: the brush takes away.
    func setErases(_ erases: Bool) {
        guard erases != self.erases else { return }
        self.erases = erases
        LayerMotion.still { placeRing() }
    }

    /// The pointer is over the photo.
    var isPointerOnPhoto: Bool { pointer.map { photoFrame.contains($0) && stage.contains($0) } ?? false }

    static let noCursor = NSCursor(
        image: NSImage(size: CGSize(width: 16, height: 16), flipped: false) { _ in true }, hotSpot: CGPoint(x: 8, y: 8))

    override func resetCursorRects() {
        let part = photoFrame.intersection(stage)
        if canPaint, !part.isEmpty { addCursorRect(part, cursor: Self.noCursor) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard trackingAreas.isEmpty else { return }
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    /// The place in the photo, 0…1. A stroke may go over its edge.
    private func part(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - photoFrame.minX) / photoFrame.width, y: (point.y - photoFrame.minY) / photoFrame.height)
    }

    override func mouseMoved(with event: NSEvent) { movePointer(to: point(event)) }
    override func mouseEntered(with event: NSEvent) { movePointer(to: point(event)) }
    override func mouseExited(with event: NSEvent) { if !isStroking { movePointer(to: nil) } }

    override func mouseDown(with event: NSEvent) {
        movePointer(to: point(event))
        guard canPaint, isPointerOnPhoto, photoFrame.width > 0 else {
            // The bar moves the window, as on every page.
            if point(event).y < Theme.topBarHeight { window?.performDrag(with: event) }
            return
        }
        isStroking = true
        onStroke?(.begin(
            part(point(event)), brush: brush / photoFrame.width, erases: event.modifierFlags.contains(.option)))
    }

    override func mouseDragged(with event: NSEvent) {
        guard isStroking else { return }
        movePointer(to: point(event))
        onStroke?(.move(part(point(event))))
    }

    override func mouseUp(with event: NSEvent) {
        guard isStroking else { return }
        isStroking = false
        movePointer(to: point(event))
        onStroke?(.end)
    }

    // MARK: "Original"

    private func setUpTag() {
        let font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        let size = (PhotoMarksView.tag as NSString).size(withAttributes: [.font: font])
        pill.bounds = CGRect(x: 0, y: 0, width: (size.width + 24).rounded(.up), height: (size.height + 10).rounded(.up))
        pill.anchorPoint = .zero
        pill.cornerRadius = pill.bounds.height / 2
        pill.backgroundColor = .black
        pill.opacity = 0
        pillText.string = PhotoMarksView.tag
        pillText.font = font
        pillText.fontSize = 14
        pillText.foregroundColor = .white
        pillText.contentsScale = 2
        pillText.frame = CGRect(x: 12, y: 5, width: size.width.rounded(.up) + 1, height: size.height.rounded(.up))
        pill.addSublayer(pillText)
        layer?.addSublayer(pill)
    }

    private func placeTag() {
        let part = photoFrame.intersection(stage)
        guard !part.isNull else { return }
        pill.position = CGPoint(x: part.minX + PhotoMarksView.tagInset, y: part.minY + PhotoMarksView.tagInset)
    }

    /// The original shows for a moment.
    var showsTag = false {
        didSet { LayerMotion.still { pill.opacity = showsTag ? 1 : 0 } }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor else { return }
        pillText.contentsScale = scale
        zoom.setBackingScale(scale)
    }
}
