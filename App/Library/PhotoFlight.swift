import AppKit
import QuartzCore
import SwiftUI

/// Where a photo is between its tile and its page, in the window with y down: all of it, and the part that shows. A tile cuts the
/// photo at its sides, and the grid cuts the tiles at its edge.
struct FlightPlace: Equatable {
    var visible: CGRect
    var picture: CGRect

    /// Less of a tile than this is no tile to fly to.
    static let leastVisible: CGFloat = 12

    /// On a tile of the grid; nil when the tile is not on the screen.
    static func tile(_ tile: CGRect, in grid: CGRect, picture: CGSize) -> FlightPlace? {
        let visible = tile.intersection(grid)
        guard !visible.isNull, visible.width >= leastVisible, visible.height >= leastVisible, picture.width > 0, picture.height > 0
        else { return nil }
        let scale = max(tile.width / picture.width, tile.height / picture.height)
        let size = CGSize(width: picture.width * scale, height: picture.height * scale)
        return FlightPlace(
            visible: visible,
            picture: CGRect(x: tile.midX - size.width / 2, y: tile.midY - size.height / 2, width: size.width, height: size.height))
    }

    /// On its page: `photo` can be larger than its area while it is zoomed.
    static func page(_ photo: CGRect, in area: CGRect) -> FlightPlace? {
        let visible = photo.intersection(area)
        guard !visible.isNull, !visible.isEmpty else { return nil }
        return FlightPlace(visible: visible, picture: photo)
    }

    /// The whole of a photo of this shape in the middle of an area.
    static func fit(_ picture: CGSize, in area: CGRect) -> CGRect {
        guard picture.width > 0, picture.height > 0, area.width > 0, area.height > 0 else { return .zero }
        let scale = min(area.width / picture.width, area.height / picture.height)
        let size = CGSize(width: picture.width * scale, height: picture.height * scale)
        return CGRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The numbers of the place, to go through the way between two places.
    private var parts: [CGFloat] {
        [visible.minX, visible.minY, visible.width, visible.height, picture.minX, picture.minY, picture.width, picture.height]
    }

    func isNear(_ other: FlightPlace) -> Bool { zip(parts, other.parts).allSatisfy { abs($0 - $1) < 0.5 } }

    /// The place at a part of the way to another one. A spring can go a little further than the whole way.
    func toward(_ end: FlightPlace, _ part: CGFloat) -> FlightPlace {
        let p = zip(parts, end.parts).map { $0 + ($1 - $0) * part }
        return FlightPlace(
            visible: CGRect(x: p[0], y: p[1], width: max(p[2], 0), height: max(p[3], 0)),
            picture: CGRect(x: p[4], y: p[5], width: max(p[6], 0), height: max(p[7], 0)))
    }

    /// `speed` is in ways from `start` to `end` each second. The same speed on the way from here to `next`: a photo that is
    /// turned around first stops, and one that gets a new end goes on.
    func speed(_ speed: Double, from start: FlightPlace, to end: FlightPlace, next: FlightPlace) -> Double {
        let old = zip(start.parts, end.parts).map { $1 - $0 }, new = zip(parts, next.parts).map { $1 - $0 }
        let length = new.reduce(0) { $0 + $1 * $1 }
        guard length > 1 else { return 0 }
        return speed * Double(zip(old, new).reduce(0) { $0 + $1.0 * $1.1 } / length)
    }
}

extension Motion {
    /// The spring of the curve; nil when it has none.
    var spring: Spring? {
        if case .spring(let bounce) = curve { Spring(duration: duration, bounce: bounce) } else { nil }
    }
}

/// One way with the time that it takes: the same curve as the layer animations of `Motion`, so that a motion can turn around
/// from where it is and with the speed that it has.
struct FlightClock {
    var motion: Motion
    /// The speed at the start, in whole ways each second.
    var speed = 0.0
    var began = CACurrentMediaTime()

    func part(at time: CFTimeInterval) -> Double {
        let time = max(time - began, 0)
        return motion.spring?.value(target: 1, initialVelocity: speed, time: time)
            ?? UnitCurve.easeOut.value(at: min(time / motion.duration, 1))
    }

    func speed(at time: CFTimeInterval) -> Double {
        motion.spring?.velocity(target: 1, initialVelocity: speed, time: max(time - began, 0)) ?? 0
    }

    /// Until nothing is to be seen of the motion any more.
    var length: Double { motion.spring?.settlingDuration(target: 1, initialVelocity: speed, epsilon: 0.001) ?? motion.duration }

    func animation(_ keyPath: String, from: Any?, to: Any?) -> CABasicAnimation {
        let animation = motion.layer(keyPath, from: from, to: to)
        if let spring = animation as? CASpringAnimation, speed != 0 {
            spring.initialVelocity = speed
            spring.duration = spring.settlingDuration
        }
        return animation
    }
}

/// The copy of a photo on its way between its tile and its page, over both of them. It takes no clicks.
final class PhotoFlight: NSView {
    /// The top left corner of the window. The copy is placed from there, so a new size of the window moves it with the pages.
    private let corner = CALayer()
    private let clip = CALayer()
    private let copy = CALayer()
    private(set) var picture: CGImage
    private(set) var start: FlightPlace
    private(set) var end: FlightPlace
    private(set) var clock = FlightClock(motion: .open)

    init(_ picture: CGImage, at place: FlightPlace) {
        self.picture = picture
        (start, end) = (place, place)
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
        clip.masksToBounds = true
        copy.contents = picture
        copy.contentsGravity = .resize
        copy.minificationFilter = .trilinear
        clip.addSublayer(copy)
        corner.addSublayer(clip)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard let superview else { return }
        frame = superview.bounds
        layer?.addSublayer(corner)
        still { put(start) }
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        still { corner.position = CGPoint(x: 0, y: size.height) }
    }

    /// The same photo, sharper.
    func show(_ new: CGImage) {
        guard new !== picture, new.width > picture.width else { return }
        picture = new
        still { copy.contents = new }
    }

    /// Where the copy is now.
    var place: FlightPlace { start.toward(end, clock.part(at: CACurrentMediaTime())) }

    /// Goes there from where it is, and with the speed that it has.
    func fly(to next: FlightPlace, _ motion: Motion) {
        let now = CACurrentMediaTime(), here = place
        let speed = start == end ? 0 : here.speed(clock.speed(at: now), from: start, to: end, next: next)
        (start, end, clock) = (here, next, FlightClock(motion: motion, speed: speed, began: now))
        let old = layers(here), new = layers(next)
        still { put(next) }
        for (layer, key, from, to) in [
            (clip, "position", old.clip.position, new.clip.position), (copy, "position", old.copy.position, new.copy.position),
        ] { layer.add(clock.animation(key, from: from, to: to), forKey: key) }
        for (layer, from, to) in [(clip, old.clip.size, new.clip.size), (copy, old.copy.size, new.copy.size)] {
            layer.add(clock.animation("bounds.size", from: from, to: to), forKey: "size")
        }
    }

    /// The layers count y up, from the corner.
    private func layers(
        _ place: FlightPlace
    ) -> (clip: (position: CGPoint, size: CGSize), copy: (position: CGPoint, size: CGSize)) {
        let (visible, picture) = (place.visible, place.picture)
        return (
            (CGPoint(x: visible.midX, y: -visible.midY), visible.size),
            (CGPoint(x: picture.midX - visible.minX, y: visible.maxY - picture.midY), picture.size)
        )
    }

    private func put(_ place: FlightPlace) {
        let new = layers(place)
        (clip.position, clip.bounds.size) = new.clip
        (copy.position, copy.bounds.size) = new.copy
    }

    private func still(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
