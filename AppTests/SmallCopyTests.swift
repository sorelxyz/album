import AppKit
import RollCore
import RollEngine
import Synchronization
import XCTest
@testable import Roll

/// A photo or a video whose original is only in the backup: its small copy opens at once, and the original comes only when
/// something needs it.
@MainActor
final class SmallCopyTests: XCTestCase {
    private struct NoNetwork: LocalizedError {
        var errorDescription: String? { EngineError.originalOutOfReach.localizedDescription }
    }

    /// A small copy of a 6000 × 4000 photo that renders 10 pixels wide, and an original that renders 20 wide.
    private final class Copy: EditPreviewSource {
        struct State {
            var isOriginal = false
            var originals = 0
            var fails = false
        }
        let state = Mutex(State())
        let small: CGImage, large: CGImage
        let delay: Duration

        init(small: CGImage, large: CGImage, delay: Duration = .zero) { (self.small, self.large, self.delay) = (small, large, delay) }

        static func info(isCopy: Bool) -> EditPreviewRenderer.Info {
            EditPreviewRenderer.Info(
                isRAW: false, size: CGSize(width: 6000, height: 4000), asShotTemperature: nil, asShotTint: nil,
                supportsLensCorrection: true, isEditingCopy: isCopy, pixelLimit: isCopy ? 2560 : nil)
        }
        func open() async throws -> EditPreviewRenderer.Info { Self.info(isCopy: true) }
        func render(recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool) async -> CGImage? {
            state.withLock { $0.isOriginal } ? large : small
        }
        func close() async {}
        func need(for request: EditPreviewController.Request) async -> EditPreviewRenderer.Need? {
            guard !state.withLock({ $0.isOriginal }) else { return nil }
            if !request.recipe.optics.lensCorrection { return .lens }
            return request.isZoomed ? .zoom : nil
        }
        func openOriginal() async throws -> EditPreviewRenderer.Info {
            state.withLock { $0.originals += 1 }
            try await Task.sleep(for: delay)
            return try state.withLock { state in
                if state.fails { throw NoNetwork() }
                state.isOriginal = true
                return Self.info(isCopy: false)
            }
        }
    }

    private func image(_ width: Int, _ height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        return try XCTUnwrap(context.makeImage())
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private let fit = EditPreviewController.Request(recipe: EditRecipe(), maxPixel: 1856)
    private let zoomed = EditPreviewController.Request(recipe: EditRecipe(), maxPixel: 6000, isZoomed: true)

    // MARK: Opening

    func testThePhotoOpensFromItsCopyAndNothingIsDownloaded() async throws {
        let source = Copy(small: try image(10, 10), large: try image(20, 20))
        let preview = EditPreviewController()
        var widths: [Int] = [], states: [EditPreviewController.OriginalState] = []
        preview.onImage = { image, _ in widths.append(image.width) }
        preview.onOriginal = { states.append($0) }
        preview.open(key: "a", source: source)
        preview.request(fit)
        try await wait("the copy") { widths == [10] }
        var edited = fit
        edited.recipe.light.exposure = 1
        preview.request(edited)
        try await wait("the edit") { widths == [10, 10] }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(source.state.withLock { $0.originals }, 0, "a photo that is shown whole downloads nothing")
        XCTAssertEqual(states, [])
    }

    func testACloserLookGetsTheOriginalOnceAndTheCopyStaysUntilItIsThere() async throws {
        let source = Copy(small: try image(10, 10), large: try image(20, 20), delay: .milliseconds(200))
        let preview = EditPreviewController()
        var widths: [Int] = [], states: [EditPreviewController.OriginalState] = [], opened: [Bool] = []
        preview.onImage = { image, _ in widths.append(image.width) }
        preview.onOriginal = { states.append($0) }
        preview.onSource = { if case .ready(let info) = $0 { opened.append(info.isEditingCopy) } }
        preview.open(key: "a", source: source)
        preview.request(zoomed)
        try await wait("the copy") { widths == [10] }
        XCTAssertEqual(states, [.coming])
        // More of the same while it comes.
        for pixels in [5000, 5500] {
            preview.request(EditPreviewController.Request(recipe: EditRecipe(), maxPixel: pixels, isZoomed: true))
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(source.state.withLock { $0.originals }, 1)
        try await wait("the original") { widths.last == 20 }
        XCTAssertEqual(states, [.coming, .notNeeded])
        XCTAssertEqual(opened, [true, false])
        XCTAssertEqual(source.state.withLock { $0.originals }, 1)
    }

    func testTheLensSwitchNeedsTheOriginalAlsoAtFit() async throws {
        let source = Copy(small: try image(10, 10), large: try image(20, 20))
        let preview = EditPreviewController()
        var widths: [Int] = []
        preview.onImage = { image, _ in widths.append(image.width) }
        preview.open(key: "a", source: source)
        var request = fit
        request.recipe.optics.lensCorrection = false
        preview.request(request)
        try await wait("the original") { widths.last == 20 }
        XCTAssertEqual(source.state.withLock { $0.originals }, 1)
    }

    /// Without a network the copy stays open, and the next try waits a moment.
    func testWithoutANetworkTheCopyStaysAndTheNextTryIsLater() async throws {
        let source = Copy(small: try image(10, 10), large: try image(20, 20))
        source.state.withLock { $0.fails = true }
        let preview = EditPreviewController(retry: .milliseconds(300))
        var widths: [Int] = [], states: [EditPreviewController.OriginalState] = []
        preview.onImage = { image, _ in widths.append(image.width) }
        preview.onOriginal = { states.append($0) }
        preview.open(key: "a", source: source)
        preview.request(zoomed)
        try await wait("the failure") { states.count == 2 }
        XCTAssertEqual(states, [.coming, .failed(.zoom, "The original is in your backup, and the backup does not answer now.")])
        try await wait("the copy") { widths == [10] }
        preview.request(EditPreviewController.Request(recipe: EditRecipe(), maxPixel: 5000, isZoomed: true))
        try await wait("the edit") { widths == [10, 10] }
        XCTAssertEqual(source.state.withLock { $0.originals }, 1, "not with every move")
        source.state.withLock { $0.fails = false }
        try await wait("the original, and nobody touched anything") { widths.last == 20 }
        XCTAssertEqual(source.state.withLock { $0.originals }, 2)
    }

    func testEachTryWaitsLongerAndEachFailureIsSaid() async throws {
        let source = Copy(small: try image(10, 10), large: try image(20, 20))
        source.state.withLock { $0.fails = true }
        let preview = EditPreviewController(retry: .milliseconds(60))
        var failures: [ContinuousClock.Instant] = [], widths: [Int] = []
        preview.onImage = { image, _ in widths.append(image.width) }
        preview.onOriginal = { if case .failed = $0 { failures.append(.now) } }
        preview.open(key: "a", source: source)
        preview.request(zoomed)
        try await wait("four failures") { failures.count == 4 }
        XCTAssertGreaterThanOrEqual(failures[1] - failures[0], .milliseconds(60))
        XCTAssertGreaterThanOrEqual(failures[2] - failures[1], .milliseconds(120))
        XCTAssertGreaterThanOrEqual(failures[3] - failures[2], .milliseconds(240))
        // The whole photo needs no original: nobody asks for it any more.
        preview.request(fit)
        try await wait("the whole photo") { widths.count == 2 }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(source.state.withLock { $0.originals }, 4)
        source.state.withLock { $0.fails = false }
        preview.request(zoomed)
        try await wait("the original") { widths.last == 20 }
        XCTAssertEqual(source.state.withLock { $0.originals }, 5)
    }

    func testNoTryForAPhotoThatWasLeft() async throws {
        let source = Copy(small: try image(10, 10), large: try image(20, 20))
        source.state.withLock { $0.fails = true }
        let preview = EditPreviewController(retry: .milliseconds(60))
        var failures = 0
        preview.onOriginal = { if case .failed = $0 { failures += 1 } }
        preview.open(key: "a", source: source)
        preview.request(zoomed)
        try await wait("the failure") { failures == 1 }
        preview.close()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(source.state.withLock { $0.originals }, 1)
    }

    /// The original of a photo that was left does not show on the next one.
    func testAnOriginalThatComesLateChangesNothing() async throws {
        let left = Copy(small: try image(10, 10), large: try image(20, 20), delay: .milliseconds(150))
        let next = Copy(small: try image(30, 30), large: try image(40, 40))
        let preview = EditPreviewController()
        var widths: [Int] = [], states: [EditPreviewController.OriginalState] = []
        preview.onImage = { image, _ in widths.append(image.width) }
        preview.onOriginal = { states.append($0) }
        preview.open(key: "a", source: left)
        preview.request(zoomed)
        try await wait("the copy") { widths == [10] }
        preview.open(key: "b", source: next)
        preview.request(fit)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(widths, [10, 30])
        XCTAssertEqual(states, [.coming])
    }

    func testOnlyACloserLookIsZoomed() async {
        let model = EditPanelModel(assetID: 1, service: EditPanelModelTests.FakeEdits())
        await model.load()
        let size = CGSize(width: 6000, height: 4000)
        model.sourceSize = size
        // A window that is larger than the copy.
        let viewSize = CGSize(width: 2400, height: 1600)
        var zoom = PhotoZoom(contentSize: size, viewSize: viewSize, backingScale: 2)
        func isZoomed() -> Bool {
            EditPreviewController.request(
                for: model, source: .ready(Copy.info(isCopy: true)), zoom: zoom, viewSize: viewSize, backingScale: 2).isZoomed
        }
        XCTAssertFalse(isZoomed())
        zoom.toggle(at: .zero)
        XCTAssertTrue(isZoomed())
        model.beginAdjusting()
        XCTAssertFalse(isZoomed(), "a slider moves: the frames are small")
        model.endAdjusting()
        model.beginCrop()
        XCTAssertFalse(isZoomed())
    }

    func testWhenTheCopyHasTooFewPixels() {
        let size = CGSize(width: 6000, height: 4000)
        func isPast(_ pixels: Int, crop: CropRect? = nil, limit: CGFloat? = 2560) -> Bool {
            var recipe = EditRecipe()
            if let crop { recipe.crop.rect = crop }
            return EditPreviewRenderer.isPastCopy(maxPixel: pixels, recipe: recipe, size: size, limit: limit)
        }
        XCTAssertFalse(isPast(2560))
        XCTAssertFalse(isPast(2624), "a few percent are not to be seen")
        XCTAssertTrue(isPast(3000))
        XCTAssertFalse(isPast(6000, limit: nil), "the original")
        // Half of the photo has half of the pixels.
        let half = CropRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        XCTAssertFalse(isPast(1280, crop: half))
        XCTAssertTrue(isPast(1500, crop: half))
        XCTAssertTrue(isPast(3000, crop: half))
        // A photo that is smaller than the copy may be: the copy has every pixel.
        XCTAssertFalse(EditPreviewRenderer.isPastCopy(
            maxPixel: 4000, recipe: EditRecipe(), size: CGSize(width: 2000, height: 1500), limit: 2000))
    }

    // MARK: What the page shows

    /// A deep crop: the thumbnail was made from the original and has more pixels than the copy.
    func testTheSharperThumbnailStaysUntilTheUserChangesSomething() async throws {
        let state = PhotoViewState()
        let edit = EditPanelModel(assetID: 1, service: EditPanelModelTests.FakeEdits(), defaults: nil)
        await edit.load()
        (state.edit, state.image) = (edit, try image(300, 200))
        XCTAssertEqual(state.picture?.width, 300)
        state.editImage = try image(120, 80)
        XCTAssertEqual(state.picture?.width, 120, "a small window: the copy has every pixel for it")
        state.editImageIsShort = true
        XCTAssertEqual(state.picture?.width, 300)
        state.editImage = try image(290, 193)
        XCTAssertEqual(state.picture?.width, 290, "as sharp")
        state.editImage = try image(120, 80)
        edit.showBefore(true)
        XCTAssertEqual(state.picture?.width, 120, "Before is another picture")
        edit.showBefore(false)
        XCTAssertEqual(state.picture?.width, 300)
        edit.set(\.light.exposure, to: 1)
        XCTAssertEqual(state.picture?.width, 120, "the thumbnail does not show this change")
    }

    func testTheControllerSaysWhenTheCopyHasTooFewPixels() async throws {
        let source = Copy(small: try image(10, 10), large: try image(20, 20))
        let preview = EditPreviewController()
        var short: [Bool] = []
        preview.onImage = { [unowned preview] _, _ in short.append(preview.isShortOfPixels) }
        preview.open(key: "a", source: source)
        preview.request(fit)
        try await wait("the photo") { short == [false] }
        var crop = fit
        crop.recipe.crop.rect = CropRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2)
        preview.request(crop)
        try await wait("a deep crop") { short == [false, true] }
        crop.isZoomed = true
        preview.request(crop)
        try await wait("the original") { short.last == false && source.state.withLock { $0.isOriginal } }
    }

    func testTheMarkShowsWhileAnOriginalComes() {
        let state = PhotoViewState()
        state.assetID = 1
        XCTAssertFalse(state.isGettingOriginal)
        state.original = .coming
        XCTAssertTrue(state.isGettingOriginal)
        state.original = .failed(.zoom, "No network.")
        XCTAssertFalse(state.isGettingOriginal)
        state.downloading = [2]
        XCTAssertFalse(state.isGettingOriginal, "the one of another photo")
        state.downloading = [1]
        XCTAssertTrue(state.isGettingOriginal)
    }

    /// The grid shows a cloud only on what cannot open at once.
    func testTheCloudIsForFilesThatNeedTheBackupToOpen() throws {
        let catalog = try Catalog.inMemory()
        for (index, path) in ["/x", nil, nil].enumerated() {
            try catalog.insertAsset(
                Asset(
                    contentHash: "h\(index)", originalName: "P\(index).JPG", kind: .photo,
                    captureDate: Date(timeIntervalSince1970: 1_700_000_000 - Double(index)), byteSize: 1, remoteID: "r\(index)",
                    localPath: path),
                subjects: [], collections: [])
        }
        let ids = try catalog.search(SearchQuery()).compactMap(\.id)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try catalog.database.write { db in
            try LocalCopy(assetID: ids[1], state: .ready, version: 1, updatedAt: now).insert(db)
            try LocalCopy(assetID: ids[2], state: .failed, version: 1, updatedAt: now).insert(db)
        }
        let content = try LibraryContent.load(SearchQuery(), from: catalog)
        XCTAssertEqual(content.assets.map(content.isAway), [false, false, true])
    }

    // MARK: Video

    func testAVideoPlaysItsSmallCopyAndDownloadsNothing() async throws {
        let engine = StubEngine(), small = URL(filePath: "/copies/a.mp4")
        engine.state.withLock { $0.shown = .editingCopy(small) }
        let url = try await VideoItem.library(assetID: 1, engine: engine).file()
        XCTAssertEqual(url, small)
        XCTAssertEqual(engine.state.withLock { $0.originalCalls }, 0)
    }

    func testAVideoOutOfReachSaysOneSentence() {
        let reason = EngineError.originalOutOfReach.localizedDescription
        XCTAssertEqual(VideoTexts.message(.originalUnavailable(reason)), reason)
        XCTAssertEqual(VideoTexts.message(.originalUnavailable("No network.")), "The original is not available. No network.")
    }

    // MARK: AI

    func testTheAISaysWhyItCannotStart() {
        for error in [EngineError.originalOutOfReach, .notEnoughSpace] {
            XCTAssertEqual(AISession.message(for: error), error.localizedDescription)
        }
    }
}
