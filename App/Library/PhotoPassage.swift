import AppKit
import QuartzCore

/// The way into the page of a photo and out of it. The photo grows out of its tile and goes back into it (`PhotoFlight`), and the
/// page fades over the grid with it. Without a tile on the screen (another month after stepping on, a deep link, a video), and
/// with Reduce Motion, the page only fades.
///
/// Nothing waits for it: the page has the keys from the first moment, and the grid has them as soon as the page leaves. Each
/// way can turn around in the middle.
@MainActor
final class PhotoPassage {
    let page: PhotoViewController
    private let root: NSView
    private weak var library: LibraryViewController?
    private var flight: PhotoFlight?
    /// The photo that flies.
    private var assetID: Int64

    /// How much of the page is to be seen.
    private var fade = (from: 0.0, to: 1.0)
    private var fadeClock = FlightClock(motion: .open)
    private var end: Task<Void, Never>?
    private var loop: ObservationLoop?

    /// - Parameter root: the window. The page and the photo that flies are in it.
    init(page: PhotoViewController, in root: NSView) {
        (self.page, self.root) = (page, root)
        assetID = page.state.assetID
    }

    // MARK: In

    /// - Parameters:
    ///   - library: the grid below, when the photo was opened from it.
    ///   - before: the page that is still on its way out. When it has the same photo, the photo turns around.
    ///   - done: nothing of the grid is to be seen any more.
    func open(from library: LibraryViewController?, after before: PhotoPassage?, done: @escaping @MainActor () -> Void) {
        self.library = library
        let turns = before?.assetID == assetID ? before?.flight : nil
        let seen = turns == nil ? 0 : before?.seen ?? 0
        root.layoutSubtreeIfNeeded()
        let tile = Motion.isReduced ? nil : library?.flightTile(of: assetID, in: root)
        before?.finish()
        guard let start = turns?.place ?? tile?.place, let picture = turns?.picture ?? tile?.picture,
              let place = place(of: picture, hasRow: library?.hasGroup(assetID) == true)
        else {
            show(from: seen, to: 1, .appear)
            return after(fadeClock.length, done)
        }
        let flight = PhotoFlight(picture, at: start)
        root.addSubview(flight, positioned: .above, relativeTo: page.view)
        self.flight = flight
        library?.away = assetID
        page.imageView.alphaValue = 0
        flight.fly(to: place, .open)
        show(from: seen, to: 1, .open)
        // The motion begins now, also when the page takes a moment for its first picture.
        CATransaction.flush()
        page.onPlaceChange = { [weak self] in self?.follow() }
        loop = ObservationLoop { [weak self] in self?.follow() }
        after(flight.clock.length) { [weak self] in
            done()
            self?.land()
        }
    }

    /// The page can change while the photo comes: its panel opens, its sharp picture is here.
    private func follow() {
        guard let flight, !page.isLeaving else { return }
        let state = page.state
        _ = page.environment.shell.messagePlace
        // The user does something else with the photo already.
        guard state.assetID == assetID, !state.isAlone, !page.ai.isOpen, state.edit?.holdsPhoto != true, page.imageView.zoom.isFit
        else { return drop() }
        guard state.details?.asset.id == assetID else { return }
        if let picture = page.shownPicture { flight.show(picture) }
        if let place = place(of: flight.picture), !place.isNear(flight.end) { flight.fly(to: place, .open) }
        if waitsForPicture, page.shownPicture != nil { drop() }
    }

    private var waitsForPicture = false

    /// The copy goes when the page has the photo: at once, or when its picture is read.
    private func land() {
        guard flight != nil else { return }
        if page.shownPicture != nil { return drop() }
        waitsForPicture = true
        after(3) { [weak self] in self?.drop() }
    }

    /// Shows the photo of the page in the place of the copy.
    private func drop() {
        loop?.cancel()
        loop = nil
        page.onPlaceChange = nil
        // After a delete the page still has the picture of the deleted photo.
        if !page.swap.isWaiting { page.imageView.alphaValue = 1 }
        flight?.removeFromSuperview()
        flight = nil
        library?.away = nil
    }

    // MARK: Out

    /// The page leaves. It takes no keys and no clicks from now on.
    /// - Parameter library: the grid that shows again, when it is the one with the photo.
    func close(to library: LibraryViewController?, done: @escaping @MainActor () -> Void) {
        let isBlack = page.state.isAlone || page.ai.isOpen
        let seen = seen
        if assetID != page.state.assetID { drop() }
        page.leave()
        // From black there is no way back that would not blink.
        guard !isBlack else { return finish(done) }
        loop?.cancel()
        page.onPlaceChange = nil
        assetID = page.state.assetID
        self.library = library
        root.layoutSubtreeIfNeeded()
        let tile = Motion.isReduced ? nil : library?.flightTile(of: assetID, in: root)
        // After a quick step the page has no picture yet: the one of the tile is good for the way back.
        guard let tile, let here = flight?.place ?? place(of: tile.picture) else {
            show(from: seen, to: 0, .vanish)
            flight?.alphaValue = 0
            flight?.layer?.add(Motion.vanish.layer("opacity", from: 1, to: 0), forKey: "fade")
            return after(fadeClock.length) { [weak self] in self?.finish(done) }
        }
        let photo = page.shownPicture ?? tile.picture, flight = flight ?? PhotoFlight(photo, at: here)
        if flight.superview == nil { root.addSubview(flight, positioned: .above, relativeTo: page.view) }
        self.flight = flight
        flight.show(photo)
        page.imageView.alphaValue = 0
        library?.away = assetID
        flight.fly(to: tile.place, .move)
        show(from: seen, to: 0, .move)
        after(flight.clock.length) { [weak self] in self?.finish(done) }
    }

    /// Takes the page away now.
    func finish() { finish {} }

    private func finish(_ done: @MainActor () -> Void) {
        end?.cancel()
        drop()
        page.view.removeFromSuperview()
        done()
    }

    // MARK: Parts

    private var seen: Double {
        min(max(fade.from + (fade.to - fade.from) * fadeClock.part(at: CACurrentMediaTime()), 0), 1)
    }

    private func show(from: Double, to: Double, _ motion: Motion) {
        (fade, fadeClock) = ((from, to), FlightClock(motion: motion))
        page.view.alphaValue = to
        page.view.layer?.add(motion.layer("opacity", from: from, to: to), forKey: "passage")
    }

    private func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        end?.cancel()
        end = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { body() }
        }
    }

    /// Where the page shows the photo. Before the page knows the photo: where it will show it.
    private func place(of picture: CGImage, hasRow: Bool = false) -> FlightPlace? {
        let size = CGSize(width: picture.width, height: picture.height)
        return page.photoPlace(in: root) ?? page.expectedPlace(of: size, hasRow: hasRow, in: root)
    }
}
