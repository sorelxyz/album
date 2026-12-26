import AppKit
import SwiftUI

/// A page over the whole window: the first run, the recovery, or the paper key of new keys. When it goes, it fades, and clicks and
/// keys go to what is behind it at once.
final class StartHost: NSView {
    private var isLeaving = false

    init(_ page: some View) {
        super.init(frame: .zero)
        let hosting = NSHostingView(rootView: page)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { isLeaving ? nil : super.hitTest(point) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { isLeaving ? false : super.performKeyEquivalent(with: event) }

    /// VoiceOver stays on the page.
    override func isAccessibilityModal() -> Bool { !isLeaving }

    /// It comes in place of another page.
    func fadeIn() {
        alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.appear.duration
            animator().alphaValue = 1
        }
    }

    /// `isCovered`: another page comes over it, so it only has to be there until then.
    func leave(isCovered: Bool) {
        isLeaving = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Motion.appear.duration
            // An animation without a change would end at once.
            animator().alphaValue = isCovered ? 0.99 : 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.removeFromSuperview() }
        }
    }
}
