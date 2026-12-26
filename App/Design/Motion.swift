import AppKit
import SwiftUI

/// Every timing of the app: `docs/design/first-run-and-motion.md`, section 1. Each value exists for SwiftUI
/// (`Motion.move.animation`) and for a layer (`Motion.move.layer("position", …)`), so the two halves of one motion stay together.
struct Motion: Sendable {
    enum Curve: Sendable, Equatable {
        case easeOut, easeInOut
        case spring(bounce: Double)
    }

    let seconds: Double
    let curve: Curve

    /// Hover, press, ticks.
    static let touch = Motion(seconds: 0.12, curve: .easeOut)
    /// Something comes where it stands.
    static let appear = Motion(seconds: 0.18, curve: .easeOut)
    /// Something goes where it stands.
    static let vanish = Motion(seconds: 0.12, curve: .easeOut)
    /// A thing goes to another place.
    static let move = Motion(seconds: 0.32, curve: .spring(bounce: 0))
    /// A thing grows into a bigger one.
    static let open = Motion(seconds: 0.42, curve: .spring(bounce: 0.08))
    /// A small thing flies or pops.
    static let toss = Motion(seconds: 0.36, curve: .spring(bounce: 0.15))
    /// A state that ends.
    static let slow = Motion(seconds: 0.8, curve: .easeInOut)

    /// The user asked macOS for less motion. In a SwiftUI view use `\.accessibilityReduceMotion`, which follows a change.
    @MainActor static var isReduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Debug builds: `ROLL_DEV_SLOW=5` makes every motion five times slower, to look at the moments of it.
    static let slowness = DevLaunchOptions.motionSlowness

    var duration: Double { seconds * Self.slowness }

    var animation: Animation {
        switch curve {
        case .easeOut: .easeOut(duration: duration)
        case .easeInOut: .easeInOut(duration: duration)
        case .spring(let bounce): .spring(duration: duration, bounce: bounce)
        }
    }

    /// The animation, or `appear` when the user wants less motion: a change of the place is then a change of the opacity.
    func animation(reduced: Bool) -> Animation { reduced ? Self.appear.animation : animation }

    /// The same motion for a layer. A spring runs until it rests, so it is a little longer than `duration`.
    func layer(_ keyPath: String, from: Any?, to: Any?) -> CABasicAnimation {
        let animation: CABasicAnimation
        switch curve {
        case .spring(let bounce):
            let spring = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
            spring.duration = spring.settlingDuration
            animation = spring
        case .easeOut, .easeInOut:
            animation = CABasicAnimation()
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: curve == .easeOut ? .easeOut : .easeInEaseOut)
        }
        animation.keyPath = keyPath
        animation.fromValue = from
        animation.toValue = to
        return animation
    }
}
