import AppKit
import QuartzCore
import SwiftUI

/// Where the bar of a page floats (`ShellState.bottomBar`): at the bottom of the window, in the middle, over the page. It
/// comes from below and goes back there. A message stays above it.
@MainActor
final class BottomBar {
    static let height: CGFloat = 50
    static let fromBottom: CGFloat = 22
    /// Between the bar and what is above or below it.
    static let gap: CGFloat = 10

    let host = BottomBarHost(rootView: AnyView(EmptyView()))
    private let root: NSView
    private let message: NSView
    private let messageAbove: NSLayoutConstraint
    private(set) var isShown = false
    /// The page of a photo is over the bar: nothing can reach it there, also not VoiceOver.
    var isCovered = false {
        didSet { if isCovered != oldValue { host.isHidden = isCovered || !isShown } }
    }
    /// Counts the ways of the bar: only the end of the last one hides it.
    private var way = 0

    /// - Parameters:
    ///   - page: the bar is over it, and never beside it. It is under everything else in the window.
    ///   - message: goes up when the bar is there.
    init(in root: NSView, over page: NSView, below message: NSView) {
        (self.root, self.message) = (root, message)
        messageAbove = message.bottomAnchor.constraint(lessThanOrEqualTo: host.topAnchor, constant: -Self.gap)
        host.wantsLayer = true
        host.isHidden = true
        host.sizingOptions = [.intrinsicContentSize]
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        // In a narrow page the bar takes its narrow form.
        host.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // A message that wants its place does not press the bar flat.
        host.setContentCompressionResistancePriority(.required, for: .vertical)
        root.addSubview(host, positioned: .above, relativeTo: page)
        let middle = host.centerXAnchor.constraint(equalTo: root.centerXAnchor)
        // Beside an open sidebar in a small window it gives up the middle before its words.
        middle.priority = NSLayoutConstraint.Priority(NSLayoutConstraint.Priority.defaultLow.rawValue - 1)
        // A banner pushes the bar up (`keep(above:)`). A message does not push it down: it wants its place less.
        let bottom = host.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Self.fromBottom)
        bottom.priority = .defaultHigh + 1
        NSLayoutConstraint.activate([
            middle, bottom,
            host.leadingAnchor.constraint(greaterThanOrEqualTo: page.leadingAnchor, constant: 12),
            host.trailingAnchor.constraint(lessThanOrEqualTo: page.trailingAnchor, constant: -12),
        ])
    }

    /// The bar is above this banner while both are there.
    func keep(above banner: NSView) {
        host.bottomAnchor.constraint(lessThanOrEqualTo: banner.topAnchor, constant: -Self.gap).isActive = true
    }

    /// Shows, changes or takes away the bar, from where it is now. A bar that leaves takes no clicks.
    func show(_ bar: AnyView?) {
        if let bar { host.rootView = bar }
        guard isShown != (bar != nil) else { return }
        isShown = bar != nil
        host.isLeaving = !isShown
        host.isHidden = isCovered
        host.setAccessibilityHidden(!isShown)
        root.layoutSubtreeIfNeeded()
        move()
    }

    /// The bar is under a photo: then the message is in its usual place.
    func pushesMessage(_ pushes: Bool) {
        guard pushes != messageAbove.isActive else { return }
        let before = message.frame.minY
        messageAbove.isActive = pushes
        root.layoutSubtreeIfNeeded()
        guard message.frame.height > 0, let layer = message.layer, !Motion.isReduced else { return }
        // It goes with the bar.
        layer.add(Motion.move.layer("transform.translation.y", from: before - message.frame.minY, to: 0), forKey: "aboveBar")
    }

    private func move() {
        guard let layer = host.layer else { return }
        let reduced = Motion.isReduced
        let path = reduced ? "opacity" : "transform.translation.y"
        let away: CGFloat = reduced ? 0 : -(host.frame.minY + Self.height + 1), here: CGFloat = reduced ? 1 : 0
        let isMoving = layer.animation(forKey: "bar") != nil
        let now = isMoving ? layer.presentation()?.value(forKeyPath: path) as? CGFloat : nil
        let motion = reduced ? (isShown ? Motion.appear : .vanish) : .move
        let animation = motion.layer(path, from: now ?? (isShown ? away : here), to: isShown ? here : away)
        // The layer rests at its place: a bar that is gone stays away until it is hidden.
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        way += 1
        let way = way
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, way == self.way, !self.isShown else { return }
                self.host.isHidden = true
                self.host.rootView = AnyView(EmptyView())
            }
        }
        layer.add(animation, forKey: "bar")
        CATransaction.commit()
    }
}

final class BottomBarHost: NSHostingView<AnyView> {
    var isLeaving = true

    override func hitTest(_ point: NSPoint) -> NSView? { isLeaving ? nil : super.hitTest(point) }
    // A click between two buttons is not a click on the photo below, and does not move the window.
    override var mouseDownCanMoveWindow: Bool { false }
}
