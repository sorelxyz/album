import AppKit
import CryptoKit
import ImageIO
import RollAI
import RollCore
import RollEngine
import RollIngest
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Roll

/// The black AI screen over a real photo page in a window: the movement, the mouse and the keys.
@MainActor
final class AIScreenTests: XCTestCase {
    private var window: NSWindow!
    private var folder: URL!
    private var engine: StubEngine!
    private var environment: AppEnvironment!
    private var controller: PhotoViewController!
    private var ids: [Int64] = []
    private let size = CGSize(width: 1200, height: 800)

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "AIScreenTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "catalog.sqlite")
        let catalog = try Catalog(path: file)
        ids = try (1...3).map { index in
            try XCTUnwrap(catalog.insertAsset(Asset(
                contentHash: "h\(index)", originalName: "P\(index).JPG", kind: .photo,
                captureDate: Date(timeIntervalSince1970: 1_700_000_000 - Double(index) * 60), byteSize: 10, pixelWidth: 1500,
                pixelHeight: 1000, remoteID: "r\(index)"), subjects: [], collections: []).id)
        }
        engine = StubEngine()
        let original = try jpeg()
        engine.state.withLock { $0.original = original }
        environment = AppEnvironment(engine: engine, paths: LibraryPaths(catalog: file, thumbnails: folder.appending(path: "thumbs")))
        environment.ai = AICenter(
            environment: environment, keys: InMemoryKeyStore(key: OpenRouterKey("sk-or-test-0123456789-4f2a")),
            model: { _ in PreviewImageModel(delay: .milliseconds(1)) })
        environment.route = .photo(ids[1], context: SearchQuery())
        window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        controller = PhotoViewController(environment: environment, assetID: ids[1], context: SearchQuery())
        controller.state.panel = PhotoPanel(defaults: nil)
        controller.ai.reducesMotion = { false }
    }

    override func tearDown() async throws {
        window.contentView = nil
        window.close()
        controller = nil
        environment = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func jpeg(_ name: String = "original.jpg", width: Int = 1500, height: Int = 1000) throws -> URL {
        let url = folder.appending(path: name)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.3, green: 0.4, blue: 0.3, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private var ai: AIScreenController { controller.ai }
    private var box: AIBoxView { ai.view.box }
    private var canvas: AICanvasView { ai.view.canvas }
    private var black: AIScreenLayout { AIScreenLayout(window: size) }

    /// The photo page with its picture; `edit`: the panel is open.
    private func showPage(edit: Bool = true) async throws {
        if edit { controller.state.panel.show(.edit) }
        window.contentView = controller.view
        window.orderBack(nil)
        try await waitUntil("the photo") { controller.aiCanOpen && controller.aiPhotoID == ids[1] && controller.state.editImage != nil }
        window.layoutIfNeeded()
        if edit { try await waitUntil("the box") { box.alphaValue == 1 } }
    }

    /// As in the app: the monitor of the black screen first, then the window. (`NSApp` gives keys only to the key window.)
    private func key(_ characters: String, code: UInt16 = 0, _ modifiers: NSEvent.ModifierFlags = [], up: Bool = false) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code))
        if !ai.handle(event) { window.sendEvent(event) }
    }

    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint, _ modifiers: NSEvent.ModifierFlags = []) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: point.x, y: size.height - point.y), modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
            clickCount: 1, pressure: 1)))
    }

    private func open() async throws {
        ai.open()
        try await waitUntil("the black screen") { ai.phase == .black }
    }

    /// Without a key there is no field that takes the letters.
    func testTheKeysOfThePageDoNothingBelowTheBlackScreen() async throws {
        environment.ai = AICenter(
            environment: environment, keys: InMemoryKeyStore(), model: { _ in PreviewImageModel(delay: .milliseconds(1)) })
        try await showPage()
        try await open()
        try await waitUntil("no key") { ai.session?.hasKey == false }
        let tab = controller.state.shownTab
        for (letter, code) in [("f", 3), ("e", 14), ("i", 34), ("r", 15), ("\u{7F}", 51)] as [(String, UInt16)] {
            try key(letter, code: code)
        }
        for pageKey in [PhotoKeyView.Key.favourite, .edit, .info, .crop, .delete] { XCTAssertTrue(controller.handle(pageKey)) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(ai.phase, .black)
        XCTAssertEqual(controller.state.shownTab, tab)
        XCTAssertNotEqual(controller.state.edit?.isCropping, true)
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(engine.state.withLock { $0.libraryCalls }, [])
    }

    // MARK: The movement

    func testTheBoxIsUnderThePhotoWhileEditIsOpen() async throws {
        try await showPage(edit: false)
        XCTAssertEqual(box.alphaValue, 0)
        XCTAssertEqual(controller.aiStage.maxY, 786)
        controller.state.press(.edit)
        try await waitUntil("the box") { box.alphaValue == 1 }
        window.layoutIfNeeded()
        XCTAssertEqual(box.frame, AIScreenLayout.box(in: CGSize(width: size.width - Theme.panelWidth, height: size.height)))
        XCTAssertEqual(controller.aiStage.maxY, box.frame.minY - AIScreenLayout.gap)
        // A click on the photo is not for this screen; one on the box is.
        XCTAssertFalse(controller.view.hitTest(NSPoint(x: 400, y: 400))?.isDescendant(of: ai.view) ?? false)
        XCTAssertTrue(controller.view.hitTest(NSPoint(x: box.frame.midX, y: size.height - box.frame.midY)) === box)
    }

    /// Every layer starts exactly where the page has it, ends exactly where the black screen has it, and all of them go in
    /// the same time on the same curve.
    func testOneMovementFromTheOneScreenToTheOther() async throws {
        try await showPage()
        let boxOnPage = box.frame, photoOnPage = controller.aiPhotoFrame, stageOnPage = controller.aiStage
        try mouse(.leftMouseDown, CGPoint(x: box.frame.midX, y: box.frame.midY))
        XCTAssertEqual(ai.phase, .opening)
        XCTAssertTrue(controller.imageView.isHidden)
        XCTAssertTrue(canvas.showsPhoto)
        XCTAssertTrue(canvas.picture === controller.imageView.image, "the same picture: nothing to see at the start")

        XCTAssertEqual(box.frame, black.box)
        XCTAssertEqual(canvas.stage, black.photoArea(hasRow: false))
        let boxLayer = try XCTUnwrap(box.layer)
        let position = try XCTUnwrap(boxLayer.animation(forKey: "motion.position") as? CABasicAnimation)
        XCTAssertEqual((position.fromValue as? NSValue)?.pointValue.x, boxOnPage.minX)
        XCTAssertEqual((position.toValue as? NSValue)?.pointValue.x, black.box.minX)
        XCTAssertEqual((position.fromValue as? NSValue)?.pointValue.y, boxOnPage.minY)
        XCTAssertEqual((position.toValue as? NSValue)?.pointValue.y, black.box.minY)
        XCTAssertEqual(boxOnPage.maxY, black.box.maxY, "the box grows from its line")
        let bounds = try XCTUnwrap(boxLayer.animation(forKey: "motion.bounds") as? CABasicAnimation)
        XCTAssertEqual((bounds.fromValue as? NSValue)?.rectValue.size, CGSize(width: 420, height: 44))
        XCTAssertEqual((bounds.toValue as? NSValue)?.rectValue.size, CGSize(width: 640, height: 50))
        let radius = try XCTUnwrap(boxLayer.animation(forKey: "motion.cornerRadius") as? CABasicAnimation)
        XCTAssertEqual(radius.fromValue as? CGFloat, 22)
        XCTAssertEqual(radius.toValue as? CGFloat, 25)

        var timings: Set<[Float]> = []
        for part in ai.view.parts {
            for key in part.keys {
                guard let animation = part.layer.animation(forKey: "motion.\(key)") as? CABasicAnimation else { continue }
                XCTAssertEqual(animation.duration, AIMotion.duration)
                guard part.pace == .move else { continue }
                let curve = try XCTUnwrap(animation.timingFunction)
                timings.insert((0...3).flatMap { index in
                    var point: [Float] = [0, 0]
                    curve.getControlPoint(at: index, values: &point)
                    return point
                })
            }
        }
        XCTAssertEqual(timings, [[0, 0, 0.42, 0, 0.58, 1, 1, 1]])
        XCTAssertEqual(controller.aiPanelLayer?.value(forKeyPath: "transform.translation.x") as? CGFloat, Theme.panelWidth)
        let late = ai.view.parts.filter { $0.pace == .late }.compactMap { $0.layer.animation(forKey: "motion.opacity") }
        XCTAssertEqual(late.count, 4, "the row, its line, the mark of the original and the close icon")
        for animation in late { XCTAssertEqual((animation as? CAKeyframeAnimation)?.keyTimes, [0, 0.6, 1, 1]) }

        // The page did not move under it: the way back ends at the same places.
        try await waitUntil("the black screen") { ai.phase == .black }
        XCTAssertTrue(controller.panelHost?.isHidden == true)
        ai.close()
        XCTAssertEqual(box.frame, boxOnPage)
        XCTAssertEqual(canvas.photoFrame, photoOnPage)
        XCTAssertEqual(canvas.stage, stageOnPage)
        XCTAssertEqual(controller.aiPanelLayer?.value(forKeyPath: "transform.translation.x") as? CGFloat, 0)
        // A layout in the middle does not end it.
        controller.view.needsLayout = true
        window.layoutIfNeeded()
        XCTAssertNotNil(boxLayer.animation(forKey: "motion.position"))
        try await waitUntil("the page") { ai.phase == .page }
        XCTAssertFalse(controller.imageView.isHidden)
        XCTAssertFalse(canvas.showsPhoto)
        XCTAssertFalse(controller.controlsHost?.isHidden ?? true)
        XCTAssertEqual(controller.state.shownTab, .edit, "the panel is as it was")
        XCTAssertTrue(window.firstResponder === controller.view)
    }

    // MARK: The button for the original

    func testTheButtonBesideTheBoxShowsTheOriginalWhileItIsDown() async throws {
        try await showPage()
        let hold = ai.view.hold, edit = try XCTUnwrap(controller.state.edit)
        XCTAssertEqual(hold.alphaValue, 0, "there is no edit")
        XCTAssertNil(ai.view.hitTest(NSPoint(x: hold.frame.midX, y: size.height - hold.frame.midY)))
        edit.set(\.light.exposure, to: 1)
        try await waitUntil("the button") { hold.alphaValue == 1 }
        XCTAssertEqual(hold.frame, AIScreenLayout.hold(beside: box.frame))
        XCTAssertEqual(hold.toolTip, "Hold to see the original")

        let middle = CGPoint(x: hold.frame.midX, y: hold.frame.midY)
        try mouse(.leftMouseDown, middle)
        XCTAssertTrue(edit.showsBefore)
        try await waitUntil("the button to be on") { hold.isOn }
        // The hand leaves the button: it goes on until the button of the mouse is up.
        try mouse(.leftMouseDragged, CGPoint(x: 300, y: 300))
        XCTAssertTrue(edit.showsBefore)
        try mouse(.leftMouseUp, CGPoint(x: 300, y: 300))
        XCTAssertFalse(edit.showsBefore)
        XCTAssertEqual(edit.recipe.light.exposure, 1)
        XCTAssertEqual(ai.phase, .page, "the box did not open")

        // VoiceOver has a switch.
        try await waitUntil("the button to be off") { !hold.isOn }
        XCTAssertTrue(hold.isAccessibilityElement())
        XCTAssertTrue(hold.accessibilityPerformPress())
        XCTAssertTrue(edit.showsBefore)
        try await waitUntil("the value") { hold.accessibilityValue() as? NSNumber == 1 }
        XCTAssertTrue(hold.accessibilityPerformPress())
        XCTAssertFalse(edit.showsBefore)

        // The key works as before.
        XCTAssertTrue(controller.handle(.beforeDown))
        XCTAssertTrue(edit.showsBefore)
        XCTAssertTrue(controller.handle(.beforeUp))
        XCTAssertTrue(controller.handle(.beforeDown))
        XCTAssertFalse(edit.showsBefore)
        XCTAssertTrue(controller.handle(.beforeUp))

        edit.undo()
        try await waitUntil("the button to go") { hold.alphaValue == 0 }
        XCTAssertFalse(hold.isAccessibilityElement())
    }

    /// The next photo comes while the button is down.
    func testTheHoldEndsWithItsPhoto() async throws {
        try await showPage()
        let hold = ai.view.hold, edit = try XCTUnwrap(controller.state.edit)
        edit.set(\.light.exposure, to: 1)
        try await waitUntil("the button") { hold.alphaValue == 1 }
        let middle = CGPoint(x: hold.frame.midX, y: hold.frame.midY)
        try mouse(.leftMouseDown, middle)
        XCTAssertTrue(edit.showsBefore)
        controller.show(assetID: ids[2], context: SearchQuery())
        XCTAssertFalse(edit.showsBefore)
        try await waitUntil("the next photo") { controller.state.edit?.assetID == ids[2] }
        controller.state.edit?.set(\.light.exposure, to: -1)
        try mouse(.leftMouseUp, middle)
        XCTAssertEqual(controller.state.edit?.showsBefore, false)
    }

    func testEscInTheMiddleTurnsBack() async throws {
        try await showPage()
        let boxOnPage = box.frame
        try key("a")
        XCTAssertEqual(ai.phase, .opening)
        try await Task.sleep(for: .milliseconds(120))
        try key("\u{1b}", code: 53)
        XCTAssertEqual(ai.phase, .closing)
        XCTAssertEqual(box.frame, boxOnPage)
        try await waitUntil("the page") { ai.phase == .page }
        XCTAssertFalse(controller.imageView.isHidden)
        // The next one works as the first.
        try key("a")
        try await waitUntil("the black screen") { ai.phase == .black }
        XCTAssertEqual(box.frame, black.box)
    }

    func testReduceMotionFades() async throws {
        try await showPage()
        ai.reducesMotion = { true }
        ai.open()
        XCTAssertNil(box.layer?.animation(forKey: "motion.position"))
        XCTAssertEqual(box.frame, black.box)
        try await waitUntil("the black screen") { ai.phase == .black }
        ai.close()
        try await waitUntil("the page") { ai.phase == .page }
        XCTAssertFalse(controller.imageView.isHidden)
    }

    func testAOpensItWithoutEditAndTheBoxFadesIn() async throws {
        try await showPage(edit: false)
        try key("a")
        XCTAssertEqual(ai.phase, .opening)
        XCTAssertEqual(box.alphaValue, 1)
        XCTAssertNotNil(box.layer?.animation(forKey: "motion.opacity"))
        ai.close()
        try await waitUntil("the page") { ai.phase == .page }
        XCTAssertEqual(box.alphaValue, 0)
        XCTAssertNil(controller.state.shownTab)
    }

    func testANewWindowSizeKeepsEverythingInItsPlace() async throws {
        try await showPage()
        try await open()
        window.setContentSize(CGSize(width: 720, height: 540))
        window.layoutIfNeeded()
        let layout = AIScreenLayout(window: CGSize(width: 720, height: 540))
        XCTAssertEqual(box.frame, layout.box)
        XCTAssertEqual(canvas.stage, layout.photoArea(hasRow: false))
        XCTAssertEqual(canvas.photoFrame.maxY, layout.box.minY - AIScreenLayout.gap, accuracy: 0.01)
    }

    // MARK: Mouse and keys

    func testPaintingTypingAndTheAnswer() async throws {
        try await showPage()
        try await open()
        let session = try XCTUnwrap(ai.session)
        XCTAssertTrue(window.firstResponder is NSText, "typing works at once")
        try await waitUntil("the brush") { canvas.canPaint }
        let photo = canvas.photoFrame
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: photo.minX + x * photo.width, y: photo.minY + y * photo.height) }
        try mouse(.leftMouseDown, at(0.25, 0.5))
        try mouse(.leftMouseDragged, at(0.5, 0.5))
        try mouse(.leftMouseUp, at(0.5, 0.5))
        XCTAssertEqual(session.mask.strokes.count, 1)
        XCTAssertEqual(session.mask.strokes[0].points[0].x, 0.25, accuracy: 0.001)
        XCTAssertEqual(session.mask.strokes[0].points[0].y, 0.5, accuracy: 0.001)
        XCTAssertEqual(session.mask.strokes[0].brush, canvas.brush / photo.width, accuracy: 0.0001)
        try mouse(.leftMouseDown, at(0.3, 0.5), .option)
        try mouse(.leftMouseUp, at(0.3, 0.5), .option)
        XCTAssertEqual(session.mask.strokes.map(\.erases), [false, true])
        try key("z", code: 6, .command)
        XCTAssertEqual(session.mask.strokes.count, 1)
        XCTAssertTrue(window.firstResponder is NSText, "the field keeps the keyboard")
        try await waitUntil("the words") { box.question == .here }

        let editor = try XCTUnwrap(box.field.editor)
        editor.insertText("make it red", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(session.text, "make it red")
        try key("\r", code: 36)
        XCTAssertTrue(session.isWorking)
        try await waitUntil("the lock") { box.send.face == .stop }
        editor.insertText("x", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(session.text, "make it red", "nothing is typed while the AI works")
        await session.settle()
        XCTAssertEqual(
            engine.state.withLock { $0.libraryCalls }.filter { $0.hasPrefix("AI edit") }, ["AI edit of \(ids[1]): make it red"])
        try await waitUntil("the empty field") { box.field.stringValue.isEmpty && box.question == .next }
        XCTAssertEqual(canvas.stage, black.photoArea(hasRow: true), "the row has its place")
        XCTAssertEqual(box.frame, black.box, "the box did not move")
    }

    func testTheBrushKeysWorkOnThePhotoAndTypeInTheBox() async throws {
        try await showPage()
        try await open()
        let session = try XCTUnwrap(ai.session), brush = canvas.brush
        canvas.movePointer(to: CGPoint(x: canvas.photoFrame.midX, y: canvas.photoFrame.midY))
        try key("]")
        XCTAssertEqual(canvas.brush, brush * 1.2, accuracy: 0.001)
        try key("[")
        XCTAssertEqual(canvas.brush, brush, accuracy: 0.001)
        XCTAssertEqual(session.text, "")
        try key("\\")
        XCTAssertTrue(session.holdsOriginal)
        try key("\\", up: true)
        XCTAssertFalse(session.holdsOriginal)
        canvas.movePointer(to: nil)
        try key("[")
        XCTAssertEqual(session.text, "[")
        XCTAssertEqual(canvas.brush, brush, accuracy: 0.001)
    }

    /// No key of the photo page works under the black screen.
    func testTheKeysOfThePageAreAway() async throws {
        try await showPage()
        try await open()
        try key("e")
        try key("", code: 124)
        XCTAssertEqual(controller.state.assetID, ids[1])
        XCTAssertEqual(controller.state.shownTab, .edit)
        XCTAssertEqual(ai.session?.text, "e")
        XCTAssertFalse(controller.validateMenuItem(NSMenuItem(
            title: "", action: #selector(PhotoViewController.saveAsJPG(_:)), keyEquivalent: "")))
    }

    /// In a zoom the same brush paints a smaller part, and the photo still stays between the bar and the box.
    func testZoom() async throws {
        try await showPage()
        try await open()
        let stage = canvas.stage, width = canvas.photoFrame.width
        try key("+", code: 24, .command)
        XCTAssertGreaterThan(canvas.photoFrame.width, width * 1.4)
        XCTAssertEqual(canvas.stage, stage, "the stage cuts it")
        try key("0", code: 29, .command)
        XCTAssertEqual(canvas.photoFrame.width, width, accuracy: 0.01)
    }

    /// The small copy says the same here as on the photo page.
    func testACloserLookAtASmallCopySaysThatItsOriginalComes() async throws {
        let large = try jpeg("large.jpg", width: 4500, height: 3000), copy = folder.appending(path: "copy.heic")
        let hash = SHA256.hash(data: try Data(contentsOf: large)).map { String(format: "%02x", $0) }.joined()
        try EditingCopy.write(from: large, contentHash: hash, to: copy)
        engine.state.withLock { ($0.shown, $0.original, $0.originalDelay) = (.editingCopy(copy), nil, .milliseconds(400)) }
        try await showPage()
        try await open()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(ai.view.isGettingOriginal)
        XCTAssertEqual(engine.state.withLock { $0.originalCalls }, 0, "the whole photo downloads nothing")
        for _ in 0..<6 { try key("+", code: 24, .command) }
        try await waitUntil("the mark") { ai.view.isGettingOriginal }
        XCTAssertNil(environment.toasts.current)
        try await waitUntil("the sentence") { environment.toasts.current != nil }
        XCTAssertFalse(ai.view.isGettingOriginal)
        XCTAssertEqual(environment.toasts.current?.text, StubEngine.Unused().localizedDescription)
    }

    /// Without a network the next try waits. The user looks at the whole picture again meanwhile: nobody needs the original.
    func testAWholePictureAsksForNoOriginalAfterACloserLook() async throws {
        let large = try jpeg("large.jpg", width: 4500, height: 3000), copy = folder.appending(path: "copy.heic")
        let hash = SHA256.hash(data: try Data(contentsOf: large)).map { String(format: "%02x", $0) }.joined()
        try EditingCopy.write(from: large, contentHash: hash, to: copy)
        engine.state.withLock { ($0.shown, $0.original) = (.editingCopy(copy), nil) }
        ai.sharp.retry = .milliseconds(400)
        try await showPage()
        try await open()
        for _ in 0..<6 { try key("+", code: 24, .command) }
        try await waitUntil("the failure") { environment.toasts.current != nil }
        let calls = engine.state.withLock { $0.originalCalls }
        try key("0", code: 29, .command)
        XCTAssertTrue(canvas.zoom.isFit)
        try await Task.sleep(for: .milliseconds(1000))
        XCTAssertEqual(engine.state.withLock { $0.originalCalls }, calls)
        XCTAssertFalse(ai.view.isGettingOriginal)
        // A closer look asks again.
        for _ in 0..<6 { try key("+", code: 24, .command) }
        try await waitUntil("the next try") { engine.state.withLock { $0.originalCalls } > calls }
    }

    // MARK: Leaving

    /// What only the black screen has goes with the movement, not in one step before it; the page's box is whole again.
    func testTheWayOutFromAWrittenAndPaintedQuestion() async throws {
        try await showPage()
        try await open()
        let session = try XCTUnwrap(ai.session)
        session.text = "make it red"
        session.beginStroke(at: CGPoint(x: 0.5, y: 0.5), brush: 0.2, erases: false)
        session.endStroke()
        try await waitUntil("the words") { box.question == .here && box.field.stringValue == "make it red" }
        ai.close()
        XCTAssertEqual(box.field.stringValue, "make it red")
        XCTAssertNotNil(box.field.layer?.animation(forKey: "motion.opacity"))
        try await waitUntil("the page") { ai.phase == .page }
        XCTAssertEqual(box.field.stringValue, "")
        XCTAssertEqual(box.question, .first)
    }

    func testWithoutAKeyTheBoxHasItsSendIconBackOnThePage() async throws {
        environment.ai = AICenter(
            environment: environment, keys: InMemoryKeyStore(key: nil), model: { _ in PreviewImageModel(delay: .milliseconds(1)) })
        try await showPage()
        try await open()
        try await waitUntil("the words") { box.question == .needsKey }
        XCTAssertTrue(box.send.isHidden)
        ai.close()
        try await waitUntil("the page") { ai.phase == .page }
        XCTAssertFalse(box.send.isHidden)
        XCTAssertEqual(box.send.alphaValue, 1)
        XCTAssertEqual(box.question, .first)
    }

    func testAnotherPhotoFromOutsideEndsItAtOnce() async throws {
        try await showPage()
        try await open()
        controller.show(assetID: ids[0], context: SearchQuery())
        try await waitUntil("the page") { ai.phase == .page }
        XCTAssertNil(ai.session)
        XCTAssertFalse(controller.imageView.isHidden)
        XCTAssertFalse(controller.controlsHost?.isHidden ?? true)
    }

    func testThePageLeavesTheWindow() async throws {
        try await showPage()
        try await open()
        let session = try XCTUnwrap(ai.session)
        window.contentView = nil
        XCTAssertEqual(ai.phase, .page)
        XCTAssertFalse(session.isOpen)
        XCTAssertEqual(environment.shell.messagePlace, .bottom)
    }

    // MARK: Messages

    /// A message is above the box of the photo page, and in the bar of the black screen: it covers neither box nor row.
    func testTheMessageCoversNoBoxAndNoRow() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let main = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        let content = try XCTUnwrap(main.window?.contentView)
        environment.toasts.show("AI edit deleted") {}
        let toast = try XCTUnwrap(content.subviews.compactMap { $0 as? NSHostingView<ToastView> }.first)
        func frame(_ place: ShellState.MessagePlace) async throws -> CGRect {
            environment.shell.messagePlace = place
            try await Task.sleep(for: .milliseconds(100))
            content.layoutSubtreeIfNeeded()
            let frame = toast.frame
            XCTAssertGreaterThan(frame.height, 20)
            return content.isFlipped ? frame : CGRect(
                x: frame.minX, y: content.bounds.height - frame.maxY, width: frame.width, height: frame.height)
        }
        let layout = AIScreenLayout(window: content.bounds.size)
        let bottom = try await frame(.bottom), aboveBox = try await frame(.aboveBox), top = try await frame(.top)
        XCTAssertLessThanOrEqual(aboveBox.maxY, layout.box.minY)
        XCTAssertLessThanOrEqual(top.maxY, Theme.topBarHeight)
        XCTAssertGreaterThanOrEqual(top.minY, 0)
        XCTAssertFalse(top.intersects(layout.close))
        let again = try await frame(.bottom)
        XCTAssertEqual(again, bottom)
    }
}
