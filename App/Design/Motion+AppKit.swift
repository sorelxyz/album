import AppKit

extension Motion {
    /// The motion for what only an AppKit animator can change, such as a constraint: at once when the user wants less motion.
    @MainActor
    func animate(reduced: Bool = Motion.isReduced, _ changes: () -> Void) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduced ? 0 : duration
            context.timingFunction = timing
            changes()
        }
    }

    /// An animator has no springs. For one without a bounce this curve is less than 2 % away from it.
    var timing: CAMediaTimingFunction {
        switch curve {
        case .easeOut: CAMediaTimingFunction(name: .easeOut)
        case .easeInOut: CAMediaTimingFunction(name: .easeInEaseOut)
        case .spring: CAMediaTimingFunction(controlPoints: 0.2, 0.1, 0.25, 1)
        }
    }
}
