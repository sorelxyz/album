import AppKit
import CryptoKit
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// The panel comes in from the right and the photo makes room in the same motion.
@MainActor
final class PhotoPanelMotionTests: XCTestCase {
    private var window: NSWindow!
    private var folder: URL!
    private var environment: AppEnvironment!
    private var controller: PhotoViewController!
    private let size = CGSize(width: 1200, height: 800)

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "PhotoPanelMotionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "catalog.sqlite"), catalog = try Catalog(path: file)
        let id = try XCTUnwrap(try catalog.insertAsset(
            Asset(
                contentHash: "h", originalName: "P1.JPG", kind: .photo, captureDate: Date(), byteSize: 1, pixelWidth: 1500,
                pixelHeight: 1500, remoteID: "r"), subjects: [], collections: []).id)
        let engine = StubEngine(), original = folder.appending(path: "P1.jpg")
        try XCTUnwrap(SamplePictures.plain(0.2, 0.4, 0.8, size: 1500)?.jpeg).write(to: original)
        engine.state.withLock { $0.original = original }
        environment = AppEnvironment(engine: engine, paths: LibraryPaths(catalog: file, thumbnails: folder.appending(path: "thumbs")))
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        controller = PhotoViewController(environment: environment, assetID: id, context: SearchQuery())
        controller.state.panel = PhotoPanel(defaults: nil)
        controller.ai.reducesMotion = { false }
        window.contentView = controller.view
        controller.panelMotion?.reducesMotion = { false }
        environment.shell.fullScreen.change = { _ in }
        environment.shell.fullScreen.patience = .seconds(60)
        environment.shell.fullScreen.attach(window)
        window.orderBack(nil)
        try await waitUntil("the photo") { controller.state.editImage != nil }
        window.layoutIfNeeded()
    }

    override func tearDown() async throws {
        window.contentView = nil
        window.close()
        controller = nil
        environment = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)", line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private var motion: PhotoPanelMotion { controller.panelMotion! }
    private var panel: PhotoPanelHost { controller.panelHost! }
    private var photo: ZoomPhotoView { controller.imageView }

    private func slide() -> CABasicAnimation? { panel.layer?.animation(forKey: "panel") as? CABasicAnimation }

    func testThePanelAndThePhotoGoTogether() async throws {
        let before = photo.frame, photoBefore = controller.aiPhotoFrame
        XCTAssertTrue(panel.isHidden)
        XCTAssertTrue(controller.handle(.edit))
        try await waitUntil("the motion") { motion.isRunning }

        // The page has its new layout at once.
        XCTAssertFalse(panel.isHidden)
        XCTAssertEqual(photo.frame.maxX, size.width - Theme.panelWidth - PhotoScreen.margins.trailing)
        XCTAssertNotNil(panel.hitTest(NSPoint(x: panel.frame.midX, y: 700)), "the panel takes the next click")

        let slide = try XCTUnwrap(slide())
        XCTAssertEqual(slide.fromValue as? CGFloat, Theme.panelWidth)
        XCTAssertEqual(slide.toValue as? CGFloat, 0)
        let area = try XCTUnwrap(photo.layer?.animation(forKey: "panel.bounds") as? CABasicAnimation)
        XCTAssertEqual((area.fromValue as? NSValue)?.rectValue.size, before.size)
        XCTAssertEqual((area.toValue as? NSValue)?.rectValue.size, photo.frame.size)
        // The picture itself is moved and scaled: from the size it was seen in to the new one.
        let picture = try XCTUnwrap(photo.photoLayer?.animation(forKey: "panel.bounds") as? CABasicAnimation)
        XCTAssertEqual(try XCTUnwrap((picture.fromValue as? NSValue)?.rectValue.width), photoBefore.width, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap((picture.toValue as? NSValue)?.rectValue.width), controller.aiPhotoFrame.width, accuracy: 0.5)
        XCTAssertLessThan(controller.aiPhotoFrame.width, photoBefore.width)
        // The same time and the same curve.
        for animation in [slide, area, picture] {
            let spring = try XCTUnwrap(animation as? CASpringAnimation)
            XCTAssertEqual(spring.duration, slide.duration)
            XCTAssertEqual(spring.stiffness, (slide as? CASpringAnimation)?.stiffness)
        }
        // So do the box, and what lies on the photo.
        let box = try XCTUnwrap(controller.ai.view.box.layer?.animation(forKey: "motion.opacity") as? CASpringAnimation)
        XCTAssertEqual(box.duration, slide.duration)
        XCTAssertNotNil(controller.maskCanvas.layer?.animation(forKey: "panel"))

        try await waitUntil("the end") { !motion.isRunning }
        XCTAssertNil(photo.layer?.animation(forKey: "panel.bounds"))
        XCTAssertNil(self.slide())
        XCTAssertFalse(panel.isHidden)
    }

    /// The masks, the marks and the crop have the frame of the photo's area. On the way they stay on the photo itself.
    func testWhatLiesOnThePhotoStaysOnItOnTheWay() async throws {
        let page = try XCTUnwrap(controller.view.layer), picture = try XCTUnwrap(photo.photoLayer)
        controller.state.press(.edit)
        try await waitUntil("the motion") { motion.isRunning }
        let overlay = try XCTUnwrap(controller.maskCanvas.layer)
        /// The layer of the photo may be larger than the photo, which is in its middle.
        func fitted(_ layer: CALayer) -> CGRect { AIScreenLayout.fit(photo.zoom.contentSize, in: layer.frame) }
        // Before it, the layers on the screen are still those of the page without the panel.
        CATransaction.flush()
        var ways: Set<Int> = []
        while motion.isRunning {
            /// The photo in the masks' own places.
            let inMasks = page.convert(try XCTUnwrap(picture.superlayer).convert(fitted(picture), to: page), to: overlay)
            if let page = page.presentation(), let picture = picture.presentation(), let around = picture.superlayer,
               let overlay = overlay.presentation(), let panel = panel.layer?.presentation() {
                let shown = around.convert(fitted(picture), to: page), masks = overlay.convert(inMasks, to: page)
                XCTAssertEqual(masks.minX, shown.minX, accuracy: 1)
                XCTAssertEqual(masks.maxX, shown.maxX, accuracy: 1)
                XCTAssertEqual(masks.minY, shown.minY, accuracy: 1)
                XCTAssertEqual(masks.maxY, shown.maxY, accuracy: 1)
                ways.insert(Int(panel.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0))
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertGreaterThan(ways.count, 2, "it was seen on its way")
    }

    /// It goes with what it shows. A click where it was is for the page.
    func testThePanelKeepsWhatItShowsUntilItIsAway() async throws {
        controller.state.press(.edit)
        try await waitUntil("the motion") { motion.isRunning }
        try await waitUntil("the end") { !motion.isRunning }
        controller.state.press(.edit)
        XCTAssertNil(controller.state.shownTab)
        XCTAssertEqual(controller.state.leaving?.tab, .edit)
        try await waitUntil("the way back") { motion.isRunning }
        XCTAssertFalse(panel.isHidden)
        XCTAssertNil(panel.hitTest(NSPoint(x: panel.frame.midX, y: 700)))
        XCTAssertEqual(slide()?.toValue as? CGFloat, Theme.panelWidth)
        XCTAssertEqual(photo.frame.maxX, size.width - PhotoScreen.margins.trailing)
        try await waitUntil("the end of it") { !motion.isRunning }
        XCTAssertTrue(panel.isHidden)
        XCTAssertNil(controller.state.leaving)
        XCTAssertNil(slide())
    }

    /// "Save as JPG" loses its model when it closes. The panel still shows it on the way.
    func testTheExportStaysOnItsWayOut() async throws {
        controller.state.press(.export)
        try await waitUntil("the export") { controller.state.export != nil && motion.isRunning }
        try await waitUntil("the end") { !motion.isRunning }
        let export = try XCTUnwrap(controller.state.export)
        XCTAssertTrue(controller.handle(.escape))
        try await waitUntil("the export to close") { controller.state.export == nil }
        XCTAssertTrue(controller.state.leaving?.export === export)
        try await waitUntil("the end of it") { controller.state.leaving == nil }
    }

    func testAPressInTheMiddleTurnsItAround() async throws {
        controller.state.press(.edit)
        try await waitUntil("the motion") { motion.isRunning }
        try await Task.sleep(for: .milliseconds(60))
        controller.state.press(.edit)
        try await waitUntil("the way back") { slide()?.toValue as? CGFloat == Theme.panelWidth }
        let start = try XCTUnwrap(slide()?.fromValue as? CGFloat)
        XCTAssertGreaterThanOrEqual(start, 0)
        XCTAssertLessThanOrEqual(start, Theme.panelWidth)
        controller.state.press(.edit)
        try await waitUntil("in again") { slide()?.toValue as? CGFloat == 0 }
        try await waitUntil("the end") { !motion.isRunning }
        // The end of the motion that was turned around did not hide it.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(panel.isHidden)
        XCTAssertNil(controller.state.leaving)
    }

    /// The next photo, or a new size of the window, is no motion.
    func testOnlyThePanelMovesThePhoto() async throws {
        XCTAssertFalse(motion.isRunning, "the page was opened without one")
        controller.state.press(.details)
        try await waitUntil("the motion") { motion.isRunning }
        window.setContentSize(CGSize(width: 1000, height: 700))
        window.layoutIfNeeded()
        XCTAssertFalse(motion.isRunning)
        XCTAssertNil(photo.layer?.animation(forKey: "panel.bounds"))
        XCTAssertFalse(panel.isHidden)
        environment.shell.fullScreen.doubleClick()
        try await waitUntil("the photo alone") { panel.isHidden }
        XCTAssertFalse(motion.isRunning)
    }

    func testWithReduceMotionNothingMoves() async throws {
        motion.reducesMotion = { true }
        controller.ai.reducesMotion = { true }
        controller.state.press(.edit)
        try await waitUntil("the panel") { !panel.isHidden }
        XCTAssertFalse(motion.isRunning)
        XCTAssertNil(slide())
        XCTAssertNil(photo.layer?.animation(forKey: "panel.bounds"))
        XCTAssertNil(controller.ai.view.box.layer?.animation(forKey: "motion.position"))
        XCTAssertEqual(controller.ai.view.box.alphaValue, 1)
        controller.state.press(.edit)
        try await waitUntil("no panel") { panel.isHidden }
    }

    /// What lies over the photo is moved and scaled so that it stays on it.
    func testAPlaceOnThePhotoStaysOnThePhoto() {
        let new = CGRect(x: 100, y: 50, width: 300, height: 200), old = CGRect(x: 20, y: 90, width: 600, height: 400)
        let position = CGPoint(x: 14, y: 30)
        let change = PhotoPanelMotion.transform(new, onto: old, around: position)
        // Core Animation applies it around the position of the layer.
        func moved(_ point: CGPoint) -> CGPoint {
            let place = CGPoint(x: point.x - position.x, y: point.y - position.y).applying(change)
            return CGPoint(x: place.x + position.x, y: place.y + position.y)
        }
        XCTAssertEqual(moved(new.origin), old.origin)
        XCTAssertEqual(moved(CGPoint(x: new.maxX, y: new.maxY)), CGPoint(x: old.maxX, y: old.maxY))
        XCTAssertEqual(moved(CGPoint(x: new.midX, y: new.midY)), CGPoint(x: old.midX, y: old.midY))
    }
}
