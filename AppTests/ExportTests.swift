import AppKit
import ImageIO
import RollCore
import RollEngine
import Synchronization
import UniformTypeIdentifiers
import XCTest
@testable import Roll

/// "Save as JPG". Files go into a folder of the test and copies on a pasteboard of the test: never into Downloads, never
/// on the user's clipboard.
@MainActor
final class ExportTests: XCTestCase {
    private struct NotThere: LocalizedError {
        var errorDescription: String? { "The cloud does not answer." }
    }

    /// What the engine has, by asset id.
    private final class Originals: Sendable {
        let urls = Mutex<[Int64: URL]>([:])
        let edits = Mutex<[Int64: EditRecipe]>([:])
        let asked = Mutex<[Int64]>([])
        let delay = Mutex<Duration>(.zero)
    }

    private var folder: URL!
    private var target: URL!
    private var catalog: Catalog!
    private var originals: Originals!
    private var pasteboard: NSPasteboard!
    private var toasts: ToastCenter!
    private var doneCount = 0

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "ExportTests-\(UUID().uuidString)")
        target = folder.appending(path: "Prints", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        catalog = try Catalog.inMemory()
        originals = Originals()
        pasteboard = NSPasteboard.withUniqueName()
        toasts = ToastCenter()
        doneCount = 0
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: Helpers

    /// Puts a photo into the catalog, and its original where the engine finds it.
    @discardableResult
    private func addPhoto(
        _ name: String, width: Int = 1500, height: Int = 1000, isThere: Bool = true, isLocal: Bool = true, kind: MediaKind = .photo
    ) throws -> Int64 {
        let url = folder.appending(path: name)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for x in stride(from: 0, to: width, by: 50) {
            context.setFillColor(red: CGFloat(x) / CGFloat(width), green: 0.4, blue: 0.3, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 50, height: height))
        }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let asset = try catalog.insertAsset(
            Asset(
                contentHash: name, originalName: name, kind: kind, captureDate: Date(timeIntervalSince1970: 1_700_000_000),
                byteSize: 1, pixelWidth: width, pixelHeight: height, remoteID: name, localPath: isLocal ? url.path : nil),
            subjects: [], collections: [])
        let id = try XCTUnwrap(asset.id)
        if isThere { originals.urls.withLock { $0[id] = url } }
        return id
    }

    private func makeModel(
        _ ids: [Int64], defaults: UserDefaults? = nil, openEdit: @escaping @MainActor (Int64) -> EditRecipe? = { _ in nil }
    ) async -> ExportModel {
        let originals = originals!
        let model = ExportModel(
            assetIDs: ids, catalog: catalog,
            source: ExportModel.Source(
                original: { id in
                    originals.asked.withLock { $0.append(id) }
                    try await Task.sleep(for: originals.delay.withLock { $0 })
                    guard let url = originals.urls.withLock({ $0[id] }) else { throw NotThere() }
                    return url
                },
                edit: { id in originals.edits.withLock { $0[id] } }),
            toasts: toasts, defaults: defaults, pasteboard: pasteboard, copies: folder.appending(path: "Copies"),
            openEdit: openEdit, done: { [weak self] in self?.doneCount += 1 })
        model.folder = target
        await model.load()
        return model
    }

    private var saved: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: target.path)) ?? []).sorted()
    }

    private func pixels(_ url: URL) throws -> CGSize {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return CGSize(width: image.width, height: image.height)
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Words

    func testTheSentence() {
        func text(_ count: Int, _ size: ExportModel.Size, _ edge: Int? = nil, folder: String = "Downloads", location: Bool = false) -> String {
            ExportModel.sentence(count: count, size: size, longEdge: edge, folder: folder, keepsLocation: location)
                .map(\.text).joined().replacingOccurrences(of: "\u{A0}", with: " ")
        }
        XCTAssertEqual(text(1, .medium), "Save this photo as a medium JPG in Downloads, without the location.")
        XCTAssertEqual(text(12, .full, location: true), "Save 12 photos as full-size JPGs in Downloads, with the location.")
        XCTAssertEqual(text(1, .custom, 1600, folder: "Prints"), "Save this photo as a 1600 px JPG in Prints, without the location.")
        XCTAssertEqual(text(1, .custom, 800), "Save this photo as an 800 px JPG in Downloads, without the location.")
        XCTAssertEqual(
            [8, 11, 18, 80, 1100, 1800, 11000].map(ExportModel.article), Array(repeating: "an", count: 7))
        XCTAssertEqual([16, 110, 180, 1080, 2048, 1600].map(ExportModel.article), Array(repeating: "a", count: 6))
    }

    func testTheSizesOfOnePhoto() async throws {
        let model = await makeModel([try addPhoto("P1.JPG", width: 6000, height: 4000)])
        XCTAssertEqual(model.sizes, [.full, .large, .medium, .small, .custom])
        XCTAssertEqual(model.size, .medium, "the first choice")
        XCTAssertEqual(model.sizes.dropLast().map(model.pixelText), ["6000 × 4000", "3840 × 2560", "2048 × 1365", "1080 × 720"])
        XCTAssertEqual(model.pixelText(.custom), "Write your own size")
        model.nextSize()
        model.nextSize()
        XCTAssertEqual(model.size, .full, "after the small one comes the full size")
    }

    func testASizeThatWouldMakeNothingSmallerIsNotThere() async throws {
        let model = await makeModel([try addPhoto("P1.JPG", width: 1500, height: 1000)])
        XCTAssertEqual(model.sizes, [.full, .small, .custom])
        XCTAssertEqual(model.size, .full, "medium is larger than the photo")
        model.setCustom(longEdge: 9000)
        XCTAssertEqual(model.longEdge(.custom), 1500, "never larger than the photo")
        model.setCustom(longEdge: 2)
        XCTAssertEqual(model.longEdge(.custom), ExportModel.smallestEdge)
    }

    func testOneSideOfTheOwnSizeChangesTheOther() async throws {
        let model = await makeModel([try addPhoto("P1.JPG", width: 1000, height: 1500)])
        model.setCustom(width: 400)
        XCTAssertEqual(model.size, .custom)
        XCTAssertEqual(model.customPixels, CGSize(width: 400, height: 600))
        model.setCustom(height: 750)
        XCTAssertEqual(model.customPixels, CGSize(width: 500, height: 750))
    }

    func testTheChoicesAreRemembered() async throws {
        let suite = "ExportTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = try addPhoto("P1.JPG", width: 6000, height: 4000)
        let first = await makeModel([id], defaults: defaults)
        XCTAssertFalse(first.keepsLocation, "off, until the user wants it")
        first.setCustom(longEdge: 1234)
        first.keepsLocation = true
        let second = ExportModel(
            assetIDs: [id], catalog: catalog, source: .init(original: { _ in throw NotThere() }, edit: { _ in nil }),
            toasts: toasts, defaults: defaults, pasteboard: pasteboard)
        XCTAssertEqual(second.size, .custom)
        XCTAssertEqual(second.customEdge, 1234)
        XCTAssertTrue(second.keepsLocation)
        XCTAssertEqual(second.folder.path, target.path)

        try FileManager.default.removeItem(at: target)
        let third = ExportModel(
            assetIDs: [id], catalog: catalog, source: .init(original: { _ in throw NotThere() }, edit: { _ in nil }),
            toasts: toasts, defaults: defaults, pasteboard: pasteboard)
        XCTAssertEqual(third.folder.lastPathComponent, "Downloads", "the folder is gone")
    }

    // MARK: Save

    func testSaveWritesTheEditOnTheScreenAndNeverOverwrites() async throws {
        let id = try addPhoto("P1.RW2")
        var old = EditRecipe(), new = EditRecipe()
        old.crop.quarterTurns = 0
        new.crop.quarterTurns = 1
        originals.edits.withLock { $0[id] = old }
        try Data("mine".utf8).write(to: target.appending(path: "P1.jpg"))
        let model = await makeModel([id]) { $0 == id ? new : nil }
        model.size = .small
        model.save()
        XCTAssertFalse(model.canStart, "one save at a time")
        model.save()
        await model.settle()
        XCTAssertEqual(saved, ["P1 2.jpg", "P1.jpg"])
        XCTAssertEqual(try Data(contentsOf: target.appending(path: "P1.jpg")), Data("mine".utf8))
        XCTAssertEqual(try pixels(target.appending(path: "P1 2.jpg")), CGSize(width: 720, height: 1080), "turned, as on the screen")
        XCTAssertEqual(toasts.current?.text, "Saved in Prints")
        XCTAssertEqual(toasts.current?.action?.title, "Show in Finder")
        XCTAssertFalse(toasts.undo(), "⌘Z does not press it")
        XCTAssertEqual(doneCount, 1)
    }

    func testWhatFailsStaysInThePanelAndVideosStayOut() async throws {
        let ids = [
            try addPhoto("P1.JPG"), try addPhoto("P2.JPG", isThere: false), try addPhoto("C3.MOV", kind: .video), try addPhoto("P4.JPG"),
        ]
        let model = await makeModel(ids)
        XCTAssertEqual(model.photos.count, 3)
        XCTAssertEqual(model.videoText, "The video stays out")
        model.save()
        await model.settle()
        XCTAssertEqual(saved, ["P1.jpg", "P4.jpg"])
        XCTAssertEqual(toasts.current?.text, "2 of 3 photos saved in Prints")
        XCTAssertEqual(doneCount, 0, "the panel stays")
        XCTAssertEqual(model.photos.map(\.name), ["P2.JPG"])
        XCTAssertEqual(model.errorText, "1 photo could not be saved, the first is P2. The cloud does not answer.")

        // Again: only the one that is left.
        originals.urls.withLock { $0[ids[1]] = $0[ids[0]] }
        model.save()
        await model.settle()
        XCTAssertEqual(saved, ["P1.jpg", "P2.jpg", "P4.jpg"])
        XCTAssertNil(model.errorText)
        XCTAssertEqual(doneCount, 1)
    }

    func testAnEditThatCannotBeReadIsAFailureAndNotAPhotoWithoutEdits() async throws {
        let id = try addPhoto("P1.JPG")
        let url = originals.urls.withLock { $0[id]! }
        let model = ExportModel(
            assetIDs: [id], catalog: catalog, source: .init(original: { _ in url }, edit: { _ in throw NotThere() }),
            toasts: toasts, defaults: nil, pasteboard: pasteboard)
        model.folder = target
        await model.load()
        model.save()
        await model.settle()
        XCTAssertEqual(saved, [])
        XCTAssertEqual(model.errorText, "The photo could not be saved. The cloud does not answer.")
    }

    func testAFolderThatIsGoneSaysSo() async throws {
        let model = await makeModel([try addPhoto("P1.JPG")])
        try FileManager.default.removeItem(at: target)
        model.save()
        await model.settle()
        XCTAssertEqual(model.errorText, "The photo could not be saved. The folder Prints is not there any more.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testASaveGoesOnWithoutItsPanel() async throws {
        originals.delay.withLock { $0 = .milliseconds(100) }
        let model = await makeModel([try addPhoto("P1.JPG"), try addPhoto("P2.JPG")])
        model.save()
        model.close()
        await model.settle()
        XCTAssertEqual(saved, ["P1.jpg", "P2.jpg"])
        XCTAssertEqual(toasts.current?.text, "2 photos saved in Prints")
        XCTAssertEqual(doneCount, 0, "the panel of another photo stays open")
    }

    func testCancelKeepsWhatIsSaved() async throws {
        originals.delay.withLock { $0 = .milliseconds(150) }
        let model = await makeModel([try addPhoto("P1.JPG"), try addPhoto("P2.JPG"), try addPhoto("P3.JPG")])
        model.save()
        try await waitUntil("the first file") { model.progress.done == 1 }
        XCTAssertEqual(model.progressText, "Saving 2 of 3")
        model.cancel()
        await model.settle()
        XCTAssertEqual(saved, ["P1.jpg"])
        XCTAssertEqual(toasts.current?.text, "Stopped. 1 photo saved in Prints")
        XCTAssertNil(model.errorText)
        XCTAssertTrue(model.canStart)
    }

    // MARK: Copy

    func testCopyPutsThePictureOnTheClipboard() async throws {
        let one = await makeModel([try addPhoto("P1.JPG")])
        one.copy()
        await one.settle()
        XCTAssertEqual(saved, [], "a copy is no file in the folder")
        XCTAssertNotNil(pasteboard.data(forType: NSPasteboard.PasteboardType("public.jpeg")))
        XCTAssertNotNil(NSImage(pasteboard: pasteboard))
        let first = try XCTUnwrap(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])
        XCTAssertEqual(first.map(\.lastPathComponent), ["P1.jpg"])
        XCTAssertEqual(toasts.current?.text, "Copied. Paste it in Messages or Mail")

        let two = await makeModel([try addPhoto("P2.JPG"), try addPhoto("P3.JPG")])
        two.copy()
        await two.settle()
        let urls = try XCTUnwrap(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])
        XCTAssertEqual(urls.map(\.lastPathComponent), ["P2.jpg", "P3.jpg"])
        for url in urls { XCTAssertEqual(try pixels(url), CGSize(width: 1500, height: 1000)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: first[0].path), "only the last copy is kept")
    }

    func testACopyThatFailsLeavesTheClipboard() async throws {
        let first = await makeModel([try addPhoto("P0.JPG")])
        first.copy()
        await first.settle()
        let model = await makeModel([try addPhoto("P1.JPG"), try addPhoto("P2.JPG", isThere: false)])
        model.copy()
        await model.settle()
        let urls = try XCTUnwrap(pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL])
        XCTAssertEqual(urls.map(\.lastPathComponent), ["P0.jpg"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[0].path), "the copy from before still works")
        XCTAssertEqual(model.photos.count, 2, "a second try copies all of them")
        XCTAssertNotNil(model.errorText)
    }

    // MARK: File sizes

    func testTheFileSizeIsTheOneOfTheFile() async throws {
        let model = await makeModel([try addPhoto("P1.JPG")])
        try await waitUntil("the sizes") { model.fileSizeText(.small) != nil && model.fileSizeText(.full) != nil }
        model.size = .small
        let told = model.fileSizeText(.small)
        model.save()
        await model.settle()
        let bytes = try XCTUnwrap(target.appending(path: "P1.jpg").resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertEqual(told, Formats.bytes(Int64(bytes)))
    }

    func testSeveralPhotosAreAnEstimateAndNothingIsDownloadedForIt() async throws {
        let ids = [try addPhoto("P1.JPG"), try addPhoto("P2.JPG", isLocal: false), try addPhoto("P3.JPG")]
        let model = await makeModel(ids)
        try await waitUntil("the estimate") { model.fileSizeText(.full) != nil }
        await model.settle()
        XCTAssertTrue(try XCTUnwrap(model.fileSizeText(.full)).hasPrefix("about "))
        XCTAssertEqual(Set(originals.asked.withLock { $0 }), [ids[0], ids[2]])
        XCTAssertEqual(ExportModel.rounded(40_123_456), 40_000_000)
        XCTAssertEqual(ExportModel.rounded(8_712_345), 8_700_000)
        XCTAssertEqual(ExportModel.rounded(0), 0)
    }

    // MARK: The panel of the photo view

    /// The original of one photo comes from the backup: nothing before the user saves, and then the panel says what it does.
    func testOnePhotoWithoutItsOriginalIsFetchedOnlyForTheSave() async throws {
        let id = try addPhoto("P1.JPG", isLocal: false)
        let model = await makeModel([id])
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(originals.asked.withLock { $0 }, [], "nothing is downloaded for a number")
        originals.delay.withLock { $0 = .milliseconds(200) }
        model.save()
        try await waitUntil("the download") { model.isGettingOriginal }
        XCTAssertEqual(model.progressText, "Getting the original")
        await model.settle()
        XCTAssertEqual(saved, ["P1.jpg"])
        XCTAssertFalse(model.isGettingOriginal)
        XCTAssertEqual(originals.asked.withLock { $0 }, [id])
    }

    func testAnOriginalOutOfReachIsAFailureOfTheSave() async throws {
        let model = await makeModel([try addPhoto("P1.JPG", isThere: false, isLocal: false)])
        model.save()
        await model.settle()
        XCTAssertEqual(saved, [])
        XCTAssertEqual(model.errorText, "The photo could not be saved. The cloud does not answer.")
        XCTAssertFalse(model.isGettingOriginal)
    }

    func testThePanelComesOverWhatWasOpenAndIsNotRemembered() {
        let suite = "ExportTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var panel = PhotoPanel(defaults: defaults)
        panel.press(.export, isPhoto: true)
        XCTAssertEqual(panel.shown(isPhoto: true), .export)
        XCTAssertNil(panel.shown(isPhoto: false), "a video has none")
        XCTAssertNil(PhotoPanel(defaults: defaults).shown(isPhoto: true))
        panel.press(.export, isPhoto: true)
        XCTAssertNil(panel.shown(isPhoto: true))

        panel.press(.details, isPhoto: true)
        panel.press(.export, isPhoto: true)
        XCTAssertEqual(PhotoPanel(defaults: defaults).shown(isPhoto: true), .details)
        panel.press(.export, isPhoto: true)
        XCTAssertEqual(panel.shown(isPhoto: true), .details, "as before")
        panel.press(.export, isPhoto: true)
        panel.press(.edit, isPhoto: true)
        XCTAssertEqual(panel.shown(isPhoto: true), .edit)
    }

    /// ⌘E, the panel with its model, Esc and the menu item.
    func testThePhotoViewOpensAndClosesIt() async throws {
        let url = folder.appending(path: "catalog.sqlite")
        catalog = try Catalog(path: url)
        let photo = try addPhoto("P1.JPG"), second = try addPhoto("P2.JPG"), video = try addPhoto("C3.MOV", kind: .video)
        let engine = StubEngine()
        engine.state.withLock { $0.original = folder.appending(path: "P1.JPG") }
        let environment = AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: url, thumbnails: folder.appending(path: "thumbs")))
        let controller = PhotoViewController(environment: environment, assetID: photo, context: SearchQuery())
        controller.state.panel = PhotoPanel(defaults: nil)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        window.makeFirstResponder(controller.view)
        defer { window.contentView = nil }
        let item = NSMenuItem(title: "Save as JPG…", action: #selector((any SavesAsJPG).saveAsJPG(_:)), keyEquivalent: "e")
        try await waitUntil("the photo") { controller.state.isPhoto }
        XCTAssertTrue(controller.validateMenuItem(item))

        // Through the responder chain, as from the menu.
        XCTAssertTrue(window.firstResponder?.tryToPerform(#selector((any SavesAsJPG).saveAsJPG(_:)), with: nil) == true)
        XCTAssertEqual(controller.state.shownTab, .export)
        try await waitUntil("its model") { controller.state.export?.assetIDs == [photo] }

        // The next photo has its own.
        controller.show(assetID: second, context: SearchQuery())
        try await waitUntil("the model of the next photo") { controller.state.export?.assetIDs == [second] }

        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        controller.view.keyDown(with: escape)
        XCTAssertNil(controller.state.shownTab)
        try await waitUntil("the model is gone") { controller.state.export == nil }

        controller.show(assetID: video, context: SearchQuery())
        try await waitUntil("the video") { !controller.state.isPhoto }
        XCTAssertFalse(controller.validateMenuItem(item))
    }
}
