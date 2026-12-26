import AppKit

/// Puts the window's three buttons into the taller top bar: on the line of the search field, and centred over the
/// closed sidebar. AppKit puts them back when the window changes size, so they are placed again then.
///
/// On the pages without a sidebar three grey dots are in their place. Under the pointer the buttons themselves are
/// there, with their colours, their signs and everything they do: also zoom with ⌥, and the menu of the green one.
@MainActor
final class TrafficLights {
    enum Look: Equatable {
        case buttons
        /// `onBlack`: the page is black in light and in dark.
        case dots(onBlack: Bool)
        case none
    }

    /// The space before the back icon of a bar without a sidebar: the dots are there. In full screen there are none.
    static func barLeading(isFull: Bool) -> CGFloat { isFull ? 12 : 88 }

    /// - Parameters:
    ///   - isCovered: the open search lies over them.
    ///   - isMoving: the window is on its way to the full screen or back; macOS moves the buttons.
    static func look(
        showsSidebar: Bool, isCovered: Bool, isAlone: Bool, isFull: Bool, isMoving: Bool, isOnBlack: Bool
    ) -> Look {
        if isMoving { return showsSidebar && !isCovered ? .buttons : .none }
        // macOS shows them with the menu bar, when the pointer is at the top of the screen.
        if isFull { return .buttons }
        if showsSidebar { return isCovered ? .none : .buttons }
        return isAlone ? .none : .dots(onBlack: isOnBlack)
    }

    private weak var window: NSWindow?
    private let dots = DotsView()
    private var observers: [NSObjectProtocol] = []
    /// The distance of each button from the first one, as AppKit made them.
    private var steps: [CGFloat] = []
    private var isPlacing = false

    var look = Look.buttons {
        didSet {
            guard look != oldValue else { return }
            dots.isHidden = !hasDots
            dots.findPointer()
            show(animated: false)
        }
    }

    /// The veil of the open search lies under the buttons, so they are dimmed with the page.
    var isDimmed = false {
        didSet {
            if isDimmed != oldValue { show(animated: false) }
        }
    }

    private var hasDots: Bool { if case .dots = look { true } else { false } }

    private func show(animated: Bool) {
        let buttons = buttons
        buttons.forEach { $0.isHidden = look == .none }
        dots.appearance = look == .dots(onBlack: true) ? NSAppearance(named: .darkAqua) : nil
        // The buttons are not `isHidden` under the dots: AppKit must know when the pointer is on them, for their signs.
        let showsButtons = !hasDots || dots.isUnderPointer || DevLaunchOptions.hoversDots
        let alpha: CGFloat = showsButtons ? (isDimmed ? 0.45 : 1) : 0
        guard animated else {
            buttons.forEach { $0.alphaValue = alpha }
            dots.alphaValue = showsButtons ? 0 : 1
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            buttons.forEach { $0.animator().alphaValue = alpha }
            dots.animator().alphaValue = showsButtons ? 0 : 1
        }
    }

    init(window: NSWindow) {
        self.window = window
        let names = [
            NSWindow.didResizeNotification, NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification, NSWindow.didChangeBackingPropertiesNotification,
        ]
        for name in names {
            observe(name, of: window)
        }
        // AppKit also lays its title bar out again when a view appears in the window (the open search).
        for view in buttons + [buttons.first?.superview?.superview].compactMap({ $0 }) {
            view.postsFrameChangedNotifications = true
            observe(NSView.frameDidChangeNotification, of: view)
        }
        steps = buttons.map { $0.frame.minX - (buttons.first?.frame.minX ?? 0) }
        dots.isHidden = true
        dots.onPointer = { [weak self] in self?.show(animated: true) }
        buttons.last?.superview?.addSubview(dots)
        place()
    }

    private func observe(_ name: Notification.Name, of object: AnyObject) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isPlacing else { return }
                // AppKit is still in the middle of its own layout.
                DispatchQueue.main.async { self.place() }
            }
        })
    }

    private var buttons: [NSButton] {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window?.standardWindowButton($0) }
    }

    private func place() {
        let buttons = buttons
        guard !isPlacing, let window, !window.styleMask.contains(.fullScreen), let last = buttons.last,
              let container = last.superview?.superview, buttons.count == steps.count
        else { return }
        isPlacing = true
        defer { isPlacing = false }
        let height = Theme.topBarHeight
        let frame = NSRect(x: 0, y: window.frame.height - height, width: window.frame.width, height: height)
        if container.frame != frame { container.frame = frame }
        let left = (Theme.sidebarClosed - (steps[steps.count - 1] + last.frame.width)) / 2
        for (button, step) in zip(buttons, steps) {
            button.setFrameOrigin(NSPoint(x: left + step, y: (height - button.frame.height) / 2))
        }
        dots.place(over: buttons.map(\.frame))
    }
}

/// The three grey dots, exactly over the buttons. The clicks go to the buttons below.
final class DotsView: NSView {
    /// The pointer counts as on the dots from this far away.
    private static let reach = CGSize(width: 10, height: 12)

    private(set) var isUnderPointer = false
    /// The pointer came or went.
    var onPointer: (() -> Void)?
    private var dots: [CALayer] = []
    var places: [CGRect] { dots.map(\.frame) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func place(over buttons: [CGRect]) {
        let all = buttons.reduce(CGRect.null) { $0.union($1) }
        guard !all.isNull else { return }
        frame = all.insetBy(dx: -Self.reach.width, dy: -Self.reach.height)
        while dots.count < buttons.count {
            let dot = CALayer()
            layer?.addSublayer(dot)
            dots.append(dot)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (dot, button) in zip(dots, buttons) {
            dot.frame = button.offsetBy(dx: -frame.minX, dy: -frame.minY)
            dot.cornerRadius = button.height / 2
        }
        CATransaction.commit()
        needsDisplay = true
        findPointer()
    }

    /// A view that was hidden, or a window that was in the Dock, did not see the pointer come and go.
    func findPointer() {
        guard let window, let superview else { return }
        let pointer = superview.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        point(isInside: !isHidden && window.isVisible && frame.contains(pointer))
    }

    private func point(isInside: Bool) {
        guard isInside != isUnderPointer else { return }
        isUnderPointer = isInside
        onPointer?()
    }

    override func mouseEntered(with event: NSEvent) { point(isInside: true) }
    override func mouseExited(with event: NSEvent) { point(isInside: false) }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for dot in dots { dot.backgroundColor = Theme.fill2.cgColor }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
