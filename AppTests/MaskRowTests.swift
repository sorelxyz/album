import AppKit
import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// All, the squares and the plus.
@MainActor
final class MaskRowTests: XCTestCase {
    func testThePlusStartsWithClickAndAllGoesBack() async {
        let model = await MaskModels.make()
        model.pressPlus()
        XCTAssertEqual(model.mask.tool, .click)
        XCTAssertNil(model.mask.selected)
        model.pressTool(.radial)
        XCTAssertEqual(model.mask.tool, .radial)
        model.pressTool(.radial)
        XCTAssertNil(model.mask.tool, "the tool again puts it away")

        MaskModels.fill(model, 1)
        model.selectMask(model.recipe.masks[0].id)
        model.pressTool(.brush)
        model.pressPlus()
        XCTAssertNil(model.mask.selected, "a new mask")
        XCTAssertEqual(model.mask.tool, .click)
        model.selectMask(nil)
        XCTAssertNil(model.mask.tool)
    }

    func testAGradientShowsItsHandlesWhenItIsChosen() async {
        let model = await MaskModels.make()
        MaskModels.fill(model, 1)
        model.change {
            $0.masks.append(EditMask(parts: [.init(.linear(LinearEdge(from: .zero, to: CGPoint(x: 0, y: 1))))]))
            $0.masks.append(EditMask(parts: [.init(.radial(RadialEdge(centre: .zero, radiusX: 0.1, radiusY: 0.1)))]))
        }
        let ids = model.recipe.masks.map(\.id)
        model.selectMask(ids[1])
        XCTAssertEqual(model.mask.tool, .linear)
        model.selectMask(ids[2])
        XCTAssertEqual(model.mask.tool, .radial)
        model.selectMask(ids[0])
        XCTAssertNil(model.mask.tool, "nobody paints by accident")
    }

    func testTheTwentyFirstMaskIsNotMade() async {
        let model = await MaskModels.make(), pointer = MaskPointer()
        var said: [String] = []
        pointer.say = { said.append($0) }
        MaskModels.fill(model, 19)
        XCTAssertTrue(model.canAddMask)
        MaskModels.fill(model, 20)
        XCTAssertFalse(model.canAddMask)
        model.pressPlus()
        XCTAssertNil(model.mask.tool, "the plus is off")

        // A tool can be on from before.
        model.mask.tool = .brush
        pointer.use(model, photo: CGRect(x: 0, y: 0, width: 600, height: 400), isEditing: true)
        pointer.press(at: CGPoint(x: 100, y: 100))
        pointer.release(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(model.recipe.masks.count, 20)
        XCTAssertNil(model.mask.selected)
        XCTAssertEqual(said, ["A photo can have 20 masks"])
    }

    func testTheWordsOfClick() async {
        let model = await MaskModels.make()
        var row = MaskRow(model: model, source: .loading, isMacOS27: false)
        XCTAssertEqual(row.help(.click), "Click")
        model.mask.nothingStandsOut = true
        XCTAssertEqual(row.help(.click), "Nothing stands out in this photo. With macOS 27, you can click on anything.")
        XCTAssertEqual(row.help(.brush), "Brush")
        row.isMacOS27 = true
        XCTAssertEqual(row.help(.click), "Nothing stands out in this photo. Click finds people, animals and large objects.")
    }

    func testResetKeepsTheAreaAndDeleteTakesTheMask() async {
        let model = await MaskModels.make()
        MaskModels.fill(model, 2)
        let ids = model.recipe.masks.map(\.id), parts = model.recipe.masks[1].parts
        model.selectMask(ids[1])
        model.changeMask {
            $0.light.exposure = -1
            $0.color.temperature = 30
            $0.detail.sharpness = 10
            $0.isInverted = true
        }
        XCTAssertFalse(model.recipe.masks[1].isDefault)
        model.resetMask()
        XCTAssertTrue(model.recipe.masks[1].isDefault)
        XCTAssertEqual(model.recipe.masks[1].parts, parts)
        XCTAssertTrue(model.recipe.masks[1].isInverted, "the area is no tool")
        model.deleteMask()
        XCTAssertEqual(model.recipe.masks.map(\.id), [ids[0]])
        XCTAssertNil(model.mask.selected)
    }

    func testTheSoftEdgeIsForTheNextRadialWhenThereIsNone() async {
        let model = await MaskModels.make()
        model.setSoftness(0.2)
        XCTAssertEqual(model.softness, 0.2)
        XCTAssertEqual(model.recipe, EditRecipe(), "nothing to save")
    }

    // MARK: Squares

    /// 300 × 200, red.
    private func photo() -> CGImage {
        let context = CGContext(
            data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        return context.makeImage()!
    }

    func testASquareIsThePhotoFadedOutsideOfTheMask() throws {
        let all = try XCTUnwrap(MaskSquare.picture(of: photo(), area: nil))
        XCTAssertEqual(all.width, MaskSquare.side)
        XCTAssertEqual(all.height, MaskSquare.side)
        XCTAssertEqual(pixel(all, 0.1, 0.1).last, 255)

        // The upper half, over the whole width.
        let area = FakeThings.grey(CGRect(x: 0, y: 0, width: 300, height: 100))
        let mask = try XCTUnwrap(MaskSquare.picture(of: photo(), area: area))
        XCTAssertEqual(pixel(mask, 0.5, 0.2).last, 255, "in the mask")
        let outside = try XCTUnwrap(pixel(mask, 0.5, 0.8).last)
        XCTAssertGreaterThan(outside, 20)
        XCTAssertLessThan(outside, 100, "outside")
    }

    /// The square is cut from the photo. A mask at the side of the photo must not be cut away.
    func testASquareShowsTheSideWhereTheMaskIs() throws {
        for (rect, name) in [
            (CGRect(x: 0, y: 80, width: 30, height: 40), "left"), (CGRect(x: 270, y: 80, width: 30, height: 40), "right"),
        ] {
            let square = try XCTUnwrap(MaskSquare.picture(of: photo(), area: FakeThings.grey(rect)))
            let full = (0..<40).contains { pixel(square, (Double($0) + 0.5) / 40, 0.5).last == 255 }
            XCTAssertTrue(full, name)
        }
    }

    func testTheSquaresFollowTheMasks() async throws {
        var asked = 0
        let model = await MaskModels.make(area: { _ in
            asked += 1
            return FakeThings.grey(CGRect(x: 0, y: 0, width: 300, height: 100))
        })
        model.frame = photo()
        MaskModels.fill(model, 2)
        let squares = MaskSquares()
        await squares.update(model)
        XCTAssertNotNil(squares.all)
        XCTAssertEqual(Set(squares.pictures.keys), Set(model.recipe.masks.map(\.id)))
        XCTAssertEqual(asked, 2)

        model.selectMask(model.recipe.masks[0].id)
        model.changeMask { $0.light.exposure = 1 }
        model.frame = photo()
        await squares.update(model)
        XCTAssertEqual(asked, 2, "the areas are the same")
        model.changeMask { $0.isInverted = true }
        model.change { $0.masks.removeLast() }
        await squares.update(model)
        XCTAssertEqual(asked, 3)
        XCTAssertEqual(squares.pictures.count, 1)
    }

    // MARK: In the panel

    private func show(_ view: some View) -> (NSWindow, NSHostingView<AnyView>) {
        let host = NSHostingView(rootView: AnyView(view))
        host.frame = CGRect(x: 0, y: 0, width: 300, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func panel(_ model: EditPanelModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            MaskRow(model: model, source: .loading)
            MaskTools(model: model)
        }
        .padding(20)
        .frame(width: 300, height: 700, alignment: .top)
    }

    /// Esc or ⌫ while the button is down on a slider: it goes away, and nothing may think that it still moves.
    func testASliderThatGoesAwayMovesNoMore() async throws {
        let model = await MaskModels.make()
        let (window, host) = show(panel(model))
        defer { window.close() }
        func send(_ type: NSEvent.EventType, _ y: Double) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: 220, y: host.bounds.height - y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1)))
        }
        /// Presses at each height, from `y` down, until a slider is under the pointer. The other controls are on the left.
        func hold(_ what: String, from y: Double = 60, _ moves: () -> Bool) async throws {
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            for y in stride(from: y, to: 690, by: 6) {
                try send(.leftMouseDown, y)
                try await Task.sleep(for: .milliseconds(10))
                if moves() { return }
                try send(.leftMouseUp, y)
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("no slider: \(what)")
        }

        model.pressPlus()
        model.pressTool(.brush)
        try await hold("Size") { model.mask.isSizing }
        model.mask.tool = nil
        try await waitForMask("Size to end") { !model.mask.isSizing }
        try send(.leftMouseUp, 60)

        model.change { $0.masks = [EditMask(parts: [.init(.radial(RadialEdge(centre: CGPoint(x: 0.5, y: 0.5), radiusX: 0.1, radiusY: 0.1)))])] }
        model.selectMask(model.recipe.masks[0].id)
        try await hold("Soft edge") { model.mask.isShaping }
        XCTAssertTrue(model.isAdjusting)
        model.mask.tool = nil
        try await waitForMask("Soft edge to end") { !model.mask.isShaping && !model.isAdjusting }
        try send(.leftMouseUp, 60)

        try await hold("Exposure") { model.isAdjusting }
        XCTAssertNotEqual(model.selectedMask?.light.exposure, 0)
        model.deleteMask()
        try await waitForMask("Exposure to end") { !model.isAdjusting }
        try send(.leftMouseUp, 60)
    }

    // MARK: The bin

    /// The chosen mask has it at the corner of its square; it is not there for the others and for "All".
    func testTheBinDeletesTheChosenMask() async throws {
        let model = await MaskModels.make()
        MaskModels.fill(model, 3)
        let ids = model.recipe.masks.map(\.id)
        model.selectMask(ids[1])
        let (window, host) = show(panel(model))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        func click(_ x: Double, _ y: Double, clicks: Int = 1) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: CGPoint(x: x, y: host.bounds.height - y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: clicks, pressure: 1)))
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        /// The right upper corner of a square: "All" is 0. A square is 52 pt wide with 2 pt after it, from x = 14.
        func corner(_ index: Int) -> Double { 14 + 54 * Double(index) + 52 - 10 }

        try await click(corner(1), 30)
        XCTAssertEqual(model.mask.selected, ids[0], "a click there on another mask chooses it")
        XCTAssertEqual(model.recipe.masks.count, 3)
        // The second click of a double-click is on the bin that the first one brought.
        try await click(corner(1), 30, clicks: 2)
        XCTAssertEqual(model.recipe.masks.map(\.id), ids)

        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
        try await click(corner(1), 30)
        XCTAssertEqual(model.recipe.masks.map(\.id), [ids[1], ids[2]])
        XCTAssertNil(model.mask.selected)
        model.undo()
        XCTAssertEqual(model.recipe.masks.map(\.id), ids, "one step")
        model.selectMask(nil)
        try await click(corner(0), 30)
        XCTAssertEqual(model.recipe.masks.count, 3, "\"All\" has no bin")
    }

    /// The next photo has no picture yet, or never gets one: its row must not show the photo before.
    func testTheRowOfTheNextPhotoShowsNothingOfTheOneBefore() async throws {
        let model = await MaskModels.make(), next = await MaskModels.make()
        model.frame = FakeThings.grey(CGRect(x: 0, y: 0, width: 300, height: 200))
        func row(_ model: EditPanelModel, _ source: EditPreviewController.SourceState) -> AnyView {
            AnyView(MaskRow(model: model, source: source).padding(20).frame(width: 300, height: 700, alignment: .topLeading))
        }
        let info = EditPreviewRenderer.Info(isRAW: false, size: MaskModels.size, supportsLensCorrection: false)
        let (window, host) = show(row(model, .ready(info)))
        defer { window.close() }
        /// The middle of the first square.
        func brightness() throws -> Double {
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let scale = bitmap.pixelsWide / 300
            return Double(try XCTUnwrap(bitmap.colorAt(x: 40 * scale, y: 46 * scale)).brightnessComponent)
        }
        try await waitForMask("the white photo") { (try? brightness()) ?? 0 > 0.9 }
        host.rootView = row(next, .unavailable("away"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertLessThan(try brightness(), 0.5)
    }

    // MARK: The importer

    func testTheImporterHasNoMasks() async throws {
        let editor = ImportPhotoEditor(engine: StubEngine(), cardID: "card", onEdited: { _ in })
        editor.show(ReviewItem(
            id: "a", fileName: "a.JPG", kind: .photo, captureDate: Date(), byteSize: 1, alreadyBackedUp: false))
        XCTAssertEqual(try XCTUnwrap(editor.model).hasMasks, false)
        editor.leave()
    }
}
