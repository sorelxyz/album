import CoreGraphics
import Foundation
import RollCore
import XCTest
@testable import Roll

/// The pure geometry of the crop overlay.
final class CropOverlayGeometryTests: XCTestCase {
    private let frame = CGSize(width: 6000, height: 4000)

    private func assertRect(
        _ rect: CGRect, _ expected: CGRect, accuracy: Double = 0.5, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(rect.minX, expected.minX, accuracy: accuracy, "x", file: file, line: line)
        XCTAssertEqual(rect.minY, expected.minY, accuracy: accuracy, "y", file: file, line: line)
        XCTAssertEqual(rect.width, expected.width, accuracy: accuracy, "width", file: file, line: line)
        XCTAssertEqual(rect.height, expected.height, accuracy: accuracy, "height", file: file, line: line)
    }

    func testCornerDragKeepsALockedAspect() {
        let geometry = CropGeometry(frame: frame, angle: 0)
        let square = CGRect(x: 1000, y: 0, width: 4000, height: 4000)
        // Smaller: the top-left corner stays put.
        let smaller = CropOverlayGeometry.resize(
            square, handle: .bottomRight, to: CGPoint(x: 4000, y: 2500), ratio: 1, geometry: geometry, minSide: 100)
        assertRect(smaller, CGRect(x: 1000, y: 0, width: 3000, height: 3000))
        // Past the frame: it stops at the border, still square.
        let past = CropOverlayGeometry.resize(
            smaller, handle: .bottomRight, to: CGPoint(x: 5800, y: 4600), ratio: 1, geometry: geometry, minSide: 100)
        XCTAssertEqual(past.width, past.height, accuracy: 0.01)
        XCTAssertEqual(past.maxY, 4000, accuracy: 0.5)
        XCTAssertEqual(past.minX, 1000, accuracy: 0.01)
        XCTAssertTrue(geometry.contains(past))
        // Through the anchor: never smaller than the minimum.
        let tiny = CropOverlayGeometry.resize(
            square, handle: .topLeft, to: CGPoint(x: 9000, y: 9000), ratio: 1, geometry: geometry, minSide: 100)
        assertRect(tiny, CGRect(x: 4900, y: 3900, width: 100, height: 100))

        // 3:2 from the top-right corner: the opposite (bottom-left) corner stays.
        let wide = CGRect(x: 0, y: 1000, width: 3000, height: 2000)
        let grown = CropOverlayGeometry.resize(
            wide, handle: .topRight, to: CGPoint(x: 4500, y: 900), ratio: 1.5, geometry: geometry, minSide: 100)
        assertRect(grown, CGRect(x: 0, y: 0, width: 4500, height: 3000))
    }

    func testEdgeDragKeepsALockedAspectAroundTheCentre() {
        let geometry = CropGeometry(frame: frame, angle: 0)
        let rect = CGRect(x: 1000, y: 1000, width: 3000, height: 2000)
        let wider = CropOverlayGeometry.resize(
            rect, handle: .right, to: CGPoint(x: 4600, y: 0), ratio: 1.5, geometry: geometry, minSide: 100)
        assertRect(wider, CGRect(x: 1000, y: 800, width: 3600, height: 2400))
        XCTAssertEqual(wider.midY, rect.midY, accuracy: 0.01)
    }

    func testFreeDragSlidesAlongTheBorder() {
        let geometry = CropGeometry(frame: frame, angle: 0)
        let rect = CGRect(x: 1000, y: 1000, width: 2000, height: 1000)
        let dragged = CropOverlayGeometry.resize(
            rect, handle: .topLeft, to: CGPoint(x: -500, y: 500), ratio: nil, geometry: geometry, minSide: 100)
        assertRect(dragged, CGRect(x: 0, y: 500, width: 3000, height: 1500))
        let edge = CropOverlayGeometry.resize(
            rect, handle: .bottom, to: CGPoint(x: 0, y: 2600), ratio: nil, geometry: geometry, minSide: 100)
        assertRect(edge, CGRect(x: 1000, y: 1000, width: 2000, height: 1600))
    }

    func testDragsStayOnTheStraightenedPhoto() {
        let geometry = CropGeometry(frame: frame, angle: 10)
        let start = geometry.constrained(CGRect(x: 2000, y: 1500, width: 2000, height: 1000))
        let resized = CropOverlayGeometry.resize(
            start, handle: .topLeft, to: CGPoint(x: -1000, y: -1000), ratio: 2, geometry: geometry, minSide: 100)
        XCTAssertTrue(geometry.contains(resized))
        XCTAssertEqual(resized.width / resized.height, 2, accuracy: 0.001)
        XCTAssertGreaterThan(resized.width, start.width)
        XCTAssertEqual(resized.maxX, start.maxX, accuracy: 0.01, "the anchor stays")

        let moved = CropOverlayGeometry.move(start, by: CGSize(width: -9000, height: 0), geometry: geometry)
        XCTAssertTrue(geometry.contains(moved))
        XCTAssertLessThan(moved.minX, start.minX)
        XCTAssertEqual(moved.size.width, start.size.width, accuracy: 0.001)
        // A move that fits is exact.
        let small = CropOverlayGeometry.move(start, by: CGSize(width: 100, height: -50), geometry: geometry)
        assertRect(small, start.offsetBy(dx: 100, dy: -50), accuracy: 0.001)
    }

    func testViewMappingAndHandles() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 800)
        let fitted = CropOverlayGeometry.fittedRect(frame: frame, in: bounds)
        assertRect(fitted, CGRect(x: 0, y: 133.33, width: 800, height: 533.33), accuracy: 0.01)
        let view = CropOverlayGeometry.viewRect(CGRect(x: 1500, y: 1000, width: 3000, height: 2000), frame: frame, fitted: fitted)
        assertRect(view, CGRect(x: 200, y: 266.67, width: 400, height: 266.67), accuracy: 0.01)
        let back = CropOverlayGeometry.pixelPoint(CGPoint(x: 200, y: 266.67), frame: frame, fitted: fitted)
        XCTAssertEqual(back.x, 1500, accuracy: 0.1)
        XCTAssertEqual(back.y, 1000, accuracy: 0.1)

        XCTAssertEqual(CropOverlayGeometry.handle(at: CGPoint(x: 203, y: 270), cropInView: view), .topLeft)
        XCTAssertEqual(CropOverlayGeometry.handle(at: CGPoint(x: 400, y: 532), cropInView: view), .bottom)
        XCTAssertEqual(CropOverlayGeometry.handle(at: CGPoint(x: 598, y: 400), cropInView: view), .right)
        XCTAssertNil(CropOverlayGeometry.handle(at: CGPoint(x: 400, y: 400), cropInView: view))
        XCTAssertNil(CropOverlayGeometry.handle(at: CGPoint(x: 100, y: 100), cropInView: view))
    }

    func testAngleDeltaIsClockwiseOnScreen() {
        let centre = CGPoint(x: 100, y: 100)
        // y is down: from the right to below the centre is a quarter turn clockwise.
        XCTAssertEqual(CropOverlayGeometry.angleDelta(from: CGPoint(x: 200, y: 100), to: CGPoint(x: 100, y: 200), around: centre), 90, accuracy: 0.001)
        XCTAssertEqual(CropOverlayGeometry.angleDelta(from: CGPoint(x: 200, y: 100), to: CGPoint(x: 100, y: 0), around: centre), -90, accuracy: 0.001)
        XCTAssertEqual(CropOverlayGeometry.angleDelta(from: CGPoint(x: 0, y: 101), to: CGPoint(x: 0, y: 99), around: centre), 1.15, accuracy: 0.01)
    }

    func testAspectTitles() {
        XCTAssertEqual(CropAspect.original.title, "Original")
        XCTAssertEqual(CropAspect.free.title, "Free")
        XCTAssertEqual(CropAspect.presets.map { $0.shapeTitle() }, ["1:1", "4:5", "3:2", "16:9", "5:7"])
        XCTAssertEqual(CropAspect.ratio(width: 2.35, height: 1).title, "2.35 × 1")
        XCTAssertEqual(CropFormat.angle(1.46), "+1.5°")
        XCTAssertEqual(CropFormat.angle(-12), "−12.0°")
        XCTAssertEqual(CropFormat.angle(0.01), "0.0°")
        XCTAssertEqual(CropAspect.ratio(width: 4, height: 5).shapeTitle(isTall: false), "5:4", "turned")
        XCTAssertEqual(CropAspect.ratio(width: 4, height: 5).shapeTitle(isTall: true), "4:5")
        XCTAssertEqual(CropAspect.original.shapeTitle(isTall: true), "Original")
    }

    func testAnOldEditKeepsItsShapeInTheRow() {
        XCTAssertEqual(CropControls.shapes(for: .original).count, 7)
        XCTAssertEqual(CropControls.shapes(for: .ratio(width: 2, height: 3)).count, 7, "2:3 is 3:2, turned")
        XCTAssertEqual(CropControls.shapes(for: .ratio(width: 16, height: 10)).last, .ratio(width: 16, height: 10))
    }
}

/// Crop mode of the edit model: constrain after straighten, saves only when it ends, Esc.
@MainActor
final class CropModelTests: XCTestCase {
    private let size = CGSize(width: 6000, height: 4000)

    private func makeModel(_ edits: EditPanelModelTests.FakeEdits) async -> EditPanelModel {
        let model = EditPanelModel(assetID: 3, service: edits, debounce: .milliseconds(20))
        await model.load()
        model.sourceSize = size
        return model
    }

    func testStraightenConstrainsTheCropAndTurningBackGivesItBack() async {
        let model = await makeModel(EditPanelModelTests.FakeEdits())
        model.setCropAspect(.ratio(width: 1, height: 1))
        let square = model.recipe.crop.pixelRect(sourceSize: size)
        model.beginCropInteraction(.straightening)
        XCTAssertEqual(model.cropInteraction, .straightening)
        XCTAssertTrue(model.isAdjusting)
        model.straighten(to: 10)
        let tilted = model.recipe.crop.pixelRect(sourceSize: size)
        let geometry = CropGeometry(frame: size, angle: 10)
        XCTAssertTrue(geometry.contains(tilted))
        XCTAssertEqual(tilted.width, tilted.height, accuracy: 0.5, "the aspect stays locked")
        XCTAssertLessThan(tilted.width, square.width)
        model.straighten(to: 0)
        XCTAssertEqual(model.recipe.crop.pixelRect(sourceSize: size).width, square.width, accuracy: 0.5)
        model.endCropInteraction()
        XCTAssertNil(model.cropInteraction)
        XCTAssertFalse(model.isAdjusting)

        // A crop from the overlay that leaves the tilted photo is constrained.
        model.straighten(to: -8)
        model.setCropPixelRect(CGRect(x: 0, y: 0, width: 6000, height: 4000))
        XCTAssertTrue(CropGeometry(frame: size, angle: -8).contains(model.recipe.crop.pixelRect(sourceSize: size)))
    }

    func testCropModeSavesOnlyWhenDone() async throws {
        let edits = EditPanelModelTests.FakeEdits()
        let model = await makeModel(edits)
        XCTAssertTrue(model.canCrop)
        model.beginCrop()
        XCTAssertTrue(model.isCropping)
        model.rotate(clockwise: true)
        model.setCropAspect(.ratio(width: 4, height: 5))
        model.set(\.light.exposure, to: 0.5)
        XCTAssertTrue(model.hasEdits)
        try await Task.sleep(for: .milliseconds(120))
        let savedWhileCropping = await edits.saved.count
        XCTAssertEqual(savedWhileCropping, 0, "nothing saves in crop mode")

        model.applyCrop()
        XCTAssertFalse(model.isCropping)
        await model.flush()
        let saved = await edits.saved
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.last?.crop.quarterTurns, 1)
        XCTAssertEqual(saved.last?.crop.aspect, .ratio(width: 4, height: 5))
        XCTAssertEqual(saved.last?.light.exposure, 0.5)
    }

    func testEscapeGivesBackTheCropAndSavesNothing() async throws {
        var stored = EditRecipe()
        stored.crop.setAspect(.ratio(width: 16, height: 9), sourceSize: size)
        let edits = EditPanelModelTests.FakeEdits(stored: stored)
        let model = await makeModel(edits)
        XCTAssertEqual(model.recipe, stored)

        model.pressShape(.ratio(width: 1, height: 1))
        XCTAssertTrue(model.isCropping, "a shape needs its frame on the photo")
        model.rotate(clockwise: false)
        model.straighten(to: 12)
        model.cancelCrop()
        XCTAssertFalse(model.isCropping)
        XCTAssertEqual(model.recipe, stored)
        await model.flush()
        let saved = await edits.saved
        XCTAssertEqual(saved.count, 0)
        XCTAssertTrue(model.hasEdits)
    }

    func testCropEyeAndCropModePreview() async {
        let model = await makeModel(EditPanelModelTests.FakeEdits())
        model.rotate(clockwise: true)
        model.applyCrop()
        XCTAssertEqual(model.previewRecipe.outputSize(sourceSize: size), CGSize(width: 4000, height: 6000))
        model.toggleVisibility(.crop)
        XCTAssertEqual(model.previewRecipe.outputSize(sourceSize: size), size)
        // Crop mode always shows the crop.
        model.beginCrop()
        XCTAssertFalse(model.isHidden(.crop))
        XCTAssertTrue(model.previewRecipe.crop.enabled)
        model.applyCrop()
        model.reset(.crop)
        XCTAssertTrue(model.recipe.isIdentity)
    }

    func testNoCropBeforeTheOriginalIsOpen() async {
        let model = EditPanelModel(assetID: 3, service: EditPanelModelTests.FakeEdits())
        await model.load()
        XCTAssertFalse(model.canCrop)
        model.beginCrop()
        model.rotate(clockwise: true)
        XCTAssertFalse(model.isCropping)
        XCTAssertEqual(model.recipe, EditRecipe())
    }
}

/// Fix round 1 of the crop mode.
@MainActor
final class CropModeFixTests: XCTestCase {
    private let size = CGSize(width: 6000, height: 4000)

    private func makeModel(_ edits: EditPanelModelTests.FakeEdits = .init()) async -> EditPanelModel {
        let model = EditPanelModel(assetID: 4, service: edits, debounce: .milliseconds(20))
        await model.load()
        model.sourceSize = size
        return model
    }

    func testBeforeIsOffInCropModeAndDoneShowsTheCrop() async {
        let model = await makeModel()
        model.toggleBefore()
        XCTAssertTrue(model.showsBefore)
        model.beginCrop()
        XCTAssertFalse(model.showsBefore, "crop mode starts on After")
        model.rotate(clockwise: true)
        model.toggleBefore()
        XCTAssertFalse(model.showsBefore, "Before/After does nothing in crop mode")
        model.beforeKey(down: true)
        model.beforeKey(down: false)
        XCTAssertFalse(model.showsBefore)
        model.applyCrop()
        XCTAssertFalse(model.showsBefore)
        XCTAssertEqual(model.previewRecipe.outputSize(sourceSize: size), CGSize(width: 4000, height: 6000))
    }

    func testEscapeGivesBackTheHiddenEye() async {
        let model = await makeModel()
        model.rotate(clockwise: true)
        model.applyCrop()
        model.toggleVisibility(.crop)
        XCTAssertTrue(model.isHidden(.crop))
        model.beginCrop()
        XCTAssertFalse(model.isHidden(.crop))
        model.straighten(to: 5)
        model.cancelCrop()
        XCTAssertTrue(model.isHidden(.crop))
        XCTAssertEqual(model.recipe.crop.angle, 0)

        // Done keeps the crop visible.
        model.beginCrop()
        model.applyCrop()
        XCTAssertFalse(model.isHidden(.crop))
    }

    func testAnAspectChoiceAloneSavesNoEdit() async {
        let edits = EditPanelModelTests.FakeEdits()
        let model = await makeModel(edits)
        model.setCropAspect(.free)
        XCTAssertTrue(model.isEdited(.crop), "Reset can take the aspect back to Original")
        model.applyCrop()
        XCTAssertFalse(model.hasEdits)
        await model.flush()
        let stored = await edits.stored
        XCTAssertNil(stored)
        model.reset(.crop)
        XCTAssertEqual(model.recipe.crop.aspect, .original)
        XCTAssertFalse(model.isEdited(.crop))
    }

    func testStraightenResetInALaterSessionGivesTheFullCrop() async {
        var stored = EditRecipe()
        stored.crop.straighten(to: 10, base: .full, sourceSize: size)
        stored.light.exposure = 0.3
        let model = await makeModel(.init(stored: stored))
        XCTAssertLessThan(model.recipe.crop.pixelRect(sourceSize: size).width, 6000)
        model.straighten(to: 0)
        XCTAssertEqual(model.recipe.crop, EditRecipe.Crop())
    }

    /// An open photo with the edit list beside it.
    private func openPhoto(_ model: EditPanelModel) -> PhotoViewState {
        let state = PhotoViewState()
        let asset = Asset(
            id: 7, contentHash: "ab", originalName: "P1000001.RW2", kind: .photo, captureDate: Date(), byteSize: 10,
            remoteID: "0123456789abcdefghjkmnpqrs")
        state.details = PhotoDetails(
            asset: asset, subjects: [], people: [], collections: [], jobs: [], personCovers: [:], collectionCovers: [:])
        state.panel = PhotoPanel(defaults: nil)
        state.panel.show(.edit)
        state.edit = model
        return state
    }

    func testTheDetailsIconAppliesCropMode() async {
        let model = await makeModel()
        let state = openPhoto(model)
        model.beginCrop()
        model.rotate(clockwise: true)
        XCTAssertTrue(model.isCropping)
        state.press(.details)
        XCTAssertEqual(state.shownTab, .details)
        XCTAssertFalse(model.isCropping)
        XCTAssertEqual(model.recipe.crop.quarterTurns, 1, "leaving the list keeps the crop, like Done")
        state.press(.edit)
        XCTAssertEqual(state.shownTab, .edit)
    }

    func testClosingThePanelAppliesCropMode() async {
        let model = await makeModel()
        let state = openPhoto(model)
        model.beginCrop()
        model.rotate(clockwise: true)
        state.press(.edit)
        XCTAssertNil(state.shownTab)
        XCTAssertFalse(model.isCropping)
        XCTAssertEqual(model.recipe.crop.quarterTurns, 1)
    }
}
