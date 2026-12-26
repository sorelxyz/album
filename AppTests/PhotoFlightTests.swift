import AppKit
import RollCore
import SQLite3
import SwiftUI
import XCTest

@testable import Roll

/// Where a photo starts and ends when it grows out of its tile.
final class FlightPlaceTests: XCTestCase {
    private let grid = CGRect(x: 90, y: 113, width: 1000, height: 600)
    private let photo = CGSize(width: 6000, height: 4000)

    func testATileShowsThePartOfThePhotoThatFillsIt() throws {
        // A little narrower than the photo: the sides are cut.
        let tile = CGRect(x: 200, y: 200, width: 270, height: 200)
        let place = try XCTUnwrap(FlightPlace.tile(tile, in: grid, picture: photo))
        XCTAssertEqual(place.visible, tile)
        XCTAssertEqual(place.picture, CGRect(x: 185, y: 200, width: 300, height: 200))
    }

    func testTheEdgeOfTheGridCutsATile() throws {
        let tile = CGRect(x: 200, y: 50, width: 300, height: 200)
        let place = try XCTUnwrap(FlightPlace.tile(tile, in: grid, picture: photo))
        XCTAssertEqual(place.visible, CGRect(x: 200, y: 113, width: 300, height: 137))
        XCTAssertEqual(place.picture, tile, "the photo itself is not moved")
    }

    func testATileThatIsNotOnTheScreen() {
        XCTAssertNil(FlightPlace.tile(CGRect(x: 200, y: -90, width: 300, height: 200), in: grid, picture: photo), "above")
        XCTAssertNil(FlightPlace.tile(CGRect(x: 200, y: 720, width: 300, height: 200), in: grid, picture: photo), "below")
        XCTAssertNil(FlightPlace.tile(CGRect(x: 200, y: 705, width: 300, height: 200), in: grid, picture: photo), "its last line")
        XCTAssertNil(FlightPlace.tile(CGRect(x: 200, y: 200, width: 300, height: 200), in: grid, picture: .zero), "no picture")
    }

    func testThePageShowsTheWholePhotoInTheMiddle() throws {
        let area = CGRect(x: 14, y: 68, width: 1172, height: 718)
        let fitted = FlightPlace.fit(photo, in: area)
        XCTAssertEqual(fitted.midX, area.midX, accuracy: 0.001)
        XCTAssertEqual(fitted.midY, area.midY, accuracy: 0.001)
        XCTAssertEqual(fitted.height, 718, accuracy: 0.001)
        XCTAssertEqual(fitted.width, 1077, accuracy: 0.001)
        XCTAssertEqual(FlightPlace.page(fitted, in: area)?.visible, fitted)
        // A zoomed photo goes back from the part that shows.
        let zoomed = fitted.insetBy(dx: -500, dy: -400)
        XCTAssertEqual(try XCTUnwrap(FlightPlace.page(zoomed, in: area)), FlightPlace(visible: area, picture: zoomed))
        XCTAssertNil(FlightPlace.page(.zero, in: area))
    }

    /// Escape in the middle of the opening: the photo is where it was, and its speed is the same, away from the tile.
    func testATurnKeepsThePlaceAndTheSpeed() throws {
        let small = CGRect(x: 0, y: 0, width: 100, height: 100), large = CGRect(x: 0, y: 0, width: 500, height: 500)
        let tile = FlightPlace(visible: small, picture: small), page = FlightPlace(visible: large, picture: large)
        let clock = FlightClock(motion: .open, began: 0), time = Motion.open.duration * 0.4
        let part = clock.part(at: time), here = tile.toward(page, part)
        XCTAssertEqual(here.visible.width, 100 + 400 * part, accuracy: 0.001)
        let speed = here.speed(clock.speed(at: time), from: tile, to: page, next: tile)
        XCTAssertLessThan(speed, 0, "it still goes to the page")
        XCTAssertEqual(speed * -(400 * part), clock.speed(at: time) * 400, accuracy: 0.01, "points each second")

        let back = FlightClock(motion: .move, speed: speed, began: 0)
        XCTAssertEqual(back.part(at: 0), 0, accuracy: 0.001)
        XCTAssertEqual(here.toward(tile, back.part(at: back.length)).visible.width, 100, accuracy: 2)
    }

    func testTheClockEnds() {
        for motion in [Motion.open, .move, .appear, .vanish] {
            let clock = FlightClock(motion: motion, began: 5)
            XCTAssertEqual(clock.part(at: 5), 0, accuracy: 0.001)
            XCTAssertEqual(clock.part(at: 5 + clock.length), 1, accuracy: 0.005)
            XCTAssertLessThan(clock.length, 1)
        }
    }
}

/// The copy on its way, without a page.
@MainActor
final class PhotoFlightTests: XCTestCase {
    /// The window goes to the full screen while the photo flies: the copy keeps its distance to the top of the window.
    func testTheCopyFollowsTheSizeOfTheWindow() throws {
        let picture = CGContext(
            data: nil, width: 30, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
        let small = CGRect(x: 10, y: 20, width: 30, height: 20), large = CGRect(x: 50, y: 40, width: 300, height: 200)
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let flight = PhotoFlight(picture, at: FlightPlace(visible: small, picture: small))
        root.addSubview(flight)
        flight.fly(to: FlightPlace(visible: large, picture: large), .open)
        for size in [CGSize(width: 400, height: 300), CGSize(width: 700, height: 500), CGSize(width: 360, height: 280)] {
            root.setFrameSize(size)
            XCTAssertEqual(flight.frame, root.bounds)
            let layer = try XCTUnwrap(flight.layer), clip = try XCTUnwrap(self.clip(in: layer)), above = try XCTUnwrap(clip.superlayer)
            XCTAssertEqual(above.convert(clip.frame, to: layer), CGRect(x: 50, y: size.height - 240, width: 300, height: 200))
            let animation = try XCTUnwrap(clip.animation(forKey: "position") as? CABasicAnimation, "it still flies")
            let end = above.convert(try XCTUnwrap(animation.toValue as? CGPoint), to: layer)
            XCTAssertEqual(end, CGPoint(x: 200, y: size.height - 140))
        }
    }

    private func clip(in layer: CALayer) -> CALayer? {
        layer.sublayers?.lazy.compactMap { $0.masksToBounds ? $0 : self.clip(in: $0) }.first
    }
}

/// A window with a library of sixty photos and a video, for the tests of the photo page over it.
@MainActor
class PhotoWindowTestCase: XCTestCase {
    private var folder: URL!
    let engine = StubEngine()
    private(set) var environment: AppEnvironment!
    private(set) var controller: MainWindowController!
    private(set) var ids: [Int64] = []
    var root: NSView { controller.window!.contentView! }
    var flight: PhotoFlight? { root.subviews.lazy.compactMap { $0 as? PhotoFlight }.first }
    var page: PhotoViewController? { root.subviews.lazy.compactMap { $0.nextResponder as? PhotoViewController }.first }
    private(set) var library: LibraryViewController!

    /// Sixty photos and a video; the newest is first, and the video is the third.
    override func setUp() async throws {
        try XCTSkipIf(Motion.isReduced, "nothing flies")
        folder = FileManager.default.temporaryDirectory.appending(path: "PhotoPassageTests-\(UUID().uuidString)")
        let thumbnails = folder.appending(path: "thumbs"), url = folder.appending(path: "catalog.sqlite")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let catalog = try Catalog(path: url)
        for index in 0..<61 {
            let hash = "h\(100 + index)"
            let asset = Asset(
                contentHash: hash, originalName: "P\(index)", kind: index == 2 ? .video : .photo,
                captureDate: Date(timeIntervalSince1970: 1_700_000_000 - Double(index) * 100), byteSize: 1, pixelWidth: 6000,
                pixelHeight: 4000, remoteID: hash)
            ids.append(try XCTUnwrap(try catalog.insertAsset(asset, subjects: [], collections: []).id))
            try Self.writePicture(ThumbnailLoader(directory: thumbnails).url(hash: hash, tier: 256))
        }
        environment = AppEnvironment(engine: engine, paths: LibraryPaths(catalog: url, thumbnails: thumbnails))
        environment.libraryRowHeight = 190
        controller = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        controller.window?.setContentSize(NSSize(width: 1200, height: 800))
        try await waitUntil("the library") {
            self.library = self.find(self.root)
            return self.library?.content.assets.count == 61
        }
        root.layoutSubtreeIfNeeded()
        try await waitUntil("the pictures") { self.tile(0) != nil }
    }

    override func tearDown() async throws {
        controller?.close()
        (controller, environment, library) = (nil, nil, nil)
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private static func writePicture(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let context = CGContext(
            data: nil, width: 256, height: 171, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 256, height: 171))
        let file = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(file, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(file))
    }

    private func find(_ view: NSView) -> LibraryViewController? {
        view.nextResponder as? LibraryViewController ?? view.subviews.lazy.compactMap(find).first
    }

    /// Nothing can be read for this photo any more.
    func removePicture(_ item: Int) throws {
        let hash = "h\(100 + item)"
        try FileManager.default.removeItem(at: environment.thumbnails.url(hash: hash, tier: 256))
        environment.thumbnails.invalidate(hash: hash)
    }

    /// What the engine does in the catalog. The app has no call for it.
    func markDeleted(_ item: Int) throws {
        var file: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appending(path: "catalog.sqlite").path, &file), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(file, "UPDATE asset SET deletedAt = '2026-12-01' WHERE id = \(ids[item])", nil, nil, nil), SQLITE_OK)
        sqlite3_close(file)
    }

    func tile(_ item: Int) -> FlightPlace? { library.flightTile(of: ids[item], in: root)?.place }

    func waitUntil(_ what: String, _ condition: @escaping () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func isIn() -> Bool { flight == nil && library.view.isHiddenOrHasHiddenAncestor && page?.state.picture != nil }

    /// Opens a photo and waits until it is in its page and the page knows its list.
    func open(_ item: Int) async throws -> PhotoViewController {
        environment.openPhoto(ids[item], context: SearchQuery())
        try await waitUntil("the end of the opening") { self.isIn() }
        try await waitUntil("the list") { self.page?.state.count == 61 }
        return try XCTUnwrap(page)
    }
}

/// The photo page over the library in the window.
@MainActor
final class PhotoPassageTests: PhotoWindowTestCase {
    func testThePhotoGrowsOutOfItsTileAndGoesBackIntoIt() async throws {
        let place = try XCTUnwrap(tile(4)), scroll = library.scrollView.documentVisibleRect
        environment.openPhoto(ids[4], context: SearchQuery())
        try await waitUntil("the page") { self.page != nil }
        let page = try XCTUnwrap(page), flight = try XCTUnwrap(flight)
        XCTAssertTrue(controller.window?.firstResponder === page.view, "the page has the keys at once")
        XCTAssertFalse(library.view.isHiddenOrHasHiddenAncestor, "the grid fades below")
        XCTAssertTrue(flight.start.isNear(place), "\(flight.start) \(place)")
        XCTAssertEqual(library.away, ids[4])
        XCTAssertEqual(page.imageView.alphaValue, 0)
        try await waitUntil("the end of the opening") { self.isIn() }
        XCTAssertEqual(page.imageView.alphaValue, 1)
        let shown = try XCTUnwrap(page.photoPlace(in: root))
        XCTAssertTrue(flight.end.isNear(shown), "it lands where the page shows the photo: \(flight.end) \(shown)")

        XCTAssertTrue(page.handle(.escape))
        try await waitUntil("the way back") { self.flight != nil }
        let back = try XCTUnwrap(self.flight)
        XCTAssertTrue(controller.window?.firstResponder === library.gridView, "the grid has the keys at once")
        XCTAssertTrue(back.start.isNear(shown))
        XCTAssertTrue(back.end.isNear(place))
        try await waitUntil("the grid") { self.page == nil && self.flight == nil }
        XCTAssertFalse(library.view.isHiddenOrHasHiddenAncestor)
        XCTAssertNil(library.away)
        XCTAssertEqual(library.scrollView.documentVisibleRect, scroll)
    }

    func testEscapeInTheMiddleTurnsItAround() async throws {
        let place = try XCTUnwrap(tile(4))
        environment.openPhoto(ids[4], context: SearchQuery())
        try await waitUntil("the middle") { (self.flight?.place.visible.width ?? 0) > place.visible.width + 80 }
        let flight = try XCTUnwrap(flight), here = flight.place
        XCTAssertTrue(try XCTUnwrap(page).handle(.escape))
        try await waitUntil("the turn") { self.page?.isLeaving == true }
        XCTAssertTrue(self.flight === flight, "the same copy")
        XCTAssertTrue(flight.end.isNear(place))
        XCTAssertGreaterThan(flight.start.visible.width, here.visible.width - 1, "from where it is")
        // And again: a click on the photo while it goes back.
        environment.openPhoto(ids[4], context: SearchQuery())
        try await waitUntil("the second page") { self.page?.isLeaving == false }
        XCTAssertGreaterThan(try XCTUnwrap(self.flight).start.visible.width, place.visible.width + 1)
        try await waitUntil("the end of the opening") { self.isIn() }
        XCTAssertEqual(root.subviews.count { $0.nextResponder is PhotoViewController }, 1)
    }

    func testAfterAStepItGoesBackIntoTheOtherTile() async throws {
        let page = try await open(4)
        XCTAssertTrue(page.handle(.right))
        try await waitUntil("the next photo") { self.page?.state.details?.asset.id == self.ids[5] }
        environment.closePhoto()
        try await waitUntil("the way back") { self.flight != nil }
        XCTAssertEqual(library.away, ids[5])
        XCTAssertTrue(try XCTUnwrap(flight).end.isNear(try XCTUnwrap(tile(5))))
        try await waitUntil("the grid") { self.page == nil }
    }

    /// Stepped to another month: the photo fades, and the grid does not scroll.
    func testAPhotoWithoutATileOnTheScreenFades() async throws {
        environment.openPhoto(ids[4], context: SearchQuery())
        try await waitUntil("the end of the opening") { self.isIn() }
        let scroll = library.scrollView.documentVisibleRect
        environment.openPhoto(ids[60], context: SearchQuery())
        try await waitUntil("the last photo") { self.page?.state.details?.asset.id == self.ids[60] }
        environment.closePhoto()
        try await waitUntil("the way back") { self.page?.isLeaving != false }
        XCTAssertNil(flight)
        try await waitUntil("the grid") { self.page == nil }
        XCTAssertEqual(library.scrollView.documentVisibleRect, scroll)
    }

    func testAVideoAndAPhotoFromSomewhereElseFade() async throws {
        environment.openPhoto(ids[2], context: SearchQuery())
        try await waitUntil("the video") { self.page != nil }
        XCTAssertNil(flight)
        try await waitUntil("the page") { self.library.view.isHiddenOrHasHiddenAncestor }
        environment.closePhoto()
        try await waitUntil("the grid") { self.page == nil }
        // It was found in the search, and the page below shows something else.
        environment.openPhoto(ids[4], context: SearchQuery(text: "dog"))
        try await waitUntil("the photo") { self.page != nil }
        XCTAssertNil(flight)
    }

    /// A card's message opens the importer over the photo: it has no sidebar, so its page begins at the edge of the window.
    func testFromAPhotoToTheImporter() async throws {
        _ = try await open(4)
        environment.route = .importReview(cardID: "card")
        try await waitUntil("the importer") { self.page == nil && self.importer != nil }
        root.layoutSubtreeIfNeeded()
        let importer = try XCTUnwrap(importer)
        XCTAssertEqual(importer.convert(importer.bounds, to: root).minX, 0)
    }

    /// The bar has actions for the chosen photos, not for the open one: VoiceOver and Tab must not reach it.
    func testTheBarOfTheChosenPhotosIsAwayUnderAPhoto() async throws {
        let bar = try XCTUnwrap(root.subviews.lazy.compactMap { $0 as? BottomBarHost }.first)
        library.gridClicked(0, onCheck: true, modifiers: [])
        try await waitUntil("the bar") { !bar.isHidden }
        _ = try await open(4)
        XCTAssertTrue(bar.isHidden)
        environment.closePhoto()
        try await waitUntil("the grid") { self.page == nil }
        XCTAssertFalse(bar.isHidden, "the photos are still chosen")
        XCTAssertEqual(bar.frame.minY, BottomBar.fromBottom, accuracy: 0.5)

        library.clearSelection()
        try await waitUntil("no bar") { bar.isHidden }
        _ = try await open(4)
        environment.closePhoto()
        try await waitUntil("the grid") { self.page == nil }
        XCTAssertTrue(bar.isHidden, "no photo is chosen")
    }

    /// The pointer can be on an icon of the sidebar while the photo comes, and a view that is away tells of no pointer.
    func testTheWordOfAnIconGoesWithTheSidebar() async throws {
        environment.openPhoto(ids[4], context: SearchQuery())
        try await waitUntil("the opening") { self.flight != nil }
        environment.shell.tip = SidebarTip(words: .name("People"), y: 400)
        environment.shell.point(at: SidebarTip(words: .name("Albums"), y: 450))
        try await waitUntil("the end of the opening") { self.isIn() }
        XCTAssertNil(environment.shell.tip)
        XCTAssertNil(environment.shell.pointed)
    }

    private var importer: NSView? {
        func find(_ view: NSView) -> NSView? {
            view.nextResponder is ImportReviewController ? view : view.subviews.lazy.compactMap(find).first
        }
        return find(root)
    }

    /// The user does something else with the photo while it comes.
    func testAStepInTheMiddleShowsTheNextPhoto() async throws {
        environment.openPhoto(ids[4], context: SearchQuery())
        try await waitUntil("the page") { self.flight != nil }
        environment.openPhoto(ids[5], context: SearchQuery())
        try await waitUntil("the photo of the page") { self.flight == nil }
        XCTAssertEqual(page?.imageView.alphaValue, 1)
        XCTAssertEqual(page?.state.assetID, ids[5])
        try await waitUntil("the end of the opening") { self.isIn() }
    }
}
