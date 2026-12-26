import AppKit
import QuartzCore

// MARK: - The photos glide to their new places

/// What a tile does when the grid is laid out again. Pure, for tests. The frames are in the visible area.
enum GridGlide: Equatable {
    case stays
    case glides(from: CGRect)
    /// It was not near, or it goes to the other end of another row: it would fly across the photos.
    case fades

    /// A photo that goes further to the side than this part of the grid fades.
    static let farthest: CGFloat = 0.36

    static func way(from old: CGRect?, to new: CGRect, gridWidth: CGFloat) -> GridGlide {
        guard let old else { return .fades }
        if abs(old.minX - new.minX) < 0.5, abs(old.minY - new.minY) < 0.5, abs(old.width - new.width) < 0.5,
           abs(old.height - new.height) < 0.5 { return .stays }
        return abs(old.midX - new.midX) > gridWidth * farthest ? .fades : .glides(from: old)
    }

    /// The transform that puts a layer of the size of `new` over `old`. `anchor` is the layer's anchor point.
    static func transform(from old: CGRect, to new: CGRect, anchor: CGPoint) -> CATransform3D {
        guard new.width > 0, new.height > 0 else { return CATransform3DIdentity }
        let scale = CATransform3DMakeScale(old.width / new.width, old.height / new.height, 1)
        let move = CATransform3DMakeTranslation(
            old.minX - new.minX + anchor.x * (old.width - new.width), old.minY - new.minY + anchor.y * (old.height - new.height), 0)
        return CATransform3DConcat(scale, move)
    }
}

extension LibraryViewController {
    /// Where the photos near the visible area are, as the user sees them, and the pictures on the screen.
    private struct Places {
        var frames: [Int64: CGRect] = [:]
        var pictures: [Int64: CGImage] = [:]
    }

    private func places() -> Places {
        let visible = scrollView.documentVisibleRect
        var places = Places()
        let near = layout.items(in: visible.insetBy(dx: 0, dy: -visible.height)).clamped(to: content.assets.indices)
        for item in near {
            guard let id = content.assets[item].id, let frame = layout.frame(of: item) else { continue }
            places.frames[id] = frame.offsetBy(dx: -visible.minX, dy: -visible.minY)
        }
        for case let cell as PhotoCell in gridView.visibleItems() {
            guard let item = gridView.indexPath(for: cell)?.item, content.assets.indices.contains(item),
                  let id = content.assets[item].id, let layer = cell.view.layer else { continue }
            places.pictures[id] = cell.shownPicture?.image
            // Still on its way from the change before: it goes on from there.
            if layer.animation(forKey: Self.glideKey) != nil, let shown = layer.presentation()?.transform,
               let frame = places.frames[id] {
                places.frames[id] = Self.apply(shown, to: frame, anchor: layer.anchorPoint)
            }
        }
        return places
    }

    private static let glideKey = "glide"

    private static func apply(_ transform: CATransform3D, to frame: CGRect, anchor: CGPoint) -> CGRect {
        let size = CGSize(width: frame.width * transform.m11, height: frame.height * transform.m22)
        return CGRect(
            x: frame.minX + transform.m41 - anchor.x * (size.width - frame.width),
            y: frame.minY + transform.m42 - anchor.y * (size.height - frame.height), width: size.width, height: size.height)
    }

    /// `change` lays the grid out again; the photos glide from where they were. One that is not there any more gets smaller
    /// and fades. With Reduce Motion nothing moves: what is new in its place fades in.
    func glide(_ change: () -> Void) {
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor, let ground = gridView.layer else { return change() }
        let old = places()
        change()
        view.layoutSubtreeIfNeeded()
        gridView.layoutSubtreeIfNeeded()
        let visible = scrollView.documentVisibleRect, reduced = Motion.isReduced
        var left = Set(old.pictures.keys)
        for case let cell as PhotoCell in gridView.visibleItems() {
            guard let item = gridView.indexPath(for: cell)?.item, content.assets.indices.contains(item),
                  let id = content.assets[item].id, let frame = layout.frame(of: item), let layer = cell.view.layer
            else { continue }
            left.remove(id)
            let new = frame.offsetBy(dx: -visible.minX, dy: -visible.minY)
            layer.removeAnimation(forKey: Self.glideKey)
            switch GridGlide.way(from: old.frames[id], to: new, gridWidth: visible.width) {
            case .stays: break
            case .glides(let from) where !reduced:
                let start = NSValue(caTransform3D: GridGlide.transform(from: from, to: new, anchor: layer.anchorPoint))
                let end = NSValue(caTransform3D: CATransform3DIdentity)
                layer.add(Motion.move.layer("transform", from: start, to: end), forKey: Self.glideKey)
            case .glides, .fades:
                layer.add(Motion.appear.layer("opacity", from: 0, to: 1), forKey: "appear")
            }
        }
        for id in left where !content.assets.contains(where: { $0.id == id }) {
            guard let frame = old.frames[id], let picture = old.pictures[id] else { continue }
            leave(picture, from: frame.offsetBy(dx: visible.minX, dy: visible.minY), on: ground, reduced: reduced)
        }
    }

    private func leave(_ picture: CGImage, from frame: CGRect, on ground: CALayer, reduced: Bool) {
        let layer = CALayer()
        layer.contents = picture
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.zPosition = 1
        layer.opacity = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = frame
        ground.addSublayer(layer)
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { layer.removeFromSuperlayer() } }
        layer.add(Motion.appear.layer("opacity", from: 1, to: 0), forKey: "opacity")
        if !reduced { layer.add(Motion.appear.layer("transform.scale", from: 1, to: 0.82), forKey: "scale") }
        CATransaction.commit()
    }
}
