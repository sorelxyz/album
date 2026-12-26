import AppKit

/// The root view of the photo view: the window colour, and the keys.
final class PhotoKeyView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var wantsUpdateLayer: Bool { true }

    /// The photo is alone: black in light and in dark.
    var isBlack = false {
        didSet { if isBlack != oldValue { needsDisplay = true } }
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = isBlack ? .black : Theme.background.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    enum Key: Equatable {
        case left, right, escape
        /// `I` and `E`: details and edit, each opens and closes.
        case info, edit
        /// `F`: a favourite, or none any more.
        case favourite
        /// `\` went down or up (Before/After).
        case beforeDown, beforeUp
        case delete
        /// `R`: crop mode on or off; Return applies it.
        case crop, returnKey
        /// `A`: the black AI screen.
        case ai
        /// `[` and `]`: the brush of a mask.
        case brush(larger: Bool)
        /// Play or pause a video, once while the key is held down; photos do not use it.
        case space(isRepeat: Bool)

        /// What works while the photo is alone on black. The others need something around it.
        var worksAlone: Bool {
            switch self {
            case .left, .right, .escape, .beforeDown, .beforeUp, .space, .favourite, .delete: true
            default: false
            }
        }
    }

    var onKey: ((Key) -> Bool)?
    /// The view is about to leave its window.
    var onLeaveWindow: (() -> Void)?
    /// The view was laid out (its size may have changed).
    var onLayout: (() -> Void)?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { onLeaveWindow?() }
    }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func keyUp(with event: NSEvent) {
        if event.charactersIgnoringModifiers == "\\", onKey?(.beforeUp) == true { return }
        super.keyUp(with: event)
    }

    /// The page is on its way out: the clicks are for the page below.
    var isLeaving = false

    override func hitTest(_ point: NSPoint) -> NSView? { isLeaving ? nil : super.hitTest(point) }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        guard modifiers.isEmpty else { return super.keyDown(with: event) }
        let key: Key?
        switch event.keyCode {
        case 123: key = .left
        case 124: key = .right
        case 53: key = .escape
        case 36, 76: key = .returnKey
        case 49: key = .space(isRepeat: event.isARepeat)
        default:
            if DeleteKey.matches(event) {
                // Held down it takes one mask away, and not the photo after it.
                guard !event.isARepeat else { return }
                key = .delete
            } else {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "i": key = .info
                case "e": key = .edit
                case "f": key = event.isARepeat ? nil : .favourite
                case "\\": key = .beforeDown
                case "r": key = .crop
                case "a": key = .ai
                case "[": key = .brush(larger: false)
                case "]": key = .brush(larger: true)
                default: key = nil
                }
            }
        }
        if let key, onKey?(key) == true { return }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if onKey?(.escape) != true { super.cancelOperation(sender) }
    }
}
