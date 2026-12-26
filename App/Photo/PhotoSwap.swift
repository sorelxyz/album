import AppKit
import QuartzCore

/// One photo of the page goes and another one comes in its place: a photo that was deleted, and the way back of its Undo. The
/// deleted one gets smaller and fades (`Side.small`), the one after it comes in from its side, and Undo does the same the other
/// way round. With Reduce Motion both only fade.
///
/// The one that goes is a copy over the page, so nothing waits: the page belongs to the next photo from the first moment.
@MainActor
final class PhotoSwap {
    /// Where a photo is when it is not on the page.
    enum Side: CaseIterable {
        case small, left, right

        /// So much of its size is left when a photo fades.
        static let smallest = 0.82
        static let distance: CGFloat = 48

        /// The place of a photo in a view of this size, with the anchor of the layer.
        func transform(in size: CGSize, anchor: CGPoint) -> CATransform3D {
            switch self {
            case .small:
                let middle = CGPoint(x: size.width * (0.5 - anchor.x), y: size.height * (0.5 - anchor.y))
                let scale = CATransform3DMakeScale(Self.smallest, Self.smallest, 1)
                return CATransform3DConcat(
                    CATransform3DConcat(CATransform3DMakeTranslation(-middle.x, -middle.y, 0), scale),
                    CATransform3DMakeTranslation(middle.x, middle.y, 0))
            case .left: return CATransform3DMakeTranslation(-Self.distance, 0, 0)
            case .right: return CATransform3DMakeTranslation(Self.distance, 0, 0)
            }
        }
    }

    private weak var page: PhotoViewController?
    /// The photo that goes.
    private(set) var leaving: NSView?
    private var loop: ObservationLoop?
    private var patience: Task<Void, Never>?
    /// A photo without a picture does not come later than this.
    var longest = Duration.milliseconds(600)
    private var number = 0
    private var hasNext = false
    /// The page shows no photo: the next one is not read yet.
    var isWaiting: Bool { loop != nil }

    init(page: PhotoViewController) { self.page = page }

    /// Call it before the page shows the other photo.
    /// - Parameters:
    ///   - from: the side of the photo that comes. It is the one that the page has when its picture is read: the user can step
    ///     on before that.
    ///   - to: the side of the photo on the page.
    func start(from: Side, leavingTo to: Side) {
        guard let page else { return }
        leave(to)
        page.imageView.alphaValue = 0
        hasNext = false
        let old = page.state.assetID
        loop = ObservationLoop { [weak self, weak page] in
            guard let self, let page else { return }
            if page.state.assetID != old { hasNext = true }
            // An old picture stays on the page until the next one is read.
            if hasNext, page.shownPicture != nil { come(from) }
        }
        patience = Task { [longest, weak self] in
            try? await Task.sleep(for: longest)
            if !Task.isCancelled { self?.come(from) }
        }
    }

    /// Everything is in its place now.
    func finish() {
        stopWaiting()
        leaving?.removeFromSuperview()
        leaving = nil
        page?.imageView.layer?.removeAnimation(forKey: Self.key)
        page?.imageView.alphaValue = 1
    }

    // MARK: Parts

    private static let key = "swap"

    private func stopWaiting() {
        loop?.cancel()
        loop = nil
        patience?.cancel()
        patience = nil
    }

    /// The photo of the page goes, as it is on the screen now. A photo that still comes turns around.
    private func leave(_ side: Side) {
        guard let page, let layer = page.imageView.layer else { return }
        stopWaiting()
        leaving?.removeFromSuperview()
        leaving = nil
        let moving = layer.animation(forKey: Self.key) != nil ? layer.presentation() : nil
        let start = moving.map { ($0.transform, Double($0.opacity)) } ?? (CATransform3DIdentity, page.imageView.alphaValue)
        layer.removeAnimation(forKey: Self.key)
        guard let picture = page.imageView.image, let below = page.controlsHost else { return }
        let copy = LeavingPhoto(picture, of: page.imageView)
        page.view.addSubview(copy, positioned: .below, relativeTo: below)
        page.view.layoutSubtreeIfNeeded()
        leaving = copy
        guard let photo = copy.layer else { return }
        photo.opacity = 0
        number += 1
        let number = number
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, number == self.number else { return }
                self.leaving?.removeFromSuperview()
                self.leaving = nil
            }
        }
        photo.add(
            Self.motion(
                from: start, to: (side.transform(in: copy.frame.size, anchor: photo.anchorPoint), 0),
                fade: Motion.isReduced ? .vanish : .appear),
            forKey: Self.key)
        CATransaction.commit()
    }

    private func come(_ side: Side) {
        guard let page, let layer = page.imageView.layer else { return }
        stopWaiting()
        page.imageView.alphaValue = 1
        let start = side.transform(in: page.imageView.frame.size, anchor: layer.anchorPoint)
        layer.add(Self.motion(from: (start, 0), to: (CATransform3DIdentity, 1), fade: .appear), forKey: Self.key)
    }

    private static func motion(
        from: (place: CATransform3D, opacity: Double), to: (place: CATransform3D, opacity: Double), fade: Motion
    ) -> CAAnimation {
        let opacity = fade.layer("opacity", from: from.opacity, to: to.opacity)
        opacity.fillMode = .both
        let group = CAAnimationGroup()
        group.animations = [opacity]
        group.duration = opacity.duration
        if !Motion.isReduced {
            let place = Motion.move.layer("transform", from: NSValue(caTransform3D: from.place), to: NSValue(caTransform3D: to.place))
            group.animations?.append(place)
            group.duration = place.duration
        }
        return group
    }
}

/// A copy of the photo of the page, in the same place, also when it is zoomed.
private final class LeavingPhoto: NSView {
    init(_ picture: CGImage, of photo: ZoomPhotoView) {
        super.init(frame: photo.frame)
        wantsLayer = true
        layer?.masksToBounds = true
        let copy = CALayer(), place = photo.zoom.imageFrame
        copy.contents = picture
        copy.contentsGravity = .resizeAspect
        copy.minificationFilter = .trilinear
        copy.frame = photo.zoom.canZoom
            ? CGRect(x: place.minX, y: bounds.height - place.maxY, width: place.width, height: place.height) : bounds
        layer?.addSublayer(copy)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
