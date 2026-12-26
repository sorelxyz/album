import AppKit
import RollCore
import XCTest
@testable import Roll

/// The zoom of the one-up photo views: what is drawn where, and which render it asks for.
@MainActor
final class ZoomPhotoViewTests: XCTestCase {
    private func image(_ width: Int, _ height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        return try XCTUnwrap(context.makeImage())
    }

    private func laidOut(_ size: CGSize) -> ZoomPhotoView {
        let view = ZoomPhotoView(frame: CGRect(origin: .zero, size: size))
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        return view
    }

    func testCropModeAndAnotherPhotoGoBackToFit() throws {
        let view = laidOut(CGSize(width: 1500, height: 1000))
        view.image = try image(600, 400)
        view.contentSize = CGSize(width: 6000, height: 4000)
        XCTAssertTrue(view.zoom.isFit)
        XCTAssertEqual(view.subviews[0].frame, view.bounds)
        var changes = 0
        view.onZoom = { changes += 1 }
        view.zoomForTesting { $0.toggle(at: CGPoint(x: 0, y: 0)) }
        XCTAssertEqual(changes, 1)
        // The top left corner of the photo in the top left corner of the view (y up).
        XCTAssertEqual(view.subviews[0].frame.minX, 0, accuracy: 0.01)
        XCTAssertEqual(view.subviews[0].frame.maxY, 1000, accuracy: 0.01)
        // A sharper image of the same photo keeps the zoom.
        view.image = try image(1200, 800)
        XCTAssertFalse(view.zoom.isFit)
        view.zoomEnabled = false
        XCTAssertTrue(view.zoom.isFit)
        XCTAssertEqual(view.subviews[0].frame, view.bounds)
    }

    func testTheRequestIsFullSizeAtHundredPercentAndFitWhileASliderMoves() async {
        let model = EditPanelModel(assetID: 1, service: EditPanelModelTests.FakeEdits())
        await model.load()
        let size = CGSize(width: 6000, height: 4000)
        model.sourceSize = size
        let source = EditPreviewController.SourceState.ready(EditPreviewRenderer.Info(
            isRAW: true, size: size, asShotTemperature: nil, asShotTint: nil, supportsLensCorrection: false))
        let viewSize = CGSize(width: 900, height: 600)
        var zoom = PhotoZoom(contentSize: size, viewSize: viewSize, backingScale: 2)
        func request() -> EditPreviewController.Request {
            EditPreviewController.request(for: model, source: source, zoom: zoom, viewSize: viewSize, backingScale: 2)
        }
        let fit = request().maxPixel
        XCTAssertEqual(fit, 1856, "1800 px in steps of 64")
        zoom.toggle(at: .zero)
        XCTAssertEqual(request().maxPixel, 6000)
        model.beginAdjusting()
        XCTAssertEqual(request().maxPixel, fit)
        model.endAdjusting()
        model.beginCrop()
        XCTAssertEqual(request().maxPixel, fit)
        XCTAssertTrue(request().wholeFrame)
    }

    func testContentSizeBeforeAndAfterTheOriginalIsOpen() throws {
        let small = try image(300, 200)
        XCTAssertEqual(
            EditPreviewController.contentSize(for: nil, source: .loading, image: small, longEdge: 6000),
            CGSize(width: 6000, height: 4000))
        XCTAssertNil(EditPreviewController.contentSize(for: nil, source: .loading, image: nil, longEdge: 6000))
    }

    /// A frame of the photo that was left never reaches the next photo.
    func testAStaleRenderIsDropped() async throws {
        struct Slow: EditPreviewSource {
            let image: CGImage
            let delay: Duration
            func open() async throws -> EditPreviewRenderer.Info {
                EditPreviewRenderer.Info(
                    isRAW: false, size: CGSize(width: 30, height: 20), asShotTemperature: nil, asShotTint: nil,
                    supportsLensCorrection: false)
            }
            func render(recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool) async -> CGImage? {
                try? await Task.sleep(for: delay)
                return image
            }
            func close() async {}
        }
        let preview = EditPreviewController()
        var widths: [Int] = []
        preview.onImage = { image, _ in widths.append(image.width) }
        let request = EditPreviewController.Request(recipe: EditRecipe(), maxPixel: 100)
        preview.open(key: "a", source: Slow(image: try image(10, 10), delay: .milliseconds(200)))
        preview.request(request)
        try await Task.sleep(for: .milliseconds(80))
        preview.open(key: "b", source: Slow(image: try image(20, 20), delay: .milliseconds(10)))
        preview.request(request)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(widths, [20])
    }

    /// The original of the photo that was left comes from the cloud after the next photo is open.
    func testALateDownloadDoesNotTakeThePlaceOfTheNextPhoto() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "LateDownload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func file(_ name: String, _ width: Int, _ height: Int) throws -> URL {
            let url = folder.appending(path: name)
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try image(width, height), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            return url
        }
        let left = try file("a.jpg", 40, 40), next = try file("b.jpg", 60, 30)
        for fails in [false, true] {
            let preview = EditPreviewController()
            var shapes: [CGSize] = []
            preview.onImage = { image, _ in shapes.append(CGSize(width: image.width, height: image.height)) }
            preview.open(assetID: 1, file: {
                // The call to the helper does not hear that nobody waits any more.
                await Task.detached { try? await Task.sleep(for: .milliseconds(150)) }.value
                if fails { throw CocoaError(.fileNoSuchFile) }
                return .original(left)
            }, original: { left })
            try await Task.sleep(for: .milliseconds(20))
            preview.open(assetID: 2, file: { .original(next) }, original: { next })
            try await Task.sleep(for: .milliseconds(300))
            preview.request(EditPreviewController.Request(recipe: EditRecipe(), maxPixel: 60))
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(shapes, [CGSize(width: 60, height: 30)], fails ? "the download failed" : "the download came late")
        }
    }

    /// A pinch or a pan asks for the same frame with each event, also while it renders.
    func testEqualRequestsDuringARenderRenderOnce() async throws {
        actor Counter {
            private(set) var sizes: [Int] = []
            func add(_ size: Int) { sizes.append(size) }
        }
        struct Counting: EditPreviewSource {
            let image: CGImage
            let counter: Counter
            func open() async throws -> EditPreviewRenderer.Info {
                EditPreviewRenderer.Info(
                    isRAW: false, size: CGSize(width: 30, height: 20), asShotTemperature: nil, asShotTint: nil,
                    supportsLensCorrection: false)
            }
            func render(recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool) async -> CGImage? {
                await counter.add(maxPixel)
                try? await Task.sleep(for: .milliseconds(150))
                return image
            }
            func close() async {}
        }
        let counter = Counter()
        let preview = EditPreviewController()
        let sharp = EditPreviewController.Request(recipe: EditRecipe(), maxPixel: 6000)
        let fit = EditPreviewController.Request(recipe: EditRecipe(), maxPixel: 100)
        preview.open(key: "a", source: Counting(image: try image(10, 10), counter: counter))
        for _ in 0..<40 {
            preview.request(sharp)
            try await Task.sleep(for: .milliseconds(10))
        }
        var sizes = await counter.sizes
        XCTAssertEqual(sizes, [6000])
        // Away and back while one renders: the frame in work is the one that is wanted.
        preview.request(fit)
        try await Task.sleep(for: .milliseconds(50))
        preview.request(sharp)
        preview.request(fit)
        try await Task.sleep(for: .milliseconds(400))
        sizes = await counter.sizes
        XCTAssertEqual(sizes, [6000, 100])
    }
}
