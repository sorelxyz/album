import AppKit
import ImageIO
import RollCore
import RollEngine
import UniformTypeIdentifiers
import XCTest
@testable import Roll

/// The canvas over the photo: what gets dark, and which clicks, drags and keys it takes from the photo view.
@MainActor
final class MaskCanvasTests: XCTestCase {
    private let photo = CGRect(x: 0, y: 0, width: 600, height: 400)
    private let leftHalf = FakeThings.grey(CGRect(x: 0, y: 0, width: 150, height: 200))

    /// The alpha of the dark layer: 255 is dark, 0 shows the photo as it is.
    private func darkness(_ canvas: MaskCanvasView, _ x: Double, _ y: Double) -> UInt8? {
        canvas.shade.flatMap { pixel($0, x, y).first }
    }

    private func makeCanvas(_ things: FakeThings = FakeThings()) -> MaskCanvasView {
        let canvas = MaskCanvasView(frame: photo)
        canvas.pointer.makeFinder = { things }
        return canvas
    }

    // MARK: What gets dark

    func testThePointerOnASquareDarkensTheRest() async throws {
        let model = await MaskModels.make(area: { _ in self.leftHalf }), canvas = makeCanvas()
        MaskModels.fill(model, 1)
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertFalse(canvas.isDark)
        model.mask.shown = model.recipe.masks[0].id
        canvas.show(model, photo: photo, isEditing: true)
        try await waitForMask("the area") { canvas.isDark }
        XCTAssertEqual(darkness(canvas, 0.25, 0.5), 0)
        XCTAssertEqual(darkness(canvas, 0.75, 0.5), 255)
        XCTAssertNil(canvas.hitTest(CGPoint(x: 100, y: 100)), "no tool is on: the photo keeps the mouse")
        model.mask.shown = nil
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertFalse(canvas.isDark)
    }

    /// The renderer has no area while it opens the original in the place of the small copy.
    func testAnAreaThatWasNotThereIsAskedForAgain() async throws {
        var area: CGImage?, asked = 0
        let model = await MaskModels.make(area: { _ in
            asked += 1
            return area
        })
        let canvas = makeCanvas()
        MaskModels.fill(model, 1)
        canvas.show(model, photo: photo, isEditing: true)
        model.mask.shown = model.recipe.masks[0].id
        canvas.show(model, photo: photo, isEditing: true)
        try await waitForMask("the first question") { asked == 1 }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(asked, 1, "not again and again")
        XCTAssertFalse(canvas.isDark)
        area = leftHalf
        canvas.show(model, photo: photo, isEditing: true)
        try await waitForMask("the area") { canvas.isDark }
    }

    func testTheThingUnderThePointerLightsUp() async throws {
        let model = await MaskModels.make(area: { mask in
            mask.parts == [.init(.picture(FakeThings.left))] ? self.leftHalf : nil
        })
        let canvas = makeCanvas()
        model.pressPlus()
        canvas.show(model, photo: photo, isEditing: true)
        canvas.pointer.move(to: CGPoint(x: 100, y: 200))
        try await waitForMask("the thing") { canvas.isDark }
        XCTAssertEqual(darkness(canvas, 0.25, 0.5), 0)
        XCTAssertEqual(darkness(canvas, 0.75, 0.5), 255)
        canvas.pointer.move(to: CGPoint(x: 300, y: 200))
        try await waitForMask("nothing") { !canvas.isDark }
        XCTAssertEqual(model.recipe, EditRecipe())
    }

    func testAStrokeShowsAtOnceOnTheAreaOfTheMask() async throws {
        let model = await MaskModels.make(area: { _ in self.leftHalf }), canvas = makeCanvas()
        model.pressPlus()
        model.pressTool(.brush)
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertFalse(canvas.isDark, "nothing is painted")
        canvas.pointer.press(at: CGPoint(x: 450, y: 100))
        canvas.pointer.drag(to: CGPoint(x: 450, y: 300))
        XCTAssertTrue(canvas.isDark)
        XCTAssertEqual(darkness(canvas, 0.75, 0.5), 0, "the stroke")
        XCTAssertEqual(darkness(canvas, 0.25, 0.5), 255, "a new mask has nothing else")
        XCTAssertEqual(darkness(canvas, 0.75, 0.9), 255)
        let edge = try XCTUnwrap(darkness(canvas, 0.75 + MaskState.plainBrush / 2 * 0.85, 0.5))
        XCTAssertGreaterThan(edge, 20, "its edge is soft")
        XCTAssertLessThan(edge, 235)
        canvas.pointer.release(at: CGPoint(x: 450, y: 300))
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertTrue(canvas.isDark, "the area stays for a moment")
        try await waitForMask("the area of the renderer") { self.darkness(canvas, 0.75, 0.5) == 255 }
        XCTAssertEqual(darkness(canvas, 0.25, 0.5), 0)

        // The next one goes on from there, and takes away.
        canvas.pointer.press(at: CGPoint(x: 100, y: 200), takesAway: true)
        XCTAssertEqual(darkness(canvas, 100.0 / 600, 0.5), 255)
        XCTAssertEqual(darkness(canvas, 0.4, 0.5), 0)
        canvas.pointer.release(at: CGPoint(x: 100, y: 200))
        canvas.show(model, photo: photo, isEditing: true)
        try await waitForMask("the moment to end") { !canvas.isDark }
    }

    func testNoAreaWhileASliderOfTheMaskMoves() async throws {
        let model = await MaskModels.make(area: { _ in self.leftHalf }), canvas = makeCanvas()
        MaskModels.fill(model, 1)
        canvas.show(model, photo: photo, isEditing: true)
        model.selectMask(model.recipe.masks[0].id)
        model.changeMask { $0.isInverted = true }
        canvas.show(model, photo: photo, isEditing: true)
        try await waitForMask("the area after a change") { canvas.isDark }
        model.beginAdjusting()
        model.changeMask { $0.light.exposure = -1 }
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertFalse(canvas.isDark)
        // "Soft edge" changes the area itself.
        model.mask.isShaping = true
        canvas.show(model, photo: photo, isEditing: true)
        try await waitForMask("the area of the soft edge") { canvas.isDark }
        model.mask.isShaping = false
        model.endAdjusting()
        canvas.show(model, photo: photo, isEditing: true)
        try await waitForMask("the moment to end") { !canvas.isDark }
        // A value is no change of the area.
        model.changeMask { $0.light.exposure = -2 }
        canvas.show(model, photo: photo, isEditing: true)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(canvas.isDark)
    }

    func testTheOriginalIsNeverDark() async throws {
        let model = await MaskModels.make(area: { _ in self.leftHalf }), canvas = makeCanvas()
        MaskModels.fill(model, 1)
        model.mask.shown = model.recipe.masks[0].id
        canvas.show(model, photo: photo, isEditing: true)
        try await waitForMask("the area") { canvas.isDark }
        model.showBefore(true)
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertFalse(canvas.isDark)
    }

    func testTheHandlesAreOnTheirPlaces() async {
        let model = await MaskModels.make(), canvas = makeCanvas()
        model.change {
            $0.masks = [EditMask(parts: [
                .init(.linear(LinearEdge(from: CGPoint(x: 0.5, y: 0.25), to: CGPoint(x: 0.5, y: 0.75)))),
                .init(.radial(RadialEdge(centre: CGPoint(x: 0.5, y: 0.5), radiusX: 0.2, radiusY: 0.1))),
            ])]
        }
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertEqual(canvas.outlines, [])
        model.selectMask(model.recipe.masks[0].id)
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertEqual(canvas.outlines.count, 2)
        XCTAssertEqual(canvas.outlines.first?.dots, [CGPoint(x: 300, y: 100), CGPoint(x: 300, y: 300)])
        let dots = canvas.outlines.last?.dots ?? []
        XCTAssertEqual(dots.count, 5)
        XCTAssertTrue(dots.contains { abs($0.x - 420) < 0.01 && abs($0.y - 200) < 0.01 }, "its right side")
        XCTAssertTrue(dots.contains { abs($0.x - 300) < 0.01 && abs($0.y - 260) < 0.01 }, "its lower side")
        model.pressTool(.brush)
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertEqual(canvas.outlines, [], "the brush paints over them")
    }

    // MARK: Who has the mouse

    func testCropModeHasNoCanvas() async {
        let model = await MaskModels.make(area: { _ in self.leftHalf }), canvas = makeCanvas()
        model.pressPlus()
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertNotNil(canvas.hitTest(CGPoint(x: 100, y: 100)))
        model.beginCrop()
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertNil(canvas.hitTest(CGPoint(x: 100, y: 100)))
        XCTAssertFalse(canvas.pointer.hasMouse)
        XCTAssertNil(model.mask.tool, "the panel shows the tools of the crop")
        model.cancelCrop()
        canvas.show(model, photo: photo, isEditing: true)
        XCTAssertNil(canvas.hitTest(CGPoint(x: 100, y: 100)), "and no tool comes back by itself")
        model.pressPlus()
        canvas.show(model, photo: photo, isEditing: false)
        XCTAssertNil(canvas.hitTest(CGPoint(x: 100, y: 100)), "the Edit part is not there")
        canvas.show(nil, photo: photo, isEditing: true)
        XCTAssertNil(canvas.hitTest(CGPoint(x: 100, y: 100)), "a video")
    }

    // MARK: The photo page

    private var window: NSWindow!
    private var folder: URL!
    private var engine: StubEngine!
    private var environment: AppEnvironment!
    private var ids: [Int64] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "MaskCanvasTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1000, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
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

    private func jpeg(_ name: String) throws -> URL {
        let url = folder.appending(path: name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, FakeThings.grey(CGRect(x: 0, y: 0, width: 3000, height: 2000), width: 3000, height: 2000), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// Two photos; the first one is open, with the edit list beside it.
    private func openPage() async throws -> (PhotoViewController, EditPanelModel) {
        let url = folder.appending(path: "catalog.sqlite"), original = try jpeg("P1.JPG")
        let catalog = try Catalog(path: url)
        for index in 0..<2 {
            ids.append(try XCTUnwrap(try catalog.insertAsset(
                Asset(
                    contentHash: "p\(index)", originalName: "P\(index).JPG", kind: .photo,
                    captureDate: Date(timeIntervalSince1970: 1_700_000_000 - Double(index)), byteSize: 1, pixelWidth: 3000,
                    pixelHeight: 2000, remoteID: "p\(index)", localPath: original.path),
                subjects: [], collections: []).id))
        }
        engine = StubEngine()
        engine.state.withLock { $0.original = original }
        environment = AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: url, thumbnails: folder.appending(path: "thumbs")))
        let controller = PhotoViewController(environment: environment, assetID: ids[0], context: SearchQuery())
        var panel = PhotoPanel(defaults: nil)
        panel.show(.edit)
        controller.state.panel = panel
        controller.maskCanvas.pointer.makeFinder = { FakeThings() }
        window.contentView = controller.view
        try await waitForMask("the photo with its original") {
            controller.state.edit?.sourceSize != nil && controller.state.editImage != nil && controller.state.edit?.isLoaded == true
                && controller.state.position == 1
        }
        window.layoutIfNeeded()
        return (controller, try XCTUnwrap(controller.state.edit))
    }

    /// `point` in the photo area, from its top left.
    private func send(_ type: NSEvent.EventType, _ point: CGPoint, in controller: PhotoViewController, count: Int = 1) throws {
        let area = controller.imageView
        let place = area.convert(CGPoint(x: point.x, y: area.bounds.height - point.y), to: nil)
        NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
    }

    private func centre(_ controller: PhotoViewController) -> CGPoint {
        let photo = controller.imageView.zoom.imageFrame
        return CGPoint(x: photo.midX, y: photo.midY)
    }

    func testDeleteTakesTheMaskNotThePhoto() async throws {
        let (controller, model) = try await openPage()
        MaskModels.fill(model, 2)
        model.selectMask(model.recipe.masks[1].id)
        XCTAssertTrue(controller.handle(.delete))
        XCTAssertEqual(model.recipe.masks.count, 1)
        XCTAssertNil(window.attachedSheet, "nobody asks about the photo")
        // A tool is on, and no mask: still not the photo.
        model.pressPlus()
        XCTAssertTrue(controller.handle(.delete))
        XCTAssertEqual(model.recipe.masks.count, 1)
        XCTAssertNil(window.attachedSheet)

        // The photo is alone on the screen: the mask that nobody sees stays too.
        model.selectMask(model.recipe.masks[0].id)
        controller.state.isAlone = true
        controller.updateMarks()
        XCTAssertTrue(controller.handle(.delete))
        XCTAssertEqual(model.recipe.masks.count, 1)
        XCTAssertNil(window.attachedSheet)
        controller.state.isAlone = false
        XCTAssertEqual(engine.state.withLock { $0.libraryCalls }, [])
    }

    func testAHeldDeleteKeyStopsAfterTheMask() throws {
        let view = PhotoKeyView(frame: .zero)
        var keys: [PhotoKeyView.Key] = []
        view.onKey = { keys.append($0); return true }
        for isRepeat in [false, true, true] {
            view.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "\u{7F}",
                charactersIgnoringModifiers: "\u{7F}", isARepeat: isRepeat, keyCode: 51)))
        }
        XCTAssertEqual(keys, [.delete])
    }

    func testEscGoesBackOnlyAfterTheToolAndTheMask() async throws {
        let (controller, model) = try await openPage()
        environment.openPhoto(ids[0], context: SearchQuery())
        let route = environment.route
        MaskModels.fill(model, 1)
        model.selectMask(model.recipe.masks[0].id)
        model.pressTool(.brush)
        controller.updateMarks()
        XCTAssertTrue(controller.handle(.escape))
        XCTAssertNil(model.mask.tool)
        XCTAssertTrue(controller.handle(.escape))
        XCTAssertNil(model.mask.selected)
        XCTAssertEqual(environment.route, route)
        XCTAssertTrue(controller.handle(.escape))
        XCTAssertNotEqual(environment.route, route)
    }

    func testATakenMouseIsNoHoldNoDoubleClickAndNoOtherPhoto() async throws {
        let (controller, model) = try await openPage()
        model.set(\.light.exposure, to: 1)
        model.pressPlus()
        model.pressTool(.brush)
        controller.updateMarks()
        let middle = centre(controller), route = environment.route
        for count in 1...2 {
            try send(.leftMouseDown, middle, in: controller, count: count)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertFalse(model.showsBefore)
            try send(.leftMouseUp, middle, in: controller, count: count)
        }
        XCTAssertFalse(environment.shell.fullScreen.isAlone)
        XCTAssertEqual(model.recipe.masks.first?.parts.count, 2, "two dots")

        // The side of the photo, where a click goes to the next one.
        let edge = CGPoint(x: controller.imageView.bounds.width - 10, y: middle.y)
        try send(.leftMouseDown, edge, in: controller)
        try send(.leftMouseUp, edge, in: controller)
        controller.imageView.onSwipe?(1)
        XCTAssertEqual(environment.route, route)
        XCTAssertFalse(controller.state.canStep(.next), "no chevron under the brush")

        // Without the tool all of it is back.
        model.mask.leave()
        controller.updateMarks()
        XCTAssertTrue(controller.state.canStep(.next))
        try send(.leftMouseDown, middle, in: controller)
        try await waitForMask("the original") { model.showsBefore }
        try send(.leftMouseUp, middle, in: controller)
        controller.imageView.onSwipe?(1)
        XCTAssertNotEqual(environment.route, route)
    }

    func testTheArrowsLeaveAPhotoWithAToolAlone() async throws {
        let (controller, model) = try await openPage()
        environment.openPhoto(ids[0], context: SearchQuery())
        let route = environment.route
        MaskModels.fill(model, 1)
        model.selectMask(model.recipe.masks[0].id)
        model.pressTool(.brush)
        controller.updateMarks()
        controller.maskCanvas.pointer.press(at: centre(controller))
        for key in [PhotoKeyView.Key.right, .left] {
            XCTAssertTrue(controller.handle(key), "used, without a sound")
            XCTAssertEqual(environment.route, route)
        }
        XCTAssertNotNil(controller.maskCanvas.pointer.draft, "the stroke goes on")
        XCTAssertEqual(model.mask.tool, .brush)
        XCTAssertNotNil(model.mask.selected)
        controller.maskCanvas.pointer.release(at: centre(controller))

        // Only a mask is selected: nothing on the photo waits for the mouse.
        model.pressTool(.brush)
        controller.updateMarks()
        XCTAssertTrue(controller.handle(.right))
        XCTAssertNotEqual(environment.route, route)
    }

    func testTheNextPhotoDoesNotDeleteAMaskOfTheOneBefore() async throws {
        let (controller, model) = try await openPage()
        MaskModels.fill(model, 2)
        model.selectMask(model.recipe.masks[0].id)
        controller.show(assetID: ids[1], context: SearchQuery())
        // Its edit is still the open one: the next photo is only on its way.
        XCTAssertNil(model.mask.selected)
        XCTAssertFalse(controller.maskCanvas.pointer.handle(.delete), "⌫ is for the photo now")
        XCTAssertEqual(model.recipe.masks.count, 2)
    }

    /// The key alone changes the ring, as on the black AI screen.
    func testTheMinusFollowsTheKey() async throws {
        let (controller, model) = try await openPage()
        model.pressPlus()
        model.pressTool(.brush)
        controller.updateMarks()
        for flags in [NSEvent.ModifierFlags.option, []] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 58)))
            XCTAssertEqual(controller.maskCanvas.showsMinus, flags == .option)
        }
    }

    func testThePhotoStillZoomsUnderATool() async throws {
        let (controller, model) = try await openPage()
        model.pressPlus()
        controller.updateMarks()
        XCTAssertTrue(controller.imageView.zoomEnabled)
        let before = controller.maskCanvas.pointer.places
        controller.imageView.zoomForTesting { $0.zoom(by: 2, around: CGPoint(x: 10, y: 10)) }
        XCTAssertEqual(controller.maskCanvas.pointer.places?.photo, controller.imageView.zoom.imageFrame)
        XCTAssertNotEqual(controller.maskCanvas.pointer.places, before)
    }

    func testAnotherPartOfThePanelPutsTheMaskAway() async throws {
        let (controller, model) = try await openPage()
        for key in [PhotoKeyView.Key.info, .edit] {
            controller.state.panel.show(.edit)
            MaskModels.fill(model, 1)
            model.selectMask(model.recipe.masks[0].id)
            model.pressTool(.brush)
            XCTAssertTrue(controller.handle(key))
            XCTAssertNil(model.mask.tool, "\(key)")
            XCTAssertNil(model.mask.selected, "\(key)")
        }
    }

    func testAnAIEditStartsWithoutATool() async throws {
        let (controller, model) = try await openPage()
        model.pressPlus()
        await controller.aiWillOpen()?.value
        XCTAssertNil(model.mask.tool)
    }
}
