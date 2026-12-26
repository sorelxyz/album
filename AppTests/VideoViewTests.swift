import AppKit
import RollCore
import RollIngest
import XCTest
@testable import Roll
import RollEngine

/// The player in the two one-up views, driven with keys and clicks like the user does. Nothing shows on screen.
@MainActor
final class VideoViewTests: XCTestCase {
    private var folder: URL!
    private var clip: URL!
    private let engine = StubEngine()
    private var window: NSWindow!
    /// The player of the open view.
    private var shown: VideoPlayback?
    /// Keeps the open view's controller, which has the keys.
    private var controller: NSViewController?

    override func setUp() async throws {
        VideoPlayback.isMutedInThisSession = true
        // The path without symbolic links: the importer finds it from the root of its volume.
        folder = URL(filePath: FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path)
            .appending(path: "roll-video-views-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        clip = folder.appending(path: "P1000002.MOV")
        try await TestClip.make(at: clip, seconds: 5)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled, .closable], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
    }

    override func tearDown() async throws {
        window.contentView = NSView()
        window.close()
        controller = nil
        VideoPlayback.isMutedInThisSession = false
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Helpers

    private func wait(
        _ what: String, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !done() {
            guard ContinuousClock.now < deadline else {
                return XCTFail("timed out: \(what), phase: \(String(describing: shown?.phase))", file: file, line: line)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func press(
        _ character: String, keyCode: UInt16, isRepeat: Bool = false, modifiers: NSEvent.ModifierFlags = []
    ) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: character,
            charactersIgnoringModifiers: character, isARepeat: isRepeat, keyCode: keyCode))
        // The app gives keys to its key window. This one is never shown, so it cannot be that: the library's view gets
        // the key from its window, the importer from its event monitor in the app.
        if window.firstResponder is PhotoKeyView { window.sendEvent(event) } else { NSApp.sendEvent(event) }
    }

    private func space(isRepeat: Bool = false) throws { try press(" ", keyCode: 49, isRepeat: isRepeat) }

    /// Orders the window in, fully transparent and behind the others: a window that is not on screen takes no clicks.
    private func prepareForClicks() async throws {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
    }

    /// A click at `point`, from the top left of the window's content.
    private func click(x: CGFloat, y: CGFloat, count: Int = 1) throws {
        let height = try XCTUnwrap(window.contentView).bounds.height
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: height - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: count, pressure: 1)), atStart: false)
            // From the queue, as in the app, so it is also `NSApp.currentEvent`.
            let event = try XCTUnwrap(NSApp.nextEvent(
                matching: [.leftMouseDown, .leftMouseUp], until: Date(timeIntervalSinceNow: 1), inMode: .default,
                dequeue: true))
            NSApp.sendEvent(event)
        }
    }

    /// Presses at a point, moves the pointer sideways, does `meanwhile` and releases it.
    private func drag(x: CGFloat, y: CGFloat, by distance: CGFloat, meanwhile: () throws -> Void = {}) throws {
        let height = try XCTUnwrap(window.contentView).bounds.height
        let steps: [(NSEvent.EventType, CGFloat)] = [
            (.leftMouseDown, 0), (.leftMouseDragged, distance / 2), (.leftMouseDragged, distance), (.leftMouseUp, distance),
        ]
        for (type, way) in steps {
            if type == .leftMouseUp { try meanwhile() }
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x + way, y: height - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
        }
    }

    /// Plays, then clicks the pause button of the bar, `inset` points above the bottom edge of the picture view.
    private func checkPauseButton(of video: VideoPlayback, in view: NSView, inset: CGFloat) async throws {
        try await prepareForClicks()
        try space()
        try await wait("playing") { video.phase == .playing }
        // No pointer moves here, and the bar shows only under one.
        video.bar.isHeld = true
        try await Task.sleep(for: .milliseconds(300))
        let host = try XCTUnwrap(find(VideoHostView.self, in: view))
        let frame = host.convert(host.bounds, to: nil)
        let height = try XCTUnwrap(window.contentView).bounds.height
        let button = frame.midX - VideoBar.maxWidth / 2 + VideoBar.padding + VideoBar.button / 2
        let y = height - (frame.minY + inset + VideoBar.height / 2)
        try click(x: button + 30, y: y)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(video.phase, .playing, "a click on the time is not a click on the video")
        try click(x: button, y: y)
        try await wait("paused by the button", seconds: 3) { video.phase == .paused }
    }

    /// A double-click on the video plays it alone on black (the second click does not stop it) and zooms nothing. One on
    /// a playing video does not stop it either.
    private func checkDoubleClick(
        on video: VideoPlayback, in view: NSView, _ fullScreen: FullScreen, x: CGFloat, y: CGFloat
    ) async throws {
        try await prepareForClicks()
        fullScreen.change = { _ in }
        fullScreen.patience = .seconds(60)
        fullScreen.attach(window)
        let poster = try XCTUnwrap(find(ZoomPhotoView.self, in: view))
        XCTAssertFalse(poster.zoomEnabled)
        // These files have no thumbnail, and without a picture nothing zooms.
        let size = CGSize(width: 4000, height: 3000)
        poster.contentSize = size
        XCTAssertTrue(poster.zoom.canZoom)
        try click(x: x, y: y)
        try click(x: x, y: y, count: 2)
        try await wait("playing") { video.phase == .playing }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(video.phase, .playing)
        XCTAssertTrue(poster.zoom.isFit)
        XCTAssertTrue(fullScreen.isAlone)

        try await Task.sleep(for: .milliseconds(100))
        try click(x: x, y: y)
        XCTAssertEqual(video.phase, .paused)
        try click(x: x, y: y, count: 2)
        XCTAssertEqual(video.phase, .playing)
        XCTAssertFalse(fullScreen.isAlone)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    // MARK: Library

    /// A library with a video (id 1) and a photo (id 2), open on the video.
    private func openLibraryVideo() async throws -> PhotoViewController {
        let catalogURL = folder.appending(path: "catalog.sqlite")
        let catalog = try Catalog(path: catalogURL)
        for (name, kind) in [("P1000002.MOV", MediaKind.video), ("P1000001.RW2", .photo)] {
            _ = try catalog.insertAsset(
                Asset(
                    contentHash: name, originalName: name, kind: kind, captureDate: Date(timeIntervalSince1970: 1_700_000_000),
                    byteSize: 1, remoteID: name),
                subjects: [], collections: [])
        }
        engine.state.withLock { $0.original = clip }
        let environment = AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: catalogURL, thumbnails: folder.appending(path: "thumbs")))
        let controller = PhotoViewController(environment: environment, assetID: 1, context: SearchQuery())
        controller.state.panel = PhotoPanel(defaults: nil)
        self.controller = controller
        window.contentView = controller.view
        window.makeFirstResponder(controller.view)
        shown = controller.video
        try await wait("the video") { controller.video.item != nil }
        return controller
    }

    func testSpacePlaysAndPausesInTheLibrary() async throws {
        let controller = try await openLibraryVideo()
        let video = controller.video
        XCTAssertEqual(video.phase, .poster)
        try space()
        try await wait("playing") { video.phase == .playing }
        try space(isRepeat: true)
        XCTAssertEqual(video.phase, .playing, "a held key plays once")
        try space()
        XCTAssertEqual(video.phase, .paused)
        XCTAssertTrue(TestClip.isOpen(clip))

        // Another item: the file closes, and a photo has no player.
        controller.show(assetID: 2, context: SearchQuery())
        XCTAssertEqual(video.phase, .poster)
        try await wait("closed", seconds: 2) { !TestClip.isOpen(clip) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(video.item)
    }

    func testAClickOnTheVideoPlaysAndPausesInTheLibrary() async throws {
        let controller = try await openLibraryVideo()
        try await prepareForClicks()
        try click(x: 400, y: 300)
        try await wait("playing") { controller.video.phase == .playing }
        try click(x: 400, y: 300)
        try await wait("paused") { controller.video.phase == .paused }
    }

    func testThePauseButtonWorksInTheLibrary() async throws {
        let controller = try await openLibraryVideo()
        try await checkPauseButton(of: controller.video, in: controller.view, inset: 16)
    }

    func testThePlaceOfTheBar() {
        let stage = CGSize(width: 600, height: 500)
        // A wide video is 400 points high here, with 50 points free above and below.
        XCTAssertEqual(
            VideoStage.barStrip(in: stage, posterSize: CGSize(width: 3000, height: 2000), barInset: 16), 398...434)
        XCTAssertEqual(
            VideoStage.barStrip(in: stage, posterSize: CGSize(width: 1080, height: 1920), barInset: 16), 448...484)
        XCTAssertEqual(VideoStage.barStrip(in: stage, posterSize: nil, barInset: 16), 448...484)
    }

    /// The bar reaches under the edge that goes to the previous photo.
    func testThePauseButtonWorksInASmallWindow() async throws {
        window.setContentSize(NSSize(width: 620, height: 660))
        let controller = try await openLibraryVideo()
        try await wait("the photo before") { controller.state.canStep(.previous) || controller.state.canStep(.next) }
        XCTAssertTrue(controller.state.canStep(.previous), "without it there is no edge to test")
        try await checkPauseButton(of: controller.video, in: controller.view, inset: 16)
    }

    func testADoubleClickPlaysAndDoesNotZoomInTheLibrary() async throws {
        let controller = try await openLibraryVideo()
        try await checkDoubleClick(
            on: controller.video, in: controller.view, controller.environment.shell.fullScreen, x: 400, y: 300)
    }

    func testTheVideoViewCoversThePosterExactly() async throws {
        let controller = try await openLibraryVideo()
        try space()
        try await wait("playing") { controller.video.showsVideo }
        window.layoutIfNeeded()
        let poster = try XCTUnwrap(find(ZoomPhotoView.self, in: controller.view))
        let host = try XCTUnwrap(find(VideoHostView.self, in: controller.view))
        XCTAssertEqual(host.frame, poster.frame)
        let layer = try XCTUnwrap(controller.video.player?.layer)
        try await wait("shown") { layer.superlayer === host.layer && layer.opacity == 1 }
        XCTAssertEqual(layer.frame.size, host.bounds.size)
    }

    func testClosingTheWindowOrLeavingTheViewStops() async throws {
        let controller = try await openLibraryVideo()
        let video = controller.video
        try space()
        try await wait("playing") { video.phase == .playing }
        window.close()
        XCTAssertEqual(video.phase, .poster)
        try await wait("closed", seconds: 2) { !TestClip.isOpen(clip) }

        // Not with a key: a closed window takes none.
        video.toggle()
        try await wait("playing again") { video.phase == .playing }
        controller.view.isHidden = true
        XCTAssertEqual(video.phase, .poster, "a hidden view is silent")
        controller.view.isHidden = false

        video.toggle()
        try await wait("playing after") { video.phase == .playing }
        window.contentView = NSView()
        XCTAssertEqual(video.phase, .poster)
        try await wait("closed after leaving", seconds: 2) { !TestClip.isOpen(clip) }
    }

    // MARK: Importer

    private func reviewItem(_ id: String, _ kind: MediaKind, second: Double) -> ReviewItem {
        ReviewItem(
            id: id, fileName: URL(filePath: id).lastPathComponent, kind: kind,
            captureDate: Date(timeIntervalSince1970: 1_700_000_000 + second), byteSize: 1, alreadyBackedUp: false)
    }

    /// The import review of the startup volume as a "card": a photo, then the clip, one by one, on the clip.
    private func openReviewOnTheVideo() async throws -> (ImportReviewController, OneByOneView) {
        let volume = MountedVolume.describe(URL(filePath: "/"))
        let clipID = String(clip.path.dropFirst())
        engine.state.withLock {
            $0.reviewItems = [reviewItem("DCIM/100_PANA/P1000001.RW2", .photo, second: 0), reviewItem(clipID, .video, second: 1)]
        }
        let environment = AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: folder.appending(path: "none"), thumbnails: folder))
        let controller = ImportReviewController(environment: environment, cardID: volume.cardID)
        self.controller = controller
        window.contentView = controller.view
        try await wait("the files") { self.find(OneByOneView.self, in: controller.view) != nil }
        let page = try XCTUnwrap(find(OneByOneView.self, in: controller.view))
        shown = page.video
        XCTAssertNil(page.video.item, "a photo has no player")
        try press("\u{F703}", keyCode: 124)
        try await wait("the video") { page.video.item != nil }
        return (controller, page)
    }

    func testSpacePlaysFromTheCardAndShowsAllPhotos() async throws {
        let (controller, film) = try await openReviewOnTheVideo()
        let video = film.video
        try space()
        try await wait("playing") { video.phase == .playing }
        XCTAssertTrue(TestClip.isOpen(clip))
        try space()
        XCTAssertEqual(video.phase, .paused)

        // Back to the photo: the file closes, and Space shows all photos.
        try press("\u{F702}", keyCode: 123)
        try await wait("the photo") { video.item == nil }
        try await wait("closed", seconds: 2) { !TestClip.isOpen(clip) }
        try space()
        try await wait("the grid") { self.find(OneByOneView.self, in: controller.view) == nil }
    }

    func testAClickPlaysInTheImporter() async throws {
        let (_, film) = try await openReviewOnTheVideo()
        try await prepareForClicks()
        try click(x: 600, y: 300)
        try await wait("playing") { film.video.phase == .playing }
    }

    func testThePauseButtonWorksInTheImporter() async throws {
        let (controller, film) = try await openReviewOnTheVideo()
        try await checkPauseButton(of: film.video, in: controller.view, inset: OneByOneView.videoBarInset)
    }

    func testADoubleClickPlaysAndDoesNotZoomInTheImporter() async throws {
        let (controller, film) = try await openReviewOnTheVideo()
        try await checkDoubleClick(
            on: film.video, in: controller.view, try XCTUnwrap(film.fullScreen), x: 600, y: 300)
    }

    /// S goes on to the photo that has no pile yet; ⌘Z brings the video back, and it plays again.
    func testASkipStopsTheVideo() async throws {
        let (_, film) = try await openReviewOnTheVideo()
        try space()
        try await wait("playing") { film.video.phase == .playing }
        try press("s", keyCode: 1)
        XCTAssertEqual(film.video.phase, .poster)
        XCTAssertNil(film.video.item, "the photo is on screen")
        try await wait("closed", seconds: 2) { !TestClip.isOpen(clip) }
        try press("z", keyCode: 6, modifiers: .command)
        try await wait("the video again") { film.video.item != nil }
        try space()
        try await wait("playing again") { film.video.phase == .playing }
    }

    /// A drag on the poster throws the video on a pile; it does not play.
    func testAThrowPutsTheVideoOnAPile() async throws {
        let (_, film) = try await openReviewOnTheVideo()
        try await prepareForClicks()
        try drag(x: 600, y: 300, by: 60)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNotNil(film.video.item, "not far enough")
        XCTAssertEqual(film.video.phase, .poster)
        try drag(x: 600, y: 300, by: -140)
        XCTAssertNil(film.video.item, "thrown on Skip, and the photo is next")
    }

    /// The photo that comes on screen during a drag is not the one that the user threw.
    func testAKeyDuringAThrowDecidesNothing() async throws {
        let (controller, film) = try await openReviewOnTheVideo()
        try await prepareForClicks()
        try drag(x: 600, y: 300, by: -140) { try press("\u{F702}", keyCode: 123) }
        let selection = try XCTUnwrap(controller.state.selection)
        XCTAssertEqual(selection.skipped, [])
        try await wait("the photo") { film.video.item == nil }
        XCTAssertEqual(selection.current?.id, "DCIM/100_PANA/P1000001.RW2")
    }

    func testTheGridAndTheCloseStopTheVideo() async throws {
        let (_, film) = try await openReviewOnTheVideo()
        try space()
        try await wait("playing") { film.video.phase == .playing }
        window.contentView = NSView()
        XCTAssertEqual(film.video.phase, .poster)
        try await wait("closed", seconds: 2) { !TestClip.isOpen(clip) }
    }

    // MARK: Card files

    func testACardFileIsFoundOnItsVolume() throws {
        let card = MountedVolume(url: URL(filePath: "/Volumes/LUMIX"), name: "LUMIX", volumeUUID: "ABC", isRemovable: true)
        let other = MountedVolume(url: URL(filePath: "/Volumes/USB"), name: "USB", volumeUUID: nil, isRemovable: true)
        XCTAssertEqual(
            try CardFiles.url(cardID: "ABC", itemID: "DCIM/100_PANA/P1000002.MOV", volumes: [other, card]).path,
            "/Volumes/LUMIX/DCIM/100_PANA/P1000002.MOV")
        XCTAssertEqual(
            try CardFiles.url(cardID: "/Volumes/USB", itemID: "DCIM/a.MOV", volumes: [other, card]).path,
            "/Volumes/USB/DCIM/a.MOV", "a volume without a UUID is known by its mount point")
        XCTAssertThrowsError(try CardFiles.url(cardID: "GONE", itemID: "DCIM/a.MOV", volumes: [other, card])) {
            XCTAssertEqual($0 as? VideoProblem, .cardMissing)
        }
    }
}
