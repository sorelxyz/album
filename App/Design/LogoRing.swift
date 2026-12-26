import AppKit
import SwiftUI

/// The logo: six open books in a ring. With `turns` it opens a little and turns by one book every three seconds. It stands
/// still with Reduce Motion, and while nobody can see its window.
struct LogoRing: View {
    var size: CGFloat = 280
    var turns = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isOnScreen = false
    @State private var turn = 0.0
    @State private var distance = 0.0

    /// From one turn to the next, in seconds.
    private static let every = 3.0

    var body: some View {
        OpenBooks(turn: turn, distance: distance)
            .fill(Color.rollInk)
            .frame(width: size, height: size)
            .background(WindowIsVisible { isOnScreen = $0 })
            .task(id: turns && isOnScreen && !reduceMotion) {
                guard turns, isOnScreen, !reduceMotion else { return }
                while !Task.isCancelled { await turnByOne() }
            }
            .accessibilityHidden(true)
    }

    /// The books go apart, the ring turns, the books come back: each part begins in the middle of the one before.
    private func turnByOne() async {
        let step = Motion.move.duration / 2
        do {
            try await Task.sleep(for: .seconds(Self.every - 2 * step / Motion.slowness))
            withAnimation(Motion.move.animation) { distance = OpenBooks.opened }
            try await Task.sleep(for: .seconds(step))
            withAnimation(Motion.open.animation) { turn += OpenBooks.oneBook }
            try await Task.sleep(for: .seconds(step))
        } catch {}
        withAnimation(Motion.move.animation) { distance = 0 }
    }
}

/// The six books of `AppIcon.icon/Assets/books.svg`. All are one path, so no line shows where two books touch.
struct OpenBooks: Shape {
    /// In degrees, with the clock. Every 60° the ring looks the same.
    var turn = 0.0
    /// How far each book is from its place, away from the middle, in units of the drawing (100 × 100).
    var distance = 0.0

    static let oneBook = 60.0
    static let opened = 4.0

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(turn, distance) }
        set { (turn, distance) = (newValue.first, newValue.second) }
    }

    /// The book at the top of the drawing. The others are this one, turned around the middle.
    private static let book: [(Double, Double)] = [
        (37.90, 29.04), (37.90, 12.80), (37.95, 12.60), (38.08, 12.47), (38.32, 12.40), (38.56, 12.50), (50.00, 22.18),
        (61.44, 12.50), (61.76, 12.41), (62.00, 12.54), (62.10, 12.80), (62.10, 29.04), (61.49, 30.10), (50.26, 39.60),
        (49.99, 39.70), (49.74, 39.60), (38.51, 30.10),
    ]
    /// The drawing is 100 wide, its ring 80.
    private static let ring = 80.0

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width, rect.height) / Self.ring
        var path = Path()
        for index in 0..<6 {
            // From the right: to the middle of the drawing, away from it, around it, and to the size and place of the ring.
            let place = CGAffineTransform(translationX: rect.midX, y: rect.midY)
                .scaledBy(x: scale, y: scale)
                .rotated(by: (turn + Double(index) * Self.oneBook) * .pi / 180)
                .translatedBy(x: -50, y: -50 - distance)
            path.addLines(Self.book.map { CGPoint(x: $0.0, y: $0.1).applying(place) })
            path.closeSubpath()
        }
        return path
    }
}

/// Says when the window can be seen and when not: it is closed, minimised, on another space or behind other windows.
private struct WindowIsVisible: NSViewRepresentable {
    var changed: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> Watcher { Watcher(changed: changed) }
    func updateNSView(_ view: Watcher, context: Context) { view.changed = changed }

    final class Watcher: NSView {
        var changed: @MainActor (Bool) -> Void
        private var said: Bool?

        init(changed: @escaping @MainActor (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not used")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(look), name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            look()
        }

        @objc private func look() {
            let isVisible = window?.occlusionState.contains(.visible) == true
            guard isVisible != said else { return }
            said = isVisible
            // Not while SwiftUI updates its views.
            Task { [weak self] in self?.changed(isVisible) }
        }
    }
}
