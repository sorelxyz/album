import AppKit
import SwiftUI

/// The one box for the AI: small and quiet under the photo while Edit is open, and the field on the black screen. It is the
/// same view on both, so on the way it moves and grows and never blinks.
///
/// Everything in it is a layer whose place and colour follow `place`. The words of the empty box are its own layers too, so
/// nothing jumps when the field gets the keyboard.
final class AIBoxView: NSView {
    /// What the box of the page says.
    static let pageWords = "Edit with AI..."
    /// From the left end of the box to its text.
    static let textInset: CGFloat = 22
    /// The round button has this much of the box above it, under it and at its right.
    static let buttonInset: CGFloat = 8
    static let font = NSFont.systemFont(ofSize: 16)
    static let pageFont = NSFont.systemFont(ofSize: 15)
    private static let extrasSize = CGSize(width: 150, height: 34)

    /// The colours of the black screen.
    enum Black {
        static let fill = NSColor(srgbRed: 0.129, green: 0.129, blue: 0.129, alpha: 1)
        static let button = NSColor(srgbRed: 0.204, green: 0.204, blue: 0.204, alpha: 1)
        static let muted = NSColor(srgbRed: 0.604, green: 0.604, blue: 0.604, alpha: 1)
        static let ink = NSColor(srgbRed: 0.961, green: 0.961, blue: 0.961, alpha: 1)
    }

    let field = AITextField()
    let send = AIRoundButton()
    private let extras = NSHostingView(rootView: AIBoxExtras())
    /// The words of the page, and those of the black screen: "What should change?", " Paint to choose a part".
    private let pageWords = CATextLayer()
    private let words = CATextLayer()
    private let moreWords = CATextLayer()
    private var black: CGFloat = 0
    private var tint: CGFloat = 0
    private(set) var question = AISession.Question.first

    /// A click on the box under the photo.
    var onOpen: (() -> Void)?
    /// It is the field of the black screen; else all of it is one button.
    private(set) var isField = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for (words, font) in [(pageWords, Self.pageFont), (words, Self.font), (moreWords, Self.font)] {
            words.font = font
            words.fontSize = font.pointSize
            words.contentsScale = 2
            words.anchorPoint = .zero
            layer?.addSublayer(words)
        }
        write(Self.pageWords, in: pageWords, Self.pageFont, x: Self.textInset)
        addSubview(field)
        extras.sizingOptions = []
        extras.safeAreaRegions = []
        extras.appearance = NSAppearance(named: .darkAqua)
        extras.isHidden = true
        addSubview(extras)
        addSubview(send)
        draw(.first)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // MARK: Place and colours

    /// - Parameter tint: 0 is the colours of the photo page, 1 those of the black screen.
    func place(_ frame: CGRect, opacity: CGFloat, black: CGFloat, tint: CGFloat) {
        self.black = black
        self.tint = tint
        self.frame = frame
        alphaValue = opacity
        layer?.cornerRadius = frame.height / 2
        let button = frame.height - 2 * Self.buttonInset
        send.frame = CGRect(x: frame.width - Self.buttonInset - button, y: Self.buttonInset, width: button, height: button)
        let growth = (frame.height - AIScreenLayout.pageBoxHeight) / (AIScreenLayout.boxHeight - AIScreenLayout.pageBoxHeight)
        send.placeGlyph(scale: 0.9 + 0.1 * growth)
        for words in [pageWords, words, moreWords] {
            words.position.y = ((frame.height - words.bounds.height) / 2).rounded()
        }
        let needsKey = question == .needsKey
        for view in [send, field] { view.isHidden = needsKey }
        send.alphaValue = needsKey ? 0 : 1
        // On the way out "Clear" and "Open Settings" go where they are.
        if isField {
            let right = needsKey ? frame.width - 12 : send.frame.minX - 8
            extras.frame = CGRect(origin: CGPoint(x: right - Self.extrasSize.width, y: Self.buttonInset), size: Self.extrasSize)
        }
        placeField()
        colour()
    }

    private func placeField() {
        let end = extras.isHidden ? send.frame.minX - 10 : extras.frame.maxX - extrasWidth - 10
        // The cell of a text field keeps 2 points at each side.
        field.frame = CGRect(
            x: Self.textInset - 2, y: ((bounds.height - field.lineHeight) / 2).rounded(), width: max(40, end - Self.textInset + 2),
            height: field.lineHeight)
    }

    private var extrasWidth: CGFloat { question == .needsKey ? 124 : 64 }

    private func colour() {
        let page = superview?.superview?.effectiveAppearance ?? effectiveAppearance
        func mix(_ colour: NSColor, _ other: NSColor) -> CGColor { colour.resolved(for: page).mixed(with: other, tint) }
        layer?.backgroundColor = mix(Theme.fill, Black.fill)
        words.foregroundColor = mix(Theme.muted, Black.muted)
        for other in [pageWords, moreWords] { other.foregroundColor = words.foregroundColor }
        // While something is typed, the words of the empty box are away.
        let isEmpty = field.stringValue.isEmpty || !isField
        pageWords.opacity = Float(1 - tint)
        words.opacity = isEmpty ? Float(black) : 0
        moreWords.opacity = isEmpty && question == .first ? Float(black) : 0
        for view in [field, extras] { view.alphaValue = isField && !view.isHidden ? 1 : 0 }
        send.colour(quiet: (mix(Theme.fill2, Black.button), mix(Theme.muted, Black.muted)))
    }

    /// The page got light or dark.
    func appearanceChanged() { LayerMotion.still { colour() } }

    /// Everything that moves with the box.
    var parts: [LayerMotion.Part] {
        guard let layer, let field = field.layer, let send = send.layer, let extras = extras.layer else { return [] }
        return [
            .frame(layer), LayerMotion.Part(layer, "cornerRadius"), .frame(field), .frame(send), .frame(extras),
            LayerMotion.Part(words, "position", "opacity"), LayerMotion.Part(moreWords, "position", "opacity"),
            // Gone before the other words are there: both start at the same place.
            LayerMotion.Part(pageWords, "position"), .tint(pageWords, "opacity"),
            .tint(layer, "backgroundColor"), .tint(words, "foregroundColor"), .tint(moreWords, "foregroundColor"),
            .tint(pageWords, "foregroundColor"),
        ] + self.send.parts
    }

    // MARK: Words

    /// - Parameter fades: the old words go and the new ones come, in this time.
    func show(_ question: AISession.Question, fades duration: CFTimeInterval = 0) {
        guard question != self.question else { return }
        self.question = question
        if duration > 0 {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = duration
            words.add(fade, forKey: "words")
        }
        LayerMotion.still {
            draw(question)
            place(frame, opacity: alphaValue, black: black, tint: tint)
        }
    }

    private func draw(_ question: AISession.Question) {
        let (first, more): (String, String) = if question == .first {
            ("What should change?", " Paint to choose a part")
        } else {
            (question.text, "")
        }
        var x = Self.textInset
        for (layer, text) in [(words, first), (moreWords, more)] { x += write(text, in: layer, Self.font, x: x) }
        field.setAccessibilityLabel(question.text)
    }

    /// The width of the words. `place` puts them in the middle of the height.
    @discardableResult
    private func write(_ text: String, in layer: CATextLayer, _ font: NSFont, x: CGFloat) -> CGFloat {
        let size = (text as NSString).size(withAttributes: [.font: font])
        layer.string = text
        layer.bounds = CGRect(x: 0, y: 0, width: size.width.rounded(.up) + 1, height: size.height.rounded(.up))
        layer.position.x = x
        return size.width
    }

    /// Words that are not typed. The caret goes to their end.
    func write(_ text: String) {
        guard field.stringValue != text else { return }
        field.stringValue = text
        moveCaretToEnd()
    }

    func moveCaretToEnd() {
        field.editor?.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
    }

    /// The field has other words, typed or not.
    func textChanged() { LayerMotion.still { colour() } }

    // MARK: State

    /// After it is no field any more, `clear` takes away what was in it, when nobody sees that.
    func becomeField(_ isField: Bool) {
        self.isField = isField
        field.isEnabled = isField
        window?.invalidateCursorRects(for: self)
    }

    func clear() {
        field.stringValue = ""
        showExtras(AIBoxExtras())
    }

    func showExtras(_ content: AIBoxExtras) {
        extras.rootView = content
        guard extras.isHidden == content.isShown else { return }
        extras.isHidden = !content.isShown
        LayerMotion.still {
            placeField()
            colour()
        }
    }

    // MARK: Mouse

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return isField ? hit : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    override func mouseDown(with event: NSEvent) {
        if isField {
            if question != .needsKey { window?.makeFirstResponder(field) }
        } else {
            onOpen?()
        }
    }

    override func resetCursorRects() {
        if !isField { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for words in [pageWords, words, moreWords] { words.contentsScale = scale }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { !isField && alphaValue > 0 }
    override func accessibilityRole() -> NSAccessibility.Role? { isField ? .group : .button }
    override func accessibilityLabel() -> String? { isField ? nil : "Edit with AI" }
    override func accessibilityChildren() -> [Any]? { isField ? super.accessibilityChildren() : [] }
    override func accessibilityPerformPress() -> Bool {
        guard !isField else { return false }
        onOpen?()
        return true
    }
}

/// What stands at the right in the box: "Clear" for the painted part, or "Open Settings" without a key.
struct AIBoxExtras: View {
    enum Content { case none, clear, settings }

    var content = Content.none
    var run: () -> Void = {}

    var isShown: Bool { content != .none }

    var body: some View {
        Group {
            switch content {
            case .none: EmptyView()
            case .clear:
                Button("Clear", action: run)
                    .buttonStyle(.roll(small: true, onPanel: true))
                    .help("Take the painted part away")
            case .settings: Button("Open Settings", action: run).buttonStyle(.roll(.primary, small: true))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }
}

/// The round button at the end of the box: send, or stop while the AI works.
final class AIRoundButton: NSView {
    enum Face: Equatable {
        /// There is nothing to send.
        case quiet
        case send
        case stop
    }

    private static let glyphSide: CGFloat = 20

    private let glyph = CALayer()
    private let glyphMask = CALayer()
    private var quiet: (circle: CGColor, glyph: CGColor)?
    private(set) var face = Face.quiet
    private var isPressed = false { didSet { alphaValue = isPressed ? 0.75 : 1 } }
    var action: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        glyph.bounds.size = CGSize(width: Self.glyphSide, height: Self.glyphSide)
        glyphMask.frame = glyph.bounds
        glyphMask.contents = Glyph.send.maskPicture(size: Self.glyphSide)
        glyph.mask = glyphMask
        layer?.addSublayer(glyph)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Send")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    var parts: [LayerMotion.Part] {
        guard let layer else { return [] }
        return [
            LayerMotion.Part(layer, "cornerRadius"), LayerMotion.Part(glyph, "position", "transform.scale"),
            .tint(layer, "backgroundColor"), .tint(glyph, "backgroundColor"),
        ]
    }

    /// The glyph is in the middle, a little smaller in the small button of the page.
    func placeGlyph(scale: CGFloat) {
        layer?.cornerRadius = bounds.width / 2
        glyph.position = CGPoint(x: bounds.midX, y: bounds.midY)
        glyph.setValue(scale, forKeyPath: "transform.scale")
    }

    func colour(quiet: (circle: CGColor, glyph: CGColor)) {
        self.quiet = quiet
        layer?.backgroundColor = face == .quiet ? quiet.circle : AIBoxView.Black.ink.cgColor
        glyph.backgroundColor = face == .quiet ? quiet.glyph : .black
    }

    func show(_ face: Face) {
        guard face != self.face else { return }
        self.face = face
        LayerMotion.still {
            glyphMask.contents = (face == .stop ? Glyph.stop : .send).maskPicture(size: Self.glyphSide)
            if let quiet { colour(quiet: quiet) }
        }
        toolTip = switch face {
        case .quiet: nil
        case .send: "Send (Return)"
        case .stop: "Stop"
        }
        setAccessibilityLabel(face == .stop ? "Stop" : "Send")
        setAccessibilityEnabled(face != .quiet)
    }

    override func mouseDown(with event: NSEvent) { isPressed = face != .quiet }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard face != .quiet else { return false }
        action?()
        return true
    }
}

/// One line of text on black. It keeps the keyboard while the AI works, but then nothing can be typed: the words do not
/// move when the work starts or ends.
final class AITextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { AITextFieldCell.self }
        set {}
    }

    var isLocked = false {
        didSet { (cell as? AITextFieldCell)?.editor.isLocked = isLocked }
    }

    /// The field editor, while the field has the keyboard.
    var editor: NSTextView? { currentEditor() as? NSTextView }

    var lineHeight: CGFloat { (cell?.cellSize.height ?? 20).rounded(.up) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = AIBoxView.font
        textColor = AIBoxView.Black.ink
        appearance = NSAppearance(named: .darkAqua)
        cell?.isScrollable = true
        cell?.wraps = false
        cell?.usesSingleLineMode = true
        lineBreakMode = .byClipping
        isEnabled = false
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}

private final class AITextFieldCell: NSTextFieldCell {
    let editor: AIFieldEditor = {
        let editor = AIFieldEditor(frame: .zero)
        editor.isFieldEditor = true
        return editor
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }

    override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
        let text = super.setUpFieldEditorAttributes(textObj)
        (text as? AIFieldEditor)?.dress()
        return text
    }
}

private final class AIFieldEditor: NSTextView {
    var isLocked = false {
        didSet { dress() }
    }

    func dress() {
        insertionPointColor = isLocked ? .clear : AIBoxView.Black.ink
        selectedTextAttributes = [.backgroundColor: NSColor(white: 0.5, alpha: 0.45)]
    }

    override func shouldChangeText(in range: NSRange, replacementString: String?) -> Bool {
        !isLocked && super.shouldChangeText(in: range, replacementString: replacementString)
    }
}
