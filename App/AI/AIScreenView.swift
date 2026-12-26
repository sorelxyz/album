import AppKit
import SwiftUI

/// The views of the black AI screen over the photo page: the photo at the back, then the row, the line for a failure,
/// the close icon and the box. While the page shows, only the box and the button beside it are there.
final class AIScreenView: NSView {
    let canvas = AICanvasView()
    let box = AIBoxView()
    let hold = HoldButton()
    private let row = NSHostingView(rootView: AnyView(EmptyView()))
    private let message = NSHostingView(rootView: AnyView(EmptyView()))
    private let closeIcon = NSHostingView(rootView: AnyView(EmptyView()))
    private let mark = NSHostingView(rootView: AnyView(EmptyView()))

    /// The black screen has the mouse; else only the box, when it shows.
    var isActive = false
    /// The small copy is on the screen, and its original is on the way: the mark of the photo page.
    var isGettingOriginal = false {
        didSet {
            guard isGettingOriginal != oldValue else { return }
            mark.rootView = isGettingOriginal ? AnyView(OriginalMark()) : AnyView(EmptyView())
        }
    }
    var onLayout: (() -> Void)?
    var onAppearance: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { isActive }

    init(close: @escaping () -> Void) {
        super.init(frame: .zero)
        wantsLayer = true
        closeIcon.rootView = AnyView(IconButton(glyph: .close, help: "Close (Esc)", action: close))
        addSubview(canvas)
        for host in [row, message, mark, closeIcon] {
            host.sizingOptions = []
            host.safeAreaRegions = []
            // The screen is black in light and in dark.
            host.appearance = NSAppearance(named: .darkAqua)
            host.alphaValue = 0
            addSubview(host)
        }
        addSubview(box)
        addSubview(hold)
        for view in [box, hold] { view.alphaValue = 0 }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(_ session: AISession?, loader: ThumbnailLoader) {
        row.rootView = session.map { AnyView(AIRow(session: $0, loader: loader)) } ?? AnyView(EmptyView())
        message.rootView = session.map { AnyView(AIMessageLine(session: $0)) } ?? AnyView(EmptyView())
    }

    /// Puts everything where `frame` says. The photo page's own parts are not here.
    func place(_ frame: AIMotion.Frame) {
        let layout = AIScreenLayout(window: bounds.size)
        canvas.frame = bounds
        canvas.place(stage: frame.stage, photo: frame.photo, black: frame.black)
        row.frame = layout.row
        message.frame = layout.message
        closeIcon.frame = frame.close
        mark.frame = layout.mark(beside: frame.close)
        for host in [row, message, mark, closeIcon] { host.alphaValue = frame.late }
        placeOnPage(frame)
    }

    /// The box, and the button beside it. That one stays in its place when the box goes to the black screen.
    func placeOnPage(_ frame: AIMotion.Frame) {
        box.place(frame.box, opacity: frame.boxOpacity, black: frame.black, tint: frame.tint)
        if frame.black == 0 { hold.frame = AIScreenLayout.hold(beside: frame.box) }
        hold.alphaValue = frame.hold
        hold.colour()
    }

    /// What moves on the page.
    var pageParts: [LayerMotion.Part] { box.parts + holdParts }
    var holdParts: [LayerMotion.Part] {
        hold.layer.map { [LayerMotion.Part($0, "position", "bounds"), .tint($0, "opacity")] } ?? []
    }

    var parts: [LayerMotion.Part] {
        canvas.parts + pageParts + [row, message, mark, closeIcon].compactMap(\.layer).flatMap {
            [LayerMotion.Part($0, "position", "bounds"), LayerMotion.Part($0, "opacity").on(.late)]
        }
    }

    // MARK: Events

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        if isActive { return super.hitTest(point) ?? self }
        let point = convert(point, from: superview)
        for view in [box, hold] where view.alphaValue > 0 {
            if let hit = view.hitTest(point) { return hit }
        }
        return nil
    }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearance?()
    }
}

/// The row of the black screen. It comes with the first question.
private struct AIRow: View {
    var session: AISession
    var loader: ThumbnailLoader
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            if session.showsRow {
                FamilyRow(
                    pictures: session.pictures, shownID: session.shownID, loader: loader, isWaiting: session.isWorking,
                    showsWord: !hasFailed, select: { session.show($0) }, hover: { session.peekID = $0 },
                    trash: { session.trash($0) }, again: session.canRepeat ? { session.repeat() } : nil)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: session.showsRow)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: session.pictures)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: session.isWorking)
    }

    private var hasFailed: Bool { if case .failed = session.state { true } else { false } }
}

/// What went wrong, in one line directly above the box.
private struct AIMessageLine: View {
    var session: AISession

    var body: some View {
        ZStack {
            if case .failed(let text) = session.state {
                Text(text)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color.rollInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.15), value: session.state)
        .allowsHitTesting(false)
    }
}
