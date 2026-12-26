import AppKit
import RollCore
import RollIngest
import XCTest
@testable import Roll

/// The Crop part without crop mode: turn, flip, the sliders, drawn lines and "Auto".
@MainActor
final class StraightenTests: XCTestCase {
    private let size = CGSize(width: 6000, height: 4000)
    private var notices: [EditNotice] = []

    private func makeModel(
        _ edits: EditPanelModelTests.FakeEdits = .init(), defaults: UserDefaults? = nil
    ) async -> EditPanelModel {
        let model = EditPanelModel(
            assetID: 5, service: edits, debounce: .milliseconds(20), defaults: defaults,
            tell: { [weak self] _, notice in self?.notices.append(notice) })
        await model.load()
        model.sourceSize = size
        return model
    }

    // MARK: Direct changes

    func testTurnFlipAndSlidersChangeThePhotoWithoutCropMode() async {
        let edits = EditPanelModelTests.FakeEdits()
        let model = await makeModel(edits)
        model.rotate(clockwise: true)
        model.flipUpsideDown()
        model.beginCropInteraction(.straightening)
        XCTAssertNotNil(model.cropInteraction, "the thirds lines show while the slider moves")
        model.setVertical(-30)
        model.setHorizontal(12)
        model.straighten(to: 2.5)
        model.endCropInteraction()
        XCTAssertNil(model.cropInteraction)
        XCTAssertFalse(model.isCropping)
        XCTAssertEqual(model.recipe.crop.tilt, CropTilt(angle: 2.5, vertical: -30, horizontal: 12))
        XCTAssertEqual(model.recipe.changeCount(.crop), 4)
        await model.flush()
        let saved = await edits.stored
        XCTAssertEqual(saved, model.recipe)
    }

    func testTheEdgesThatStraightenTakesAreNoSecondChange() async {
        let model = await makeModel()
        model.straighten(to: 3)
        XCTAssertNotEqual(model.recipe.crop.rect, .full)
        XCTAssertEqual(model.recipe.changeCount(.crop, sourceSize: size), 1)
        model.setVertical(-20)
        XCTAssertEqual(model.recipe.changeCount(.crop, sourceSize: size), 2)
        model.setCropPixelRect(CGRect(x: 2000, y: 1500, width: 900, height: 600))
        XCTAssertEqual(model.recipe.changeCount(.crop, sourceSize: size), 3)
    }

    func testTheCropGrowsBackWhenTheSlidersGoBack() async {
        let model = await makeModel()
        model.straighten(to: 12)
        model.setVertical(40)
        XCTAssertNotEqual(model.recipe.crop.rect, .full)
        model.setVertical(0)
        model.straighten(to: 0)
        XCTAssertTrue(model.recipe.isIdentity)
    }

    func testAShapeStartsCropModeAndOnceMoreTurnsIt() async {
        let model = await makeModel()
        model.pressShape(.ratio(width: 4, height: 5))
        XCTAssertTrue(model.isCropping)
        XCTAssertEqual(model.recipe.crop.pixelRatio(sourceSize: size)!, 0.8, accuracy: 0.001, "4:5 is tall, also on a wide photo")
        model.pressShape(.ratio(width: 4, height: 5))
        XCTAssertEqual(model.recipe.crop.pixelRatio(sourceSize: size)!, 1.25, accuracy: 0.001)
        model.applyCrop()
        // Later the first press only shows the frame.
        let crop = model.recipe.crop
        model.pressShape(.ratio(width: 4, height: 5))
        XCTAssertTrue(model.isCropping)
        XCTAssertEqual(model.recipe.crop, crop)
        model.pressShape(.original)
        XCTAssertTrue(model.recipe.crop.isDefault)
    }

    func testTheGridIconIsRemembered() async throws {
        let name = "StraightenTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = await makeModel(defaults: defaults)
        XCTAssertFalse(model.keepsThirds)
        model.keepsThirds = true
        let next = await makeModel(defaults: defaults)
        XCTAssertTrue(next.keepsThirds)
    }

    // MARK: Drawn lines

    /// Draws a line from a to b, in pixels of the crop frame.
    private func draw(_ model: EditPanelModel, _ from: CGPoint, _ to: CGPoint) {
        model.pressLine(at: from, reach: 100)
        model.dragLine(to: CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2))
        model.dragLine(to: to)
        model.releaseLine()
    }

    /// The way of a line of the photo in the crop frame.
    private func way(_ line: StraightLine, _ model: EditPanelModel) -> CGVector {
        let geometry = model.recipe.crop.geometry(sourceSize: size)
        let a = geometry.framePoint(ofPhoto: line.start), b = geometry.framePoint(ofPhoto: line.end)
        return CGVector(dx: b.x - a.x, dy: b.y - a.y)
    }

    func testTwoLinesMakeTheWallsUpright() async throws {
        let edits = EditPanelModelTests.FakeEdits()
        let model = await makeModel(edits)
        model.beginDrawing()
        XCTAssertTrue(model.isDrawing)
        XCTAssertTrue(model.holdsPhoto)
        draw(model, CGPoint(x: 1500, y: 800), CGPoint(x: 1250, y: 3200))
        XCTAssertEqual(model.recipe.crop.tilt, .zero, "one line says nothing yet")
        draw(model, CGPoint(x: 4500, y: 800), CGPoint(x: 4750, y: 3200))
        XCTAssertLessThan(model.recipe.crop.vertical, -10)
        for line in try XCTUnwrap(model.drawnLines).lines {
            XCTAssertLessThan(abs(way(line, model).dx / way(line, model).dy), 0.004)
        }
        try await Task.sleep(for: .milliseconds(80))
        var saves = await edits.saved.count
        XCTAssertEqual(saves, 0, "nothing saves while the user draws")

        let tilt = model.recipe.crop.tilt
        model.endDrawing()
        XCTAssertFalse(model.isDrawing)
        XCTAssertEqual(model.recipe.crop.tilt, tilt)
        await model.flush()
        saves = await edits.saved.count
        XCTAssertEqual(saves, 1)
    }

    func testEscapeDropsWhatTheLinesDid() async {
        var stored = EditRecipe()
        stored.crop.straighten(to: 4, base: .full, sourceSize: size)
        let edits = EditPanelModelTests.FakeEdits(stored: stored)
        let model = await makeModel(edits)
        model.beginDrawing()
        draw(model, CGPoint(x: 1500, y: 800), CGPoint(x: 1300, y: 3000))
        draw(model, CGPoint(x: 4500, y: 800), CGPoint(x: 4700, y: 3000))
        XCTAssertNotEqual(model.recipe, stored)
        model.cancelDrawing()
        XCTAssertFalse(model.isDrawing)
        XCTAssertEqual(model.recipe, stored)
        await model.flush()
        let saves = await edits.saved.count
        XCTAssertEqual(saves, 0)
    }

    func testAtMostFourLinesAndAClickIsNone() async throws {
        let model = await makeModel()
        model.beginDrawing()
        draw(model, CGPoint(x: 3000, y: 2000), CGPoint(x: 3010, y: 2004))
        XCTAssertEqual(model.drawnLines?.lines.count, 0, "a click is no line")
        for x in [600.0, 1800, 3000, 4200, 5400] { draw(model, CGPoint(x: x, y: 500), CGPoint(x: x, y: 3400)) }
        XCTAssertEqual(model.drawnLines?.lines.count, 4)
        XCTAssertEqual(model.recipe.crop.tilt, .zero, "they are straight")

        // An end can move: the line goes with it, and the photo follows when the button goes up.
        model.pressLine(at: CGPoint(x: 640, y: 540), reach: 100)
        XCTAssertEqual(model.drawnLines?.held, DrawnLines.Held(index: 0, isStart: true))
        model.dragLine(to: CGPoint(x: 1000, y: 500))
        model.releaseLine()
        XCTAssertEqual(try XCTUnwrap(model.drawnLines).lines[0].start.x, 1000, accuracy: 1)
        XCTAssertNotEqual(model.recipe.crop.tilt, .zero)

        for _ in 0..<3 { model.removeLastLine() }
        XCTAssertEqual(model.drawnLines?.lines.count, 1)
        XCTAssertEqual(model.recipe.crop.tilt, .zero, "one line alone does nothing")
    }

    func testAnotherChangeOfTheCropEndsTheDrawing() async {
        let model = await makeModel()
        model.beginDrawing()
        model.setVertical(10)
        XCTAssertFalse(model.isDrawing)
        model.beginDrawing()
        model.beginCrop()
        XCTAssertFalse(model.isDrawing)
        XCTAssertTrue(model.isCropping)
        model.beginDrawing()
        XCTAssertFalse(model.isCropping, "the lines are drawn on the cropped photo")
        await model.flush()
        XCTAssertFalse(model.isDrawing, "leaving the photo ends it")
    }

    // MARK: Auto

    /// A wall with dark windows that is straight once the photo has `tilt`.
    private func wall(_ tilt: CropTilt) throws -> CGImage {
        let size = CGSize(width: 900, height: 600)
        let geometry = CropGeometry(frame: size, angle: tilt.angle, vertical: tilt.vertical, horizontal: tilt.horizontal)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 900, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 0.8, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        context.translateBy(x: 0, y: 600)
        context.scaleBy(x: 1, y: -1)
        context.setFillColor(gray: 0.2, alpha: 1)
        for x in [150.0, 350, 550] {
            for y in [100.0, 320] {
                let corners = [CGPoint(x: x, y: y), CGPoint(x: x + 130, y: y), CGPoint(x: x + 130, y: y + 160), CGPoint(x: x, y: y + 160)]
                context.addLines(between: corners.map(geometry.photoPoint(ofFrame:)))
                context.closePath()
            }
        }
        context.fillPath()
        return try XCTUnwrap(context.makeImage())
    }

    func testAutoSetsTheSlidersOrSaysWhyNot() async throws {
        let model = await makeModel()
        let tilted = try wall(CropTilt(angle: -3, vertical: -30))
        var asked: [EditRecipe] = []
        model.picture = { recipe, _ in
            asked.append(recipe)
            return tilted
        }
        model.set(\.light.exposure, to: 2)
        await model.straightenByLines()
        XCTAssertEqual(model.recipe.crop.angle, -3, accuracy: 0.4)
        XCTAssertEqual(model.recipe.crop.vertical, -30, accuracy: 6)
        XCTAssertEqual(notices, [])
        XCTAssertFalse(model.isCropping)
        XCTAssertTrue(asked[0].isIdentity, "it looks at the photo without its edits")

        let tilt = model.recipe.crop.tilt
        await model.straightenByLines()
        XCTAssertEqual(notices, [.straightAlready])
        XCTAssertEqual(model.recipe.crop.tilt, tilt)

        let empty = try XCTUnwrap(CGContext(
            data: nil, width: 900, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage())
        model.picture = { _, _ in empty }
        await model.straightenByLines()
        XCTAssertEqual(notices.last, .noLines)
        XCTAssertEqual(model.recipe.crop.tilt, tilt, "nothing changes when it finds nothing")
    }

    func testAutoDoesNotChangeAPhotoThatWasLeft() async throws {
        let edits = EditPanelModelTests.FakeEdits()
        let model = await makeModel(edits)
        let tilted = try wall(CropTilt(angle: -3, vertical: -30))
        model.picture = { _, _ in
            try? await Task.sleep(for: .milliseconds(80))
            return tilted
        }
        let auto = Task { await model.straightenByLines() }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(model.isFindingLines)
        await model.flush()
        await auto.value
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertEqual(notices, [])
        try await Task.sleep(for: .milliseconds(60))
        let saves = await edits.saved.count
        XCTAssertEqual(saves, 0)
    }
}

/// What lies over the photo.
@MainActor
final class PhotoMarksTests: XCTestCase {
    private let photo = CGRect(x: 50, y: 20, width: 900, height: 600)

    private func makeModel() async -> EditPanelModel {
        let model = EditPanelModel(assetID: 5, service: EditPanelModelTests.FakeEdits(), defaults: nil)
        await model.load()
        model.sourceSize = CGSize(width: 6000, height: 4000)
        return model
    }

    func testTheThirdsShowWhileSomethingMovesOrWithTheIcon() async {
        let model = await makeModel()
        let marks = PhotoMarksView(frame: CGRect(x: 0, y: 0, width: 1000, height: 640))
        func showsThirds(isEditing: Bool = true) -> Bool {
            marks.show(model, photo: photo, isEditing: isEditing)
            return marks.content.showsThirds
        }
        XCTAssertFalse(showsThirds())
        XCTAssertTrue(marks.isHidden)
        model.beginCropInteraction(.straightening)
        XCTAssertTrue(showsThirds())
        XCTAssertTrue(marks.content.showsFineGrid)
        model.endCropInteraction()
        XCTAssertFalse(showsThirds())
        model.keepsThirds = true
        XCTAssertTrue(showsThirds())
        XCTAssertFalse(showsThirds(isEditing: false), "not on a photo that nobody edits")
        model.beginCrop()
        XCTAssertFalse(showsThirds(), "the crop overlay draws its own")
    }

    func testTheTagShowsWithTheOriginal() async {
        let model = await makeModel()
        let marks = PhotoMarksView(frame: CGRect(x: 0, y: 0, width: 1000, height: 640))
        model.set(\.light.exposure, to: 1)
        marks.show(model, photo: photo, isEditing: false)
        XCTAssertFalse(marks.content.showsOriginalTag)
        model.showBefore(true)
        marks.show(model, photo: photo, isEditing: false)
        XCTAssertTrue(marks.content.showsOriginalTag)
        XCTAssertFalse(marks.isHidden)
        XCTAssertNil(marks.hitTest(CGPoint(x: 100, y: 100)), "the mouse goes to the photo")
    }

    func testTheMouseDrawsOnTheCroppedPhoto() async throws {
        let model = await makeModel()
        model.beginCrop()
        model.setCropPixelRect(CGRect(x: 3000, y: 1000, width: 3000, height: 2000))
        model.applyCrop()
        let marks = PhotoMarksView(frame: CGRect(x: 0, y: 0, width: 1000, height: 640))
        let window = NSWindow(contentRect: marks.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = marks
        model.beginDrawing()
        marks.show(model, photo: photo, isEditing: true)
        XCTAssertNotNil(marks.hitTest(CGPoint(x: 100, y: 100)))
        // The window counts y up.
        func event(_ type: NSEvent.EventType, _ x: Double, _ y: Double) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 640 - y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        marks.mouseDown(with: try event(.leftMouseDown, 50, 20))
        marks.mouseDragged(with: try event(.leftMouseDragged, 500, 320))
        marks.mouseUp(with: try event(.leftMouseUp, 500, 320))
        let line = try XCTUnwrap(model.drawnLines?.lines.first)
        XCTAssertEqual(line.start.x, 3000, accuracy: 1)
        XCTAssertEqual(line.start.y, 1000, accuracy: 1)
        XCTAssertEqual(line.end.x, 4500, accuracy: 1)
        XCTAssertEqual(line.end.y, 2000, accuracy: 1)
        marks.show(model, photo: photo, isEditing: true)
        XCTAssertEqual(try XCTUnwrap(marks.content.lines.first).end.x, 500, accuracy: 0.5)
    }

    // MARK: Hold

    func testAHoldNeedsTimeAndNoMove() {
        var hold = PhotoHold()
        XCTAssertFalse(hold.begin(), "nobody pressed")
        hold.press(at: .zero)
        XCTAssertFalse(hold.move(to: CGPoint(x: 2, y: 2), ends: false), "a hand that shakes")
        XCTAssertTrue(hold.move(to: CGPoint(x: 9, y: 0), ends: false), "a drag")
        XCTAssertFalse(hold.end(), "nothing was shown")
        XCTAssertFalse(hold.begin())

        hold.press(at: .zero)
        XCTAssertTrue(hold.begin())
        XCTAssertFalse(hold.move(to: CGPoint(x: 40, y: 0), ends: false), "the original stays until the button goes up")
        XCTAssertTrue(hold.move(to: CGPoint(x: 40, y: 0), ends: true), "in the importer it is a throw")
        XCTAssertTrue(hold.end())
        XCTAssertFalse(hold.end())
    }
}
