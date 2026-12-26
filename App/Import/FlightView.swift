import AppKit

/// Shows a photo while the mouse drags it and while it flies into its pile, over everything else in the one-by-one
/// view. It takes no clicks.
///
/// Frames come with y down, as in `PilesLayout`; the layers count y up.
final class FlightView: NSView {
    static let flight: TimeInterval = 0.26
    static let springBack: TimeInterval = 0.2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// A copy of the photo exactly over the photo.
    func lift(_ image: CGImage, frame: CGRect) -> CALayer {
        let copy = CALayer()
        copy.contents = image
        copy.contentsGravity = .resizeAspectFill
        copy.minificationFilter = .trilinear
        copy.masksToBounds = true
        copy.allowsEdgeAntialiasing = true
        without { place(copy, frame) }
        layer?.addSublayer(copy)
        return copy
    }

    func move(_ copy: CALayer, _ thrown: PhotoThrow) {
        without {
            let shift = CATransform3DMakeTranslation(thrown.translation.width, -thrown.translation.height, 0)
            copy.transform = CATransform3DRotate(shift, -thrown.degrees * .pi / 180, 0, 0, 1)
        }
    }

    /// The photo goes back to its place; then `done` shows the real one.
    func putBack(_ copy: CALayer, done: @escaping @MainActor () -> Void) {
        animate(Self.springBack, .init(name: .easeOut), copy, done) { copy.transform = CATransform3DIdentity }
    }

    /// The photo flies into its pile, or fades away where it is when the user wants less motion.
    func land(_ copy: CALayer, in stack: CGRect, reducedMotion: Bool, done: @escaping @MainActor () -> Void) {
        guard !reducedMotion else {
            return animate(Self.springBack, .init(name: .easeOut), copy, done) { copy.opacity = 0 }
        }
        animate(Self.flight, .init(controlPoints: 0.4, 0.1, 0.3, 1), copy, done) {
            copy.transform = CATransform3DIdentity
            place(copy, stack)
            copy.opacity = 0.7
        }
    }

    private func place(_ copy: CALayer, _ frame: CGRect) {
        copy.bounds = CGRect(origin: .zero, size: frame.size)
        copy.position = CGPoint(x: frame.midX, y: bounds.height - frame.midY)
    }

    private func without(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    private func animate(
        _ duration: TimeInterval, _ timing: CAMediaTimingFunction, _ copy: CALayer, _ done: @escaping @MainActor () -> Void,
        _ change: () -> Void
    ) {
        // A new layer has no picture on screen yet, and without one nothing moves.
        CATransaction.flush()
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(timing)
        CATransaction.setCompletionBlock {
            MainActor.assumeIsolated {
                copy.removeFromSuperlayer()
                done()
            }
        }
        change()
        CATransaction.commit()
    }
}
