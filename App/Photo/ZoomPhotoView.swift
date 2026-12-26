import AppKit

/// The photo of a one-up view with trackpad zoom (`PhotoZoom`), clipped to the view.
///
/// - Pinch zooms around the pointer; two fingers pan a zoomed photo.
/// - Smart zoom (double-tap with two fingers) switches between Fit and 100 %.
/// - A double-click on the photo shows it alone over the full screen, and goes back (`onDoubleClick`).
/// - ⌘+, ⌘− and ⌘0 (Fit) zoom around the centre.
/// - At Fit a two-finger swipe goes to the previous or the next photo (`SwipeStep`), also for a video.
/// - The button held down on the photo for a moment, without a move, shows the original until it goes up (`onHold`).
///
/// The SwiftUI controls lie above the photo and take its events, so the view watches the window's
/// events and uses those over the photo. Everything else goes on as before.
final class ZoomPhotoView: NSView {
    private let photo = PhotoImageView()
    /// The photo itself: it moves in this view when the panel opens or closes (`PhotoPanelMotion`).
    var photoLayer: CALayer? { photo.layer }
    private(set) var zoom = PhotoZoom(contentSize: .zero, viewSize: .zero, backingScale: 2)
    private var eventMonitor: Any?
    private var swipe = SwipeStep()

    /// Runs after each change of the zoom (the owner asks for a sharper image).
    var onZoom: (() -> Void)?
    /// A swipe: 1 for the next photo, −1 for the previous one.
    var onSwipe: ((Int) -> Void)?
    /// True where a control takes the clicks (y down): a double-click and a hold there are none.
    var isControl: ((CGPoint) -> Bool)?
    /// The photo is held (true), then let go (false). It starts only when `canHold` says so.
    var onHold: ((Bool) -> Void)?
    var canHold: (() -> Bool)?
    /// The drag that throws a photo ends the hold; else a hand that shakes does not.
    var moveEndsHold = false
    private var hold = PhotoHold()
    private var holdTimer: Task<Void, Never>?
    /// The button went up after a double-click. The second click goes nowhere else. It starts only when `canDoubleClick`
    /// says so.
    var onDoubleClick: (() -> Void)?
    var canDoubleClick: (() -> Bool)?
    private var doubleClick = PhotoDoubleClick()
    /// The photo is alone on black: a double-click beside it counts too. It starts and ends with the whole photo.
    var isAlone = false {
        didSet {
            guard isAlone != oldValue else { return }
            endHold()
            resetZoom()
        }
    }

    var image: CGImage? {
        get { photo.image }
        set {
            photo.image = newValue
            updateContentSize()
        }
    }

    /// The full size of the photo in pixels (100 % is one of these per screen pixel). Nil: the
    /// size of `image`.
    var contentSize: CGSize? {
        didSet { if contentSize != oldValue { updateContentSize() } }
    }

    /// False for videos and in crop mode: the photo stays at Fit and events pass.
    var zoomEnabled = true {
        didSet { if !zoomEnabled { resetZoom() } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(photo)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Ends a hold: the photo changed, or something else has the mouse now.
    func endHold() {
        holdTimer?.cancel()
        holdTimer = nil
        if hold.end() { onHold?(false) }
    }

    /// Back to Fit (another photo, crop mode).
    func resetZoom() {
        guard !zoom.isFit else { return }
        change { $0.fit() }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        zoom.setViewSize(bounds.size)
        placePhoto()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        zoom.setBackingScale(window?.backingScaleFactor ?? 2)
        placePhoto()
    }

    private func updateContentSize() {
        let size = contentSize ?? image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        guard size != zoom.contentSize else { return }
        change { $0.setContentSize(size) }
    }

    func zoomForTesting(_ body: (inout PhotoZoom) -> Void) { change(body) }

    private func change(_ body: (inout PhotoZoom) -> Void) {
        let before = zoom
        body(&zoom)
        guard zoom != before else { return }
        placePhoto()
        onZoom?()
    }

    /// At Fit the photo view fills this view and fits its image itself; the zoom sets its frame
    /// (`PhotoZoom` counts y down, this view counts it up).
    private func placePhoto() {
        let frame = zoom.imageFrame
        photo.frame = zoom.isFit
            ? bounds : CGRect(x: frame.minX, y: bounds.height - frame.maxY, width: frame.width, height: frame.height)
    }

    // MARK: Events

    // The monitor goes when the view leaves its window. No `isolated deinit`: the Swift runtime
    // aborts in one that an autorelease pool runs inside a main-actor task.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            zoom.setBackingScale(window.backingScaleFactor)
            guard eventMonitor == nil else { return }
            eventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.magnify, .smartMagnify, .scrollWheel, .leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
            ) { [weak self] event in
                let used = MainActor.assumeIsolated { self?.handle(event) ?? false }
                return used ? nil : event
            }
        } else if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
            endHold()
        }
    }

    // MARK: Hold

    /// Watches the button; the events go on to the views below.
    private func watchHold(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            endHold()
            guard event.clickCount == 1, event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
                  let window, event.window === window, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
                  canHold?() == true, let point = photoPoint(event), isControl?(point) != true,
                  zoom.imageFrame.contains(point)
            else { return }
            hold.press(at: event.locationInWindow)
            holdTimer = Task { [weak self] in
                guard (try? await Task.sleep(for: PhotoHold.delay)) != nil, let self, canHold?() == true, hold.begin()
                else { return }
                onHold?(true)
            }
        case .leftMouseDragged:
            if hold.move(to: event.locationInWindow, ends: moveEndsHold) { endHold() }
        default:
            // Every other event ends it: the button went up, a pinch, a scroll.
            endHold()
        }
    }

    // MARK: Double-click

    /// True when the event belongs to a double-click.
    private func watchDoubleClick(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            doubleClick.press(at: event.locationInWindow, count: event.clickCount, isOnPhoto: takesDoubleClick(event))
        case .leftMouseDragged:
            doubleClick.move(to: event.locationInWindow)
        case .leftMouseUp:
            let isSecond = doubleClick.isDown
            if doubleClick.release() { onDoubleClick?() }
            return isSecond
        default:
            return false
        }
        return doubleClick.isDown
    }

    private func takesDoubleClick(_ event: NSEvent) -> Bool {
        guard onDoubleClick != nil, event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              let window, event.window === window, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
              canDoubleClick?() != false, let point = photoPoint(event), isControl?(point) != true
        else { return false }
        return isAlone || zoom.imageFrame.contains(point)
    }

    /// True when the event was used.
    private func handle(_ event: NSEvent) -> Bool {
        if event.type != .keyDown { watchHold(event) }
        if watchDoubleClick(event) { return true }
        if event.type == .leftMouseDragged || event.type == .leftMouseUp { return false }
        guard let window, event.window === window, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor
        else { return false }
        if event.type == .scrollWheel, !zoomEnabled || zoom.isFit { return handleSwipe(event) }
        guard zoomEnabled, zoom.canZoom else { return false }
        if event.type == .keyDown { return handleKey(event) }
        guard let point = photoPoint(event) else { return false }
        switch event.type {
        case .magnify:
            change { $0.zoom(by: 1 + event.magnification, around: point) }
        case .smartMagnify:
            change { $0.toggle(at: point) }
        case .scrollWheel:
            // A mouse wheel counts lines, a trackpad points.
            let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
            change { $0.pan(by: CGSize(width: event.scrollingDeltaX * unit, height: event.scrollingDeltaY * unit)) }
        default:
            return false
        }
        return true
    }

    /// Only a swipe that starts over the photo counts: the panel scrolls with the same fingers.
    private func handleSwipe(_ event: NSEvent) -> Bool {
        guard let onSwipe, event.hasPreciseScrollingDeltas else { return false }
        if event.phase.contains(.began), photoPoint(event) == nil {
            swipe = SwipeStep()
            return false
        }
        let step = swipe.add(CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY), phase: event.phase)
        if let step { onSwipe(step) }
        return swipe.isSideways
    }

    /// The event's place on the photo area, y down; nil outside it, or when a view that does not
    /// belong to the photo view (a popover, the search) is above it.
    private func photoPoint(_ event: NSEvent) -> CGPoint? {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point), let superview,
              let content = window?.contentView,
              let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow),
              hit.isDescendant(of: superview)
        else { return nil }
        return CGPoint(x: point.x, y: bounds.height - point.y)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control]) == .command,
              !(window?.firstResponder is NSText)
        else { return false }
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        switch event.charactersIgnoringModifiers {
        case "+", "=": change { $0.zoom(by: 1.5, around: centre) }
        case "-", "_": change { $0.zoom(by: 1 / 1.5, around: centre) }
        case "0": change { $0.fit() }
        default: return false
        }
        return true
    }
}

/// Press and hold on a photo: it begins after a short time without a move.
struct PhotoHold: Equatable {
    static let delay: Duration = .milliseconds(200)
    /// A longer way is a drag.
    static let slop: CGFloat = 4

    private var start: CGPoint?
    private(set) var isOn = false

    mutating func press(at point: CGPoint) {
        start = point
        isOn = false
    }

    /// The time is over. False when the press ended before.
    mutating func begin() -> Bool {
        guard start != nil, !isOn else { return false }
        isOn = true
        return true
    }

    /// True when the move ends the press. `ends`: also one that shows the original already.
    func move(to point: CGPoint, ends: Bool) -> Bool {
        guard let start, ends || !isOn else { return false }
        return hypot(point.x - start.x, point.y - start.y) > Self.slop
    }

    /// True when the original was shown.
    mutating func end() -> Bool {
        defer { self = PhotoHold() }
        return isOn
    }
}

/// Two quick clicks on a photo. Both must be on it: after a double-click in the grid the first one opened the photo, and
/// the second one is nothing.
struct PhotoDoubleClick: Equatable {
    private enum State: Equatable {
        case none, first
        case second(at: CGPoint)
        /// The second click moved: it is a drag, and nothing.
        case moved
    }

    private var state = State.none

    /// The second click is down: its events belong to it.
    var isDown: Bool { state != .none && state != .first }

    /// - Parameters:
    ///   - count: the number of the click, as macOS counts quick ones; 3 and 4 are the next two.
    ///   - isOnPhoto: also when it may be a double-click there now.
    mutating func press(at point: CGPoint, count: Int, isOnPhoto: Bool) {
        if !isOnPhoto {
            state = .none
        } else if !count.isMultiple(of: 2) {
            state = .first
        } else {
            state = state == .first ? .second(at: point) : .none
        }
    }

    mutating func move(to point: CGPoint) {
        if case .second(let start) = state, hypot(point.x - start.x, point.y - start.y) > PhotoHold.slop { state = .moved }
    }

    /// True for a double-click.
    mutating func release() -> Bool {
        guard isDown else { return false }
        defer { state = .none }
        return state != .moved
    }
}

/// The photo, fitted into the view (aspect fit).
final class PhotoImageView: NSView {
    var image: CGImage? {
        didSet { layer?.contents = image }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.minificationFilter = .trilinear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}
