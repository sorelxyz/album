import AppKit

/// The round button beside the box under the photo: the original shows while it is down, also when the pointer leaves it. For
/// VoiceOver it is a switch. It is only there when the photo has an edit.
final class HoldButton: NSView {
    static let words = "Hold to see the original"
    private static let glyphSide: CGFloat = 20

    /// The button went down (true), then up.
    var onHold: ((Bool) -> Void)?
    /// The original shows, by this button or in another way (the photo itself, or `\\`).
    var isOn = false { didSet { if isOn != oldValue { LayerMotion.still { colour() } } } }

    private let glyph = CALayer()
    private let glyphMask = CALayer()
    private var isDown = false
    private var hover: NSTrackingArea?
    private var isHovered = false { didSet { LayerMotion.still { colour() } } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        glyph.bounds.size = CGSize(width: Self.glyphSide, height: Self.glyphSide)
        glyphMask.frame = glyph.bounds
        glyphMask.contents = Glyph.eye.maskPicture(size: Self.glyphSide)
        glyph.mask = glyphMask
        layer?.addSublayer(glyph)
        toolTip = Self.words
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.toggle)
        setAccessibilityLabel("Original")
        setAccessibilityHelp(Self.words)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func layout() {
        super.layout()
        LayerMotion.still {
            layer?.cornerRadius = bounds.width / 2
            glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
    }

    func colour() {
        let page = superview?.superview?.effectiveAppearance ?? effectiveAppearance
        layer?.backgroundColor = (isOn ? Theme.ink : isHovered ? Theme.fill2 : Theme.fill).resolved(for: page).cgColor
        glyph.backgroundColor = (isOn ? Theme.onInk : isHovered ? Theme.ink : Theme.muted).resolved(for: page).cgColor
    }

    func appearanceChanged() { LayerMotion.still { colour() } }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        isDown = true
        onHold?(true)
    }

    override func mouseUp(with event: NSEvent) { end() }

    /// The button is up, or what it was held for is gone.
    func end() {
        guard isDown else { return }
        isDown = false
        onHold?(false)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { end() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hover { removeTrackingArea(hover) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        hover = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { alphaValue > 0 }
    override func accessibilityValue() -> Any? { NSNumber(value: isOn) }
    override func accessibilityPerformPress() -> Bool {
        onHold?(!isOn)
        return true
    }
}
