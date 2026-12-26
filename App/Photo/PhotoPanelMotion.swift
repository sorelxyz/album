import AppKit

/// The panel comes in from the right of the window, or goes back there, and the photo makes room for it in the same motion
/// (`Motion.move`). The page has its new layout at once, so the next click and the next key work. Only the layers go there
/// from where they are on the screen: nothing is rendered on the way, and a second call in the middle turns the motion around.
@MainActor
final class PhotoPanelMotion {
    private static let name = "panel"

    private let photo: ZoomPhotoView
    /// What lies over the photo with the same frame, and must stay on it: the crop, the marks, the masks, a video.
    private let overlays: [NSView]
    private let panel: NSView
    private(set) var isRunning = false
    /// The shape of the photo that the motion goes to.
    private var contentSize = CGSize.zero
    private var pageSize = CGSize.zero
    private var opens = false
    /// The end of an older motion does nothing.
    private var number = 0
    private var done: () -> Void = {}
    var reducesMotion: () -> Bool = { Motion.isReduced }

    init(photo: ZoomPhotoView, overlays: [NSView], panel: NSView) {
        (self.photo, self.overlays, self.panel) = (photo, overlays, panel)
    }

    /// - Parameters:
    ///   - opens: the panel comes; else it goes, and what it shows must stay until `done`.
    ///   - change: gives the page its new layout, at once.
    func run(opens: Bool, change: () -> Void, done: @escaping () -> Void) {
        guard let page = photo.superview, page.window != nil else {
            change()
            return done()
        }
        if reducesMotion() {
            stop()
            let fade = CATransition()
            fade.type = .fade
            fade.duration = Motion.appear.duration
            page.layer?.add(fade, forKey: Self.name)
            change()
            return done()
        }
        let start = panel.isHidden ? Theme.panelWidth : Self.shown(panel.layer)?.value(forKeyPath: Self.sideways) as? CGFloat ?? 0
        if opens { panel.isHidden = false }
        (self.opens, self.done) = (opens, done)
        go(change)
        let end = opens ? 0 : Theme.panelWidth
        let slide = Motion.move.layer(Self.sideways, from: start, to: end)
        // It stays outside until it is hidden.
        (slide.fillMode, slide.isRemovedOnCompletion) = (.forwards, false)
        panel.layer?.add(slide, forKey: Self.name)
    }

    /// The photo got another shape on the way, as in crop mode: it goes on to the new one.
    func follow() {
        guard isRunning, photo.zoom.contentSize != contentSize else { return }
        go {}
    }

    /// The window has another size now: the motion has no place to go to.
    func pageResized() {
        if isRunning, photo.superview?.bounds.size != pageSize { stop() }
    }

    /// Everything is where it will be.
    func stop() {
        guard isRunning else { return }
        for layer in [photo.layer, photo.photoLayer, panel.layer] + overlays.map(\.layer) {
            for key in layer?.animationKeys() ?? [] where key.hasPrefix(Self.name) { layer?.removeAnimation(forKey: key) }
        }
        finish()
    }

    private func finish() {
        number += 1
        isRunning = false
        panel.layer?.removeAnimation(forKey: Self.name)
        let done = done
        self.done = {}
        done()
    }

    // MARK: Layers

    private static let sideways = "transform.translation.x"

    private static func shown(_ layer: CALayer?) -> CALayer? { layer?.presentation() ?? layer }

    /// The area of the photo in the page, and the photo in that area, as they are on the screen or as they will be.
    private func places(onScreen: Bool) -> (area: CGRect, photo: CGRect)? {
        guard let area = onScreen ? Self.shown(photo.layer) : photo.layer,
              let picture = onScreen ? Self.shown(photo.photoLayer) : photo.photoLayer
        else { return nil }
        return (area.frame, AIScreenLayout.fit(photo.zoom.contentSize, in: picture.frame))
    }

    private func go(_ change: () -> Void) {
        let before = places(onScreen: true)
        number += 1
        let this = number
        isRunning = true
        pageSize = photo.superview?.bounds.size ?? .zero
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        contentSize = photo.zoom.contentSize
        CATransaction.commit()
        guard let before, let after = places(onScreen: false) else { return finish() }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                if let self, self.number == this { self.finish() }
            }
        }
        move(photo.layer, from: before.area, to: after.area)
        if after.photo.width > 0 {
            move(photo.photoLayer, from: before.photo, to: after.photo)
            let shown = before.photo.offsetBy(dx: before.area.minX, dy: before.area.minY)
            let target = after.photo.offsetBy(dx: after.area.minX, dy: after.area.minY)
            for case let layer? in overlays.map(\.layer) {
                let start = CATransform3DMakeAffineTransform(Self.transform(target, onto: shown, around: layer.position))
                layer.add(
                    Motion.move.layer(
                        "transform", from: NSValue(caTransform3D: start), to: NSValue(caTransform3D: CATransform3DIdentity)),
                    forKey: Self.name)
            }
        }
        // The motion of the panel ends with these.
        CATransaction.commit()
    }

    private func move(_ layer: CALayer?, from old: CGRect, to new: CGRect) {
        guard let layer else { return }
        func position(_ rect: CGRect) -> NSValue {
            NSValue(point: CGPoint(x: rect.minX + layer.anchorPoint.x * rect.width, y: rect.minY + layer.anchorPoint.y * rect.height))
        }
        func bounds(_ rect: CGRect) -> NSValue { NSValue(rect: CGRect(origin: .zero, size: rect.size)) }
        layer.add(Motion.move.layer("position", from: position(old), to: position(new)), forKey: "\(Self.name).position")
        layer.add(Motion.move.layer("bounds", from: bounds(old), to: bounds(new)), forKey: "\(Self.name).bounds")
    }

    /// The change of a layer at `position` that puts what is in `rect` onto `other`, which has the same shape.
    static func transform(_ rect: CGRect, onto other: CGRect, around position: CGPoint) -> CGAffineTransform {
        let scale = rect.width > 0 ? other.width / rect.width : 1
        return CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale, tx: other.minX - position.x - scale * (rect.minX - position.x),
            ty: other.minY - position.y - scale * (rect.minY - position.y))
    }
}
