import AppKit
import QuartzCore

/// Moves many layers together. `change` puts them where they will be; each layer then goes there from where it is on the
/// screen now, all in the same time. Nothing is drawn again on the way: the render server moves
/// the layers, so the size of the photo does not matter. A second call in the middle goes on from there.
@MainActor
enum LayerMotion {
    enum Pace { case move, tint, late }

    /// The curve of a part, and the part of the time in which it moves.
    struct Timing {
        var curve: CAMediaTimingFunction
        var span = 0.0...1.0
    }

    struct Part {
        var layer: CALayer
        var keys: [String]
        var pace = Pace.move

        init(_ layer: CALayer, _ keys: String...) {
            self.layer = layer
            self.keys = keys
        }

        /// The same part on another curve.
        func on(_ pace: Pace) -> Part {
            var part = self
            part.pace = pace
            return part
        }

        static func tint(_ layer: CALayer, _ key: String) -> Part { Part(layer, key).on(.tint) }

        /// A layer that moves, changes its size and fades.
        static func frame(_ layer: CALayer) -> Part { Part(layer, "position", "bounds", "opacity") }
    }

    private static func name(_ key: String) -> String { "motion.\(key)" }

    static func run(
        _ parts: [Part], duration: CFTimeInterval, timing: (Pace) -> Timing, change: () -> Void,
        done: @escaping @MainActor () -> Void = {}
    ) {
        run(parts, change: change, done: done) { key, old, new, pace in
            let animation = animation(key, from: old, to: new, timing(pace))
            animation.duration = duration
            return animation
        }
    }

    /// All parts with one motion of the app.
    static func run(_ parts: [Part], _ motion: Motion, change: () -> Void) {
        run(parts, change: change, done: {}) { key, old, new, _ in motion.layer(key, from: old, to: new) }
    }

    private static func run(
        _ parts: [Part], change: () -> Void, done: @escaping @MainActor () -> Void,
        animation: (String, Any?, Any?, Pace) -> CAAnimation
    ) {
        let from = parts.map { part in
            let shown = part.layer.presentation() ?? part.layer
            return part.keys.map { shown.value(forKeyPath: $0) }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { MainActor.assumeIsolated(done) }
        change()
        for (part, old) in zip(parts, from) {
            for (key, old) in zip(part.keys, old) {
                let new = part.layer.value(forKeyPath: key)
                part.layer.removeAnimation(forKey: name(key))
                guard !isSame(old, new) else { continue }
                part.layer.add(animation(key, old, new, part.pace), forKey: name(key))
            }
        }
        CATransaction.commit()
    }

    private static func animation(_ key: String, from old: Any?, to new: Any?, _ timing: Timing) -> CAPropertyAnimation {
        guard timing.span != 0...1, let old, let new else {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = old
            animation.toValue = new
            animation.timingFunction = timing.curve
            return animation
        }
        let animation = CAKeyframeAnimation(keyPath: key)
        animation.values = [old, old, new, new]
        animation.keyTimes = [0, timing.span.lowerBound, timing.span.upperBound, 1].map { NSNumber(value: $0) }
        animation.timingFunctions = [timing.curve, timing.curve, timing.curve]
        return animation
    }

    /// Everything is where it will be, at once.
    static func stop(_ parts: [Part]) {
        for part in parts {
            for key in part.keys { part.layer.removeAnimation(forKey: name(key)) }
        }
    }

    /// Changes layers without any movement.
    static func still(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    private static func isSame(_ a: Any?, _ b: Any?) -> Bool {
        guard let a = a as AnyObject?, let b = b as AnyObject? else { return a == nil && b == nil }
        return CFEqual(a, b)
    }
}

extension NSColor {
    /// The colour between this one (0) and `other` (1).
    func mixed(with other: NSColor, _ part: CGFloat) -> CGColor {
        let a = usingColorSpace(.sRGB) ?? self, b = other.usingColorSpace(.sRGB) ?? other
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * part }
        return CGColor(
            srgbRed: mix(a.redComponent, b.redComponent), green: mix(a.greenComponent, b.greenComponent),
            blue: mix(a.blueComponent, b.blueComponent), alpha: mix(a.alphaComponent, b.alphaComponent))
    }

    /// The colour of a light or dark view, as it is now.
    func resolved(for appearance: NSAppearance) -> NSColor {
        var colour = self
        appearance.performAsCurrentDrawingAppearance { colour = usingColorSpace(.sRGB) ?? self }
        return colour
    }
}

extension Glyph {
    /// The glyph as a picture for the mask of a layer: a colour under it can move like every other layer colour.
    func maskPicture(size: CGFloat, scale: CGFloat = 3) -> CGImage? {
        let pixels = Int((size * scale).rounded())
        guard let image = nsImage, let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        return context.makeImage()
    }
}
