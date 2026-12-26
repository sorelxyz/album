import CoreGraphics
import RollCore
import RollIngest
import XCTest
@testable import Roll

/// What a click, a drag and a key do with the tools of a mask, without a view.
@MainActor
final class MaskPointerTests: XCTestCase {
    /// The photo fills a canvas of 600 × 400 points.
    private let photo = CGRect(x: 0, y: 0, width: 600, height: 400)
    private let onLeft = CGPoint(x: 100, y: 200), between = CGPoint(x: 300, y: 200), onRight = CGPoint(x: 500, y: 200)

    private func makePointer(_ model: EditPanelModel, _ things: FakeThings = FakeThings()) -> MaskPointer {
        let pointer = MaskPointer()
        pointer.makeFinder = { things }
        pointer.use(model, photo: photo, isEditing: true)
        return pointer
    }

    private func press(_ tool: MaskTool, _ model: EditPanelModel, _ pointer: MaskPointer) {
        if model.mask.tool == nil, model.mask.selected == nil { model.pressPlus() }
        if model.mask.tool != tool { model.pressTool(tool) }
        pointer.use(model, photo: photo, isEditing: true)
    }

    private func click(_ pointer: MaskPointer, _ point: CGPoint, adds: Bool = false, takesAway: Bool = false) async {
        pointer.press(at: point, adds: adds, takesAway: takesAway)
        pointer.release(at: point)
        await pointer.clicks?.value
    }

    private func drag(_ pointer: MaskPointer, _ points: [CGPoint], takesAway: Bool = false) {
        pointer.press(at: points[0], takesAway: takesAway)
        for point in points.dropFirst() { pointer.drag(to: point) }
        pointer.release(at: points[points.count - 1])
    }

    private func assertPoint(
        _ point: CGPoint?, _ expected: CGPoint, accuracy: Double = 0.001, _ message: String = "", line: UInt = #line
    ) {
        XCTAssertEqual(point?.x ?? .nan, expected.x, accuracy: accuracy, message, line: line)
        XCTAssertEqual(point?.y ?? .nan, expected.y, accuracy: accuracy, message, line: line)
    }

    // MARK: Click

    func testAClickMakesAMaskAndSelectsIt() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.click, model, pointer)
        await click(pointer, onLeft)
        XCTAssertEqual(model.recipe.masks.map(\.parts), [[.init(.picture(FakeThings.left))]])
        XCTAssertEqual(model.mask.selected, model.recipe.masks.first?.id)
        XCTAssertNotNil(model.mask.selected)
        XCTAssertEqual(model.mask.tool, .click, "the next click is the next thing")
        await click(pointer, onRight)
        XCTAssertEqual(model.recipe.masks.count, 2)
        XCTAssertEqual(model.mask.selected, model.recipe.masks.last?.id)
    }

    func testAClickOnAMaskedThingSelectsIt() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.click, model, pointer)
        await click(pointer, onLeft)
        await click(pointer, onRight)
        let first = model.recipe.masks.first?.id
        await click(pointer, onLeft)
        XCTAssertEqual(model.recipe.masks.count, 2)
        XCTAssertNotNil(first)
        XCTAssertEqual(model.mask.selected, first)
    }

    /// The same thing, found in the small copy of the photo or by another macOS, has slightly other edges.
    func testAThingWithSlightlyOtherEdgesIsTheSame() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        let before = FakeThings.picture(CGRect(x: 0, y: 4, width: 104, height: 196))
        model.change { $0.masks = [EditMask(parts: [.init(.picture(before))])] }
        press(.click, model, pointer)
        await click(pointer, onLeft)
        XCTAssertEqual(model.recipe.masks.count, 1)
        XCTAssertEqual(model.mask.selected, model.recipe.masks.first?.id)
    }

    func testShiftAddsAndOptionTakesAway() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.click, model, pointer)
        await click(pointer, onLeft, takesAway: true)
        XCTAssertEqual(model.recipe.masks, [], "there is nothing to take away from")
        await click(pointer, onLeft)
        await click(pointer, onRight, adds: true)
        let both: [EditMask.Part] = [.init(.picture(FakeThings.left)), .init(.picture(FakeThings.right))]
        XCTAssertEqual(model.recipe.masks.map(\.parts), [both])
        await click(pointer, onRight, adds: true)
        XCTAssertEqual(model.recipe.masks.map(\.parts), [both], "it is in the mask already")
        await click(pointer, onRight, takesAway: true)
        XCTAssertEqual(model.recipe.masks.map(\.parts), [both + [.init(.picture(FakeThings.right), adds: false)]])
        await click(pointer, onRight, adds: true)
        XCTAssertEqual(model.recipe.masks.first?.parts.count, 4, "and in again")
    }

    func testAClickBesideTheThingsSaysItOncePerPhoto() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        var said: [String] = []
        pointer.say = { said.append($0) }
        pointer.isMacOS27 = false
        press(.click, model, pointer)
        await click(pointer, between)
        await click(pointer, between)
        XCTAssertEqual(said, ["With macOS 27, you can click on anything."])
        XCTAssertEqual(model.recipe.masks, [])

        let next = await MaskModels.make(), nextPointer = makePointer(next, FakeThings(findsAnything: true))
        nextPointer.say = { said.append($0) }
        press(.click, next, nextPointer)
        await click(nextPointer, between)
        XCTAssertEqual(said.count, 1, "this finder can do it already")
    }

    /// An Album that was made without the finder of macOS 27 finds the same things there: it promises nothing.
    func testAClickBesideTheThingsOnMacOS27() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        var said: [String] = []
        pointer.say = { said.append($0) }
        pointer.isMacOS27 = true
        press(.click, model, pointer)
        await click(pointer, between)
        await click(pointer, between)
        XCTAssertEqual(said, ["Click finds people, animals and large objects."])
    }

    func testNothingStandsOutStartsWithTheBrush() async throws {
        let model = await MaskModels.make(), pointer = makePointer(model, FakeThings(isEmpty: true))
        XCTAssertFalse(model.mask.nothingStandsOut, "nobody looked yet")
        press(.click, model, pointer)
        try await waitForMask("the brush") { model.mask.tool == .brush }
        XCTAssertTrue(model.mask.nothingStandsOut)
        model.pressPlus()
        XCTAssertNil(model.mask.tool, "the plus again puts the tools away")
        model.pressPlus()
        XCTAssertEqual(model.mask.tool, .brush, "at once, the next time")
    }

    /// The original comes from the backup: there was no picture to look at when Click was first on.
    func testNothingStandsOutInAPictureThatCameLater() async {
        let model = await MaskModels.make(), pointer = makePointer(model, FakeThings(isEmpty: true))
        model.picture = { _, _ in nil }
        press(.click, model, pointer)
        await click(pointer, onLeft)
        XCTAssertFalse(model.mask.nothingStandsOut)
        model.picture = { _, _ in FakeThings.grey(.zero) }
        await click(pointer, onLeft)
        XCTAssertTrue(model.mask.nothingStandsOut)
        XCTAssertEqual(model.mask.tool, .brush)
    }

    func testTheFinderSeesThePhotoWithoutItsEditOnce() async throws {
        let things = FakeThings()
        let model = await MaskModels.make(), pointer = makePointer(model, things)
        var asked: [(EditRecipe, Int)] = []
        model.picture = { asked.append(($0, $1)); return FakeThings.grey(.zero) }
        model.set(\.light.exposure, to: 1)
        model.pressPlus()
        model.pressTool(.brush)
        pointer.use(model, photo: photo, isEditing: true)
        XCTAssertEqual(asked.count, 0, "the brush needs no finder")
        press(.click, model, pointer)
        await click(pointer, onLeft)
        press(.brush, model, pointer)
        press(.click, model, pointer)
        await click(pointer, onRight)
        XCTAssertEqual(asked.map(\.0), [EditRecipe()])
        XCTAssertEqual(asked.map(\.1), [2048])
        let opened = await things.opened
        XCTAssertEqual(opened.count, 1)
    }

    func testOnlyTheNewestQuestionCounts() async throws {
        let things = FakeThings(waits: true)
        let model = await MaskModels.make(), pointer = makePointer(model, things)
        press(.click, model, pointer)
        pointer.move(to: onLeft)
        try await waitForMask("the first question") { await things.waiting == 1 }
        pointer.move(to: between)
        pointer.move(to: onRight)
        await things.answer()
        try await waitForMask("the next question") { await things.waiting == 1 }
        XCTAssertNil(pointer.hovered, "the pointer is not there any more")
        await things.answer()
        try await waitForMask("the thing") { pointer.hovered == FakeThings.right }
        let asked = await things.asked
        XCTAssertEqual(asked.count, 2, "nobody asks about a place that the pointer left")

        pointer.move(to: nil)
        XCTAssertNil(pointer.hovered)
    }

    /// The answer comes when the next photo is on the screen.
    func testAThingOfThePhotoBeforeMakesNoMask() async throws {
        let things = FakeThings(waits: true)
        let model = await MaskModels.make(), next = await MaskModels.make(), pointer = makePointer(model, things)
        press(.click, model, pointer)
        pointer.press(at: onLeft)
        pointer.release(at: onLeft)
        try await waitForMask("the question") { await things.waiting == 1 }
        let click = pointer.clicks
        pointer.use(next, photo: photo, isEditing: true)
        await things.answer()
        await click?.value
        XCTAssertEqual(model.recipe.masks, [])
        XCTAssertEqual(next.recipe.masks, [])
    }

    /// ⇧ on a thing, and then another square before the answer: the thing must not go into that mask.
    func testALateClickDoesNotChangeAMaskThatWasChosenMeanwhile() async throws {
        let things = FakeThings(waits: true)
        let model = await MaskModels.make(), pointer = makePointer(model, things)
        MaskModels.fill(model, 2)
        let ids = model.recipe.masks.map(\.id), before = model.recipe
        for adds in [true, false] {
            model.mask.selected = ids[0]
            press(.click, model, pointer)
            pointer.press(at: onLeft, adds: adds)
            pointer.release(at: onLeft)
            try await waitForMask("the question") { await things.waiting == 1 }
            model.mask.selected = ids[1]
            await things.answer()
            await pointer.clicks?.value
            XCTAssertEqual(model.recipe, before, "adds: \(adds)")
            XCTAssertEqual(model.mask.selected, ids[1])
        }
    }

    /// Two quick clicks: the second one adds to the mask that the first one makes.
    func testAClickInTheQueueGoesOnFromTheOneBefore() async throws {
        let things = FakeThings(waits: true)
        let model = await MaskModels.make(), pointer = makePointer(model, things)
        press(.click, model, pointer)
        for (place, adds) in [(onLeft, false), (onRight, true)] {
            pointer.press(at: place, adds: adds)
            pointer.release(at: place)
        }
        for _ in 0..<2 {
            try await waitForMask("a question") { await things.waiting == 1 }
            await things.answer()
        }
        await pointer.clicks?.value
        XCTAssertEqual(model.recipe.masks.map(\.parts), [[.init(.picture(FakeThings.left)), .init(.picture(FakeThings.right))]])
    }

    /// The page has just opened, or the original comes from the backup: Click waits for the picture by itself.
    func testTheFinderOpensWhenThePictureIsThere() async throws {
        let things = FakeThings(), model = await MaskModels.make(), pointer = makePointer(model, things)
        model.picture = { _, _ in nil }
        press(.click, model, pointer)
        pointer.move(to: onLeft)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(pointer.hovered)
        model.picture = { _, _ in FakeThings.grey(.zero) }
        try await waitForMask("the finder") { await things.opened.count == 1 }
        pointer.move(to: CGPoint(x: onLeft.x + 1, y: onLeft.y))
        try await waitForMask("the thing under the pointer") { pointer.hovered == FakeThings.left }
        XCTAssertTrue(model.recipe.masks.isEmpty)
    }

    func testAFinderThatFailedIsAskedAgainByTheNextClick() async {
        let things = FakeThings(failures: 1)
        let model = await MaskModels.make(), pointer = makePointer(model, things)
        var said: [String] = []
        pointer.say = { said.append($0) }
        press(.click, model, pointer)
        for x in 1...5 {
            pointer.move(to: CGPoint(x: 90 + x, y: 200))
            try? await Task.sleep(for: .milliseconds(10))
        }
        let opened = await things.opened
        XCTAssertEqual(opened.count, 1, "the pointer alone does not try again and again")
        XCTAssertFalse(model.mask.nothingStandsOut, "nobody knows that")
        XCTAssertEqual(model.mask.tool, .click)
        await click(pointer, onLeft)
        XCTAssertEqual(model.recipe.masks.count, 1)
        XCTAssertEqual(said, [])
    }

    func testADragWithClickIsNoClick() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.click, model, pointer)
        drag(pointer, [onLeft, CGPoint(x: 140, y: 200)])
        await pointer.clicks?.value
        XCTAssertEqual(model.recipe.masks, [])
    }

    // MARK: Brush

    func testAStrokeIsOneStep() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.brush, model, pointer)
        pointer.press(at: CGPoint(x: 60, y: 40))
        pointer.drag(to: CGPoint(x: 120, y: 80))
        pointer.drag(to: CGPoint(x: 300, y: 200))
        XCTAssertEqual(model.recipe, EditRecipe(), "nothing is stored on the way")
        guard case .stroke(let stroke, adds: true)? = pointer.draft else { return XCTFail("no stroke") }
        XCTAssertEqual(stroke.points, [CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.5, y: 0.5)])
        pointer.release(at: CGPoint(x: 300, y: 200))
        XCTAssertNil(pointer.draft)
        XCTAssertEqual(model.recipe.masks.map(\.parts), [[.init(.brush(stroke))]])
        XCTAssertEqual(stroke.size, MaskState.plainBrush)
        XCTAssertEqual(model.mask.selected, model.recipe.masks.first?.id)

        drag(pointer, [CGPoint(x: 60, y: 300), CGPoint(x: 200, y: 300)])
        drag(pointer, [CGPoint(x: 60, y: 300)], takesAway: true)
        XCTAssertEqual(model.recipe.masks.count, 1, "the next ones add to it")
        XCTAssertEqual(model.recipe.masks.first?.parts.map(\.adds), [true, true, false])
    }

    func testAStrokeBesideThePhotoAndATakeAwayFromNothingMakeNoMask() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.brush, model, pointer)
        drag(pointer, [CGPoint(x: -200, y: 40), CGPoint(x: -200, y: 80)])
        drag(pointer, [CGPoint(x: 200, y: 40), CGPoint(x: 200, y: 80)], takesAway: true)
        XCTAssertEqual(model.recipe.masks, [])
    }

    /// "Everything else": the user sees the outside as the mask, so a stroke makes that part larger.
    func testAStrokeAddsToWhatTheUserSeesAlsoWithEverythingElse() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        MaskModels.fill(model, 1)
        model.selectMask(model.recipe.masks[0].id)
        model.changeMask { $0.isInverted = true }
        press(.brush, model, pointer)
        drag(pointer, [onLeft, onRight])
        drag(pointer, [onLeft, onRight], takesAway: true)
        XCTAssertEqual(model.recipe.masks.first?.parts.map(\.adds), [true, false, true])
    }

    func testTheKeysOfTheBrush() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.linear, model, pointer)
        XCTAssertFalse(pointer.handle(.brush(larger: true)))
        press(.brush, model, pointer)
        XCTAssertTrue(pointer.handle(.brush(larger: true)))
        XCTAssertGreaterThan(model.mask.brushSize, MaskState.plainBrush)
        for _ in 0..<40 { _ = pointer.handle(.brush(larger: true)) }
        XCTAssertEqual(model.mask.brushSize, 0.5)
        for _ in 0..<80 { _ = pointer.handle(.brush(larger: false)) }
        XCTAssertEqual(model.mask.brushSize, 0.01)
    }

    // MARK: Linear and radial

    func testALineAndItsHandles() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        func line() -> LinearEdge? {
            guard case .linear(let edge)? = model.recipe.masks.first?.parts.first?.shape else { return nil }
            return edge
        }
        press(.linear, model, pointer)
        drag(pointer, [CGPoint(x: 300, y: 40), CGPoint(x: 302, y: 41)])
        XCTAssertEqual(model.recipe.masks, [], "a hand that shakes")
        drag(pointer, [CGPoint(x: 300, y: 40), CGPoint(x: 300, y: 200)])
        assertPoint(line()?.from, CGPoint(x: 0.5, y: 0.1))
        assertPoint(line()?.to, CGPoint(x: 0.5, y: 0.5))

        // The end, taken a little beside it: it does not jump.
        drag(pointer, [CGPoint(x: 305, y: 200), CGPoint(x: 365, y: 240)])
        assertPoint(line()?.to, CGPoint(x: 0.6, y: 0.6))
        assertPoint(line()?.from, CGPoint(x: 0.5, y: 0.1))
        // The line itself moves both ends.
        drag(pointer, [CGPoint(x: 330, y: 140), CGPoint(x: 270, y: 180)])
        assertPoint(line()?.from, CGPoint(x: 0.4, y: 0.2))
        assertPoint(line()?.to, CGPoint(x: 0.5, y: 0.7))
        XCTAssertEqual(model.recipe.masks.first?.parts.count, 1)
        // Somewhere else: one more.
        drag(pointer, [CGPoint(x: 40, y: 40), CGPoint(x: 40, y: 200)], takesAway: true)
        XCTAssertEqual(model.recipe.masks.first?.parts.map(\.adds), [true, false])
    }

    func testARadialAndItsHandles() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        func radial() -> RadialEdge? {
            guard case .radial(let edge)? = model.recipe.masks.first?.parts.first?.shape else { return nil }
            return edge
        }
        press(.radial, model, pointer)
        // 600 points are the long edge.
        drag(pointer, [CGPoint(x: 300, y: 200), CGPoint(x: 360, y: 280)])
        assertPoint(radial()?.centre, CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(radial()?.radiusX ?? 0, 100.0 / 600, accuracy: 0.001, "a circle, as far as the pointer")
        XCTAssertEqual(radial()?.radiusY ?? 0, 100.0 / 600, accuracy: 0.001)
        XCTAssertEqual(radial()?.softness, MaskState.plainSoftness)

        // The right side: only the width.
        drag(pointer, [CGPoint(x: 400, y: 200), CGPoint(x: 480, y: 203)])
        XCTAssertEqual(radial()?.radiusX ?? 0, 180.0 / 600, accuracy: 0.001)
        XCTAssertEqual(radial()?.radiusY ?? 0, 100.0 / 600, accuracy: 0.001)
        XCTAssertEqual(radial()?.angle, 0, "a small slip does not turn it")
        // The lower side, turned by a quarter to the left: 90 degrees clockwise.
        drag(pointer, [CGPoint(x: 300, y: 300), CGPoint(x: 200, y: 200)])
        XCTAssertEqual(radial()?.angle ?? 0, 90, accuracy: 0.1)
        XCTAssertEqual(radial()?.radiusY ?? 0, 100.0 / 600, accuracy: 0.001)
        // The middle.
        drag(pointer, [CGPoint(x: 300, y: 200), CGPoint(x: 360, y: 160)])
        assertPoint(radial()?.centre, CGPoint(x: 0.6, y: 0.4))
        XCTAssertEqual(model.recipe.masks.first?.parts.count, 1)

        model.setSoftness(0.9)
        XCTAssertEqual(radial()?.softness, 0.9)
        XCTAssertEqual(model.softness, 0.9)
    }

    // MARK: Places

    func testPlacesOnACroppedAndZoomedPhoto() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        model.rotate(clockwise: true)
        model.flip()
        model.beginCrop()
        model.setCropPixelRect(CGRect(x: 1000, y: 2000, width: 2000, height: 3000))
        model.applyCrop()
        // Zoomed: a part of the photo is outside of the canvas.
        let zoomed = CGRect(x: -300, y: -150, width: 1200, height: 1800)
        pointer.use(model, photo: zoomed, isEditing: true)
        model.pressPlus()
        model.pressTool(.brush)
        pointer.use(model, photo: zoomed, isEditing: true)
        let point = CGPoint(x: 300, y: 300)
        drag(pointer, [point, CGPoint(x: 420, y: 480)])
        guard case .brush(let stroke)? = model.recipe.masks.first?.parts.first?.shape else { return XCTFail("no stroke") }
        let expected = model.recipe.crop.photoPlace(ofShown: CGPoint(x: 0.5, y: 0.25), sourceSize: MaskModels.size)
        assertPoint(stroke.points.first, expected)
        XCTAssertNotEqual(expected.x, 0.5, accuracy: 0.01)

        let places = MaskPlaces(photo: zoomed, crop: model.recipe.crop, sourceSize: MaskModels.size)
        assertPoint(places.point(of: places.place(at: point)), point, accuracy: 0.01, "there and back")
        XCTAssertEqual(places.longEdge, 6000 * 1200 / 2000, accuracy: 0.01, "the brush is as large as before the crop")

        // The eye of the crop is off: the whole photo shows.
        model.toggleVisibility(.crop)
        pointer.use(model, photo: photo, isEditing: true)
        drag(pointer, [CGPoint(x: 60, y: 40), CGPoint(x: 120, y: 80)])
        guard case .brush(let second)? = model.recipe.masks.first?.parts.last?.shape else { return XCTFail("no stroke") }
        assertPoint(second.points.first, CGPoint(x: 0.1, y: 0.1))
    }

    // MARK: Keys

    func testEscLeavesTheToolThenTheMask() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.brush, model, pointer)
        drag(pointer, [onLeft, onRight])
        XCTAssertTrue(pointer.handle(.escape))
        XCTAssertNil(model.mask.tool)
        XCTAssertNotNil(model.mask.selected)
        XCTAssertTrue(pointer.handle(.escape))
        XCTAssertNil(model.mask.selected)
        XCTAssertFalse(pointer.handle(.escape), "now it goes back to the library")
        XCTAssertEqual(model.recipe.masks.count, 1)
    }

    func testEscInAStrokeDropsIt() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.brush, model, pointer)
        pointer.press(at: onLeft)
        XCTAssertTrue(pointer.handle(.escape))
        pointer.drag(to: onRight)
        pointer.release(at: onRight)
        XCTAssertEqual(model.recipe.masks, [])
        XCTAssertNil(pointer.draft)
    }

    /// ⌘Z while the button is down: the stroke would land on another edit than the one under it.
    func testNoStepGoesBackInTheMiddleOfAStroke() async throws {
        let toasts = ToastCenter()
        let model = await MaskModels.make(tell: { model, notice in toasts.show(notice, of: model) { model } })
        let pointer = makePointer(model)
        model.onStep = { toasts.dismissEdit() }
        press(.brush, model, pointer)
        drag(pointer, [onLeft, between])
        let first = model.recipe
        drag(pointer, [between, onRight])
        model.undo()
        XCTAssertTrue(model.canUndo && model.canRedo)

        for (tool, start) in [(MaskTool.brush, onLeft), (.linear, between), (.click, onLeft)] {
            press(tool, model, pointer)
            pointer.press(at: start)
            pointer.drag(to: onRight)
            XCTAssertFalse(model.canUndo, "\(tool)")
            XCTAssertFalse(model.canRedo, "\(tool)")
            model.undo()
            model.redo()
            XCTAssertEqual(model.recipe, first, "\(tool)")
            XCTAssertTrue(pointer.handle(.escape))
            XCTAssertTrue(model.canUndo && model.canRedo, "\(tool): Esc dropped it")
            pointer.release(at: onRight)
        }

        // The message of an edit has its Undo with ⌘Z too. It waits.
        var other = EditRecipe()
        other.light.contrast = 10
        model.paste(other)
        press(.brush, model, pointer)
        let pasted = model.recipe
        pointer.press(at: onLeft)
        XCTAssertTrue(toasts.undo())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.recipe, pasted)
        XCTAssertEqual(toasts.current?.text, EditNotice.pastedText, "it is still there after the stroke")
        pointer.release(at: onLeft)
        XCTAssertNotEqual(model.recipe, pasted)
        model.undo()
        XCTAssertEqual(model.recipe, pasted)
        model.undo()
        XCTAssertEqual(model.recipe, first)
    }

    /// The next photo comes while the button is down: its button never goes up for the photo before.
    func testAStrokeEndsWithItsPhoto() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        press(.brush, model, pointer)
        drag(pointer, [onLeft, between])
        pointer.press(at: onLeft)
        XCTAssertFalse(model.canUndo)
        pointer.use(await MaskModels.make(), photo: photo, isEditing: true)
        XCTAssertTrue(model.canUndo)
    }

    func testReturnLeavesOnlyTheTool() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        XCTAssertFalse(pointer.handle(.returnKey))
        press(.brush, model, pointer)
        drag(pointer, [onLeft, onRight])
        XCTAssertTrue(pointer.handle(.returnKey))
        XCTAssertNil(model.mask.tool)
        XCTAssertNotNil(model.mask.selected)
        XCTAssertFalse(pointer.handle(.returnKey))
    }

    func testAMaskThatIsGoneIsNotSelected() async {
        let model = await MaskModels.make(), pointer = makePointer(model)
        MaskModels.fill(model, 2)
        model.selectMask(model.recipe.masks[1].id)
        model.restore(EditRecipe())
        pointer.use(model, photo: photo, isEditing: true)
        XCTAssertNil(model.mask.selected, "the panel shows the tools of the whole photo again")
    }
}
