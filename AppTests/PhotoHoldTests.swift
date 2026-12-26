import AppKit
import ImageIO
import RollCore
import RollEngine
import UniformTypeIdentifiers
import XCTest
@testable import Roll

/// Press and hold on the photo, with events that go through the app as from a mouse.
@MainActor
final class PhotoHoldTests: XCTestCase {
    private var window: NSWindow!
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "PhotoHoldTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
    }

    override func tearDown() async throws {
        window.contentView = nil
        window.close()
        try FileManager.default.removeItem(at: folder)
    }

    /// `x` and `y` from the top left of the window.
    private func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, count: Int = 1) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 700 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func jpeg(_ name: String) throws -> URL {
        let url = folder.appending(path: name)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.3, green: 0.4, blue: 0.3, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 1200, height: 800))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// A photo of 900 × 600 points in a view of 900 × 700.
    private func showPhoto() -> (view: ZoomPhotoView, calls: () -> [Bool]) {
        let view = ZoomPhotoView(frame: CGRect(x: 0, y: 0, width: 900, height: 700))
        window.contentView = view
        view.contentSize = CGSize(width: 6000, height: 4000)
        view.canHold = { true }
        final class Calls { var all: [Bool] = [] }
        let calls = Calls()
        view.onHold = { calls.all.append($0) }
        window.layoutIfNeeded()
        return (view, { calls.all })
    }

    func testHoldingShowsItUntilTheButtonGoesUp() async throws {
        let (_, calls) = showPhoto()
        try send(.leftMouseDown, 450, 350)
        XCTAssertEqual(calls(), [], "not at once: it may be a click")
        try await waitUntil("the original") { calls() == [true] }
        try send(.leftMouseDragged, 500, 350)
        XCTAssertEqual(calls(), [true], "a hand that moves still holds")
        try send(.leftMouseUp, 500, 350)
        XCTAssertEqual(calls(), [true, false])
    }

    func testClicksDragsEdgesAndTheEmptySpaceAreNoHold() async throws {
        let (view, calls) = showPhoto()
        try send(.leftMouseDown, 450, 350)
        try send(.leftMouseUp, 450, 350)
        try await Task.sleep(for: .milliseconds(300))

        try send(.leftMouseDown, 450, 350)
        try send(.leftMouseDragged, 462, 350)
        try await Task.sleep(for: .milliseconds(300))
        try send(.leftMouseUp, 462, 350)

        try send(.leftMouseDown, 450, 20)
        try await Task.sleep(for: .milliseconds(300))
        try send(.leftMouseUp, 450, 20)

        view.isControl = { $0.x < 100 }
        try send(.leftMouseDown, 50, 350)
        try await Task.sleep(for: .milliseconds(300))
        try send(.leftMouseUp, 50, 350)

        view.canHold = { false }
        try send(.leftMouseDown, 450, 350)
        try await Task.sleep(for: .milliseconds(300))
        try send(.leftMouseUp, 450, 350)
        XCTAssertEqual(calls(), [])
    }

    /// The second click may stay down for a moment: it is no hold, and no zoom any more.
    func testADoubleClickIsNoHoldAndNoZoom() async throws {
        let (view, calls) = showPhoto()
        var doubleClicks = 0
        view.onDoubleClick = { doubleClicks += 1 }
        try send(.leftMouseDown, 450, 350)
        try send(.leftMouseUp, 450, 350)
        try send(.leftMouseDown, 450, 350, count: 2)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(doubleClicks, 0, "when the button goes up")
        try send(.leftMouseUp, 450, 350, count: 2)
        XCTAssertEqual(doubleClicks, 1)
        XCTAssertTrue(view.zoom.isFit)
        XCTAssertEqual(calls(), [])
    }

    func testWhatIsNoDoubleClick() throws {
        let (view, _) = showPhoto()
        var doubleClicks = 0
        view.onDoubleClick = { doubleClicks += 1 }
        func click(_ x: CGFloat, _ y: CGFloat, count: Int, dragTo: CGFloat? = nil) throws {
            try send(.leftMouseDown, x, y, count: count)
            if let dragTo { try send(.leftMouseDragged, dragTo, y, count: count) }
            try send(.leftMouseUp, dragTo ?? x, y, count: count)
        }
        try click(450, 350, count: 2)
        XCTAssertEqual(doubleClicks, 0, "the first click was in the grid, and opened the photo")
        try click(450, 350, count: 1)
        try click(450, 350, count: 2, dragTo: 480)
        XCTAssertEqual(doubleClicks, 0, "a drag")
        try click(450, 20, count: 1)
        try click(450, 20, count: 2)
        XCTAssertEqual(doubleClicks, 0, "beside the photo")
        view.isControl = { $0.x < 100 }
        try click(50, 350, count: 1)
        try click(50, 350, count: 2)
        XCTAssertEqual(doubleClicks, 0, "an edge goes to the previous photo, twice")
        view.canDoubleClick = { false }
        try click(450, 350, count: 1)
        try click(450, 350, count: 2)
        XCTAssertEqual(doubleClicks, 0, "crop mode")
        view.canDoubleClick = nil
        for count in 1...4 { try click(450, 350, count: count) }
        XCTAssertEqual(doubleClicks, 2, "four quick clicks are two")
    }

    func testAlonePinchStillWorksAndADoubleClickBesideThePhotoCounts() throws {
        let (view, _) = showPhoto()
        var doubleClicks = 0
        view.onDoubleClick = { doubleClicks += 1 }
        view.zoomForTesting { $0.zoom(by: 2, around: CGPoint(x: 450, y: 350)) }
        view.isAlone = true
        XCTAssertTrue(view.zoom.isFit, "the whole photo")
        try send(.leftMouseDown, 450, 20)
        try send(.leftMouseUp, 450, 20)
        try send(.leftMouseDown, 450, 20, count: 2)
        try send(.leftMouseUp, 450, 20, count: 2)
        XCTAssertEqual(doubleClicks, 1)
        view.zoomForTesting { $0.zoom(by: 2, around: CGPoint(x: 450, y: 350)) }
        XCTAssertFalse(view.zoom.isFit)
        view.isAlone = false
        XCTAssertTrue(view.zoom.isFit)
    }

    func testAThrowEndsIt() async throws {
        let (view, calls) = showPhoto()
        view.moveEndsHold = true
        try send(.leftMouseDown, 450, 350)
        try await waitUntil("the original") { calls() == [true] }
        try send(.leftMouseDragged, 470, 350)
        XCTAssertEqual(calls(), [true, false])
        try send(.leftMouseUp, 470, 350)
        XCTAssertEqual(calls(), [true, false], "once")
    }

    // MARK: The photo page

    func testThePhotoPageShowsTheOriginalWithItsTag() async throws {
        let url = folder.appending(path: "catalog.sqlite"), original = try jpeg("P1.JPG")
        let catalog = try Catalog(path: url)
        let id = try XCTUnwrap(try catalog.insertAsset(
            Asset(
                contentHash: "p1", originalName: "P1.JPG", kind: .photo, captureDate: Date(timeIntervalSince1970: 1_700_000_000),
                byteSize: 1, pixelWidth: 1200, pixelHeight: 800, remoteID: "p1", localPath: original.path),
            subjects: [], collections: []).id)
        let engine = StubEngine()
        engine.state.withLock { $0.original = original }
        let environment = AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: url, thumbnails: folder.appending(path: "thumbs")))
        let controller = PhotoViewController(environment: environment, assetID: id, context: SearchQuery())
        controller.state.panel = PhotoPanel(defaults: nil)
        window.contentView = controller.view
        try await waitUntil("the photo with its original") { controller.state.edit?.sourceSize != nil && controller.state.editImage != nil }
        let edit = try XCTUnwrap(controller.state.edit)
        let marks = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? PhotoMarksView }.first)

        // Nothing to compare yet.
        try send(.leftMouseDown, 450, 380)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(edit.showsBefore)
        try send(.leftMouseUp, 450, 380)

        edit.set(\.light.exposure, to: 1)
        try send(.leftMouseDown, 450, 380)
        try await waitUntil("the original") { edit.showsBefore }
        try await waitUntil("its tag") { marks.content.showsOriginalTag && !marks.isHidden }
        try send(.leftMouseUp, 450, 380)
        XCTAssertFalse(edit.showsBefore)
        try await waitUntil("no tag") { marks.isHidden }

        // Crop mode: the press belongs to the frame.
        edit.beginCrop()
        try send(.leftMouseDown, 450, 380)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(edit.showsBefore)
        try send(.leftMouseUp, 450, 380)
        edit.cancelCrop()
    }
}
