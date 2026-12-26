import CoreGraphics
import Foundation
import XCTest
@testable import Roll

/// The pure geometry of trackpad zoom in the one-up photo views (`PhotoZoom`).
final class PhotoZoomTests: XCTestCase {
    /// A 6000 × 4000 photo in a 1500 × 1000 pt view on a Retina display.
    private func zoom(
        content: CGSize = CGSize(width: 6000, height: 4000), view: CGSize = CGSize(width: 1500, height: 1000),
        backing: CGFloat = 2
    ) -> PhotoZoom {
        PhotoZoom(contentSize: content, viewSize: view, backingScale: backing)
    }

    private func assertRect(
        _ rect: CGRect, _ expected: CGRect, accuracy: Double = 0.01, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(rect.minX, expected.minX, accuracy: accuracy, "x", file: file, line: line)
        XCTAssertEqual(rect.minY, expected.minY, accuracy: accuracy, "y", file: file, line: line)
        XCTAssertEqual(rect.width, expected.width, accuracy: accuracy, "width", file: file, line: line)
        XCTAssertEqual(rect.height, expected.height, accuracy: accuracy, "height", file: file, line: line)
    }

    func testFitScaleFitsTheWholePhotoCentred() {
        let z = zoom(view: CGSize(width: 1600, height: 1000))
        XCTAssertTrue(z.isFit)
        XCTAssertEqual(z.fitScale, 0.25, accuracy: 1e-9)
        XCTAssertEqual(z.scale, z.fitScale)
        // 1500 × 1000 pt, centred horizontally in the 1600 pt view.
        assertRect(z.imageFrame, CGRect(x: 50, y: 0, width: 1500, height: 1000))
    }

    func testHundredPercentIsOneImagePixelPerScreenPixel() {
        let retina = zoom(backing: 2)
        XCTAssertEqual(retina.actualScale, 0.5, accuracy: 1e-9, "100 % on a 2× display: 0.5 pt per image pixel")
        let plain = zoom(backing: 1)
        XCTAssertEqual(plain.actualScale, 1, accuracy: 1e-9)
        // The limit is 400 %.
        XCTAssertEqual(retina.maxScale, 2, accuracy: 1e-9)
        var z = retina
        z.zoom(by: 100, around: CGPoint(x: 750, y: 500))
        XCTAssertEqual(z.scale, 2, accuracy: 1e-9)
        XCTAssertEqual(z.percent, 400, accuracy: 1e-6)
    }

    func testNeverBelowFit() {
        var z = zoom()
        z.zoom(by: 0.2, around: CGPoint(x: 100, y: 100))
        XCTAssertTrue(z.isFit)
        XCTAssertEqual(z.scale, z.fitScale)
        z.zoom(by: 3, around: CGPoint(x: 100, y: 100))
        XCTAssertFalse(z.isFit)
        z.zoom(by: 0.01, around: CGPoint(x: 100, y: 100))
        XCTAssertTrue(z.isFit, "zooming out past Fit ends at Fit")
        assertRect(z.imageFrame, CGRect(x: 0, y: 0, width: 1500, height: 1000))
    }

    func testZoomKeepsThePointUnderThePointer() {
        var z = zoom()
        let pointer = CGPoint(x: 300, y: 200)
        let before = z.imagePoint(at: pointer)
        XCTAssertEqual(before.x, 1200, accuracy: 1e-6)
        XCTAssertEqual(before.y, 800, accuracy: 1e-6)
        z.zoom(by: 2, around: pointer)
        let after = z.imagePoint(at: pointer)
        XCTAssertEqual(after.x, before.x, accuracy: 1e-6)
        XCTAssertEqual(after.y, before.y, accuracy: 1e-6)
        XCTAssertEqual(z.scale, 0.5, accuracy: 1e-9)
    }

    func testEdgesClampAtTheCorners() {
        var z = zoom()
        // Zoom around the top-left corner: the photo's corner stays in the view's corner.
        z.zoom(by: 4, around: .zero)
        XCTAssertEqual(z.imageFrame.minX, 0, accuracy: 1e-6)
        XCTAssertEqual(z.imageFrame.minY, 0, accuracy: 1e-6)
        // Panning further right and down cannot show past the edge.
        z.pan(by: CGSize(width: 500, height: 500))
        XCTAssertEqual(z.imageFrame.minX, 0, accuracy: 1e-6)
        XCTAssertEqual(z.imageFrame.minY, 0, accuracy: 1e-6)
        // A long pan the other way stops at the far edges.
        z.pan(by: CGSize(width: -100_000, height: -100_000))
        XCTAssertEqual(z.imageFrame.maxX, 1500, accuracy: 1e-6)
        XCTAssertEqual(z.imageFrame.maxY, 1000, accuracy: 1e-6)
    }

    func testANarrowSideStaysCentred() {
        // A portrait photo in a wide view: at 2× Fit it is still narrower than the view.
        var z = zoom(content: CGSize(width: 4000, height: 6000))
        z.zoom(by: 2, around: CGPoint(x: 1400, y: 500))
        XCTAssertEqual(z.imageFrame.width, 4000 * z.scale, accuracy: 1e-6)
        XCTAssertLessThan(z.imageFrame.width, 1500)
        XCTAssertEqual(z.imageFrame.midX, 750, accuracy: 1e-6, "the narrow side stays centred, it cannot be panned")
        z.pan(by: CGSize(width: 300, height: 0))
        XCTAssertEqual(z.imageFrame.midX, 750, accuracy: 1e-6)
    }

    func testToggleGoesBetweenFitAndHundredPercentAtThePointer() {
        var z = zoom()
        let pointer = CGPoint(x: 1200, y: 300)
        let target = z.imagePoint(at: pointer)
        z.toggle(at: pointer)
        XCTAssertEqual(z.percent, 100, accuracy: 1e-6)
        let under = z.imagePoint(at: pointer)
        XCTAssertEqual(under.x, target.x, accuracy: 1e-6)
        XCTAssertEqual(under.y, target.y, accuracy: 1e-6)
        z.toggle(at: pointer)
        XCTAssertTrue(z.isFit)
        // From another zoom (200 %) a toggle also goes back to Fit.
        z.zoom(to: 1, around: pointer)
        z.toggle(at: pointer)
        XCTAssertTrue(z.isFit)
    }

    func testASmallPhotoCannotZoomBelowItsFit() {
        // 800 × 600 in a 1500 × 1000 view at 2×: Fit is above 100 %; the toggle stays at Fit.
        var z = zoom(content: CGSize(width: 800, height: 600))
        XCTAssertGreaterThan(z.fitScale, z.actualScale)
        z.toggle(at: CGPoint(x: 10, y: 10))
        XCTAssertTrue(z.isFit)
        XCTAssertEqual(z.maxScale, max(z.fitScale, z.actualScale * 4), accuracy: 1e-9)
    }

    func testResizeKeepsFitAndClampsAZoom() {
        var z = zoom()
        z.setViewSize(CGSize(width: 900, height: 600))
        XCTAssertTrue(z.isFit)
        XCTAssertEqual(z.fitScale, 0.15, accuracy: 1e-9)
        XCTAssertEqual(z.scale, 0.15, accuracy: 1e-9)

        z.zoom(by: 4, around: CGPoint(x: 900, y: 600))
        let scale = z.scale
        z.setViewSize(CGSize(width: 1800, height: 1200))
        XCTAssertFalse(z.isFit)
        XCTAssertEqual(z.scale, scale, accuracy: 1e-9, "a zoomed photo keeps its zoom")
        XCTAssertEqual(z.imageFrame.maxX, 1800, accuracy: 1e-6, "and its edges clamp to the larger view")
        XCTAssertEqual(z.imageFrame.maxY, 1200, accuracy: 1e-6)
    }

    func testContentOfTheSameShapeKeepsTheVisibleZoom() {
        // The 2048 px preview first, then the original's size arrives: the photo does not jump.
        var z = zoom(content: CGSize(width: 2048, height: 1365.33))
        z.zoom(by: 2, around: CGPoint(x: 400, y: 300))
        let frame = z.imageFrame
        z.setContentSize(CGSize(width: 6000, height: 4000))
        XCTAssertFalse(z.isFit)
        assertRect(z.imageFrame, frame, accuracy: 0.5)
        // Another shape (a crop was applied): back to Fit.
        z.setContentSize(CGSize(width: 4000, height: 4000))
        XCTAssertTrue(z.isFit)
    }

    func testHundredPercentStaysHundredPercentWhenTheRealSizeArrives() {
        var z = zoom(content: CGSize(width: 4500, height: 3000))
        let pointer = CGPoint(x: 900, y: 400)
        z.toggle(at: pointer)
        let under = z.imagePoint(at: pointer)
        z.setContentSize(CGSize(width: 6000, height: 4000))
        XCTAssertEqual(z.percent, 100, accuracy: 1e-6)
        XCTAssertEqual(z.imagePoint(at: pointer).x, under.x * 6000 / 4500, accuracy: 1e-6)
        XCTAssertEqual(z.imagePoint(at: pointer).y, under.y * 6000 / 4500, accuracy: 1e-6)
    }

    func testSharpLongEdgeAsksForMorePixelsOnlyWhenZoomedIn() {
        var z = zoom()
        // Fit: 6000 × 0.25 × 2 = 3000 px.
        XCTAssertEqual(z.fitLongEdgePixels, 3000)
        XCTAssertEqual(z.sharpLongEdgePixels, 3000)
        z.zoom(by: 1.2, around: .zero)
        XCTAssertEqual(z.sharpLongEdgePixels, 6000, "the next step, at most the full size")
        z.zoom(to: 2, around: .zero)
        XCTAssertEqual(z.sharpLongEdgePixels, 6000, "never above the full size")
        // A large photo: steps of twice the Fit render.
        var big = zoom(content: CGSize(width: 12000, height: 8000))
        XCTAssertEqual(big.fitLongEdgePixels, 3000)
        big.zoom(by: 1.5, around: .zero)
        XCTAssertEqual(big.sharpLongEdgePixels, 6000)
        big.zoom(by: 2, around: .zero)
        XCTAssertEqual(big.sharpLongEdgePixels, 12000)
    }

    func testNoContentMeansNoZoom() {
        var z = PhotoZoom(contentSize: .zero, viewSize: CGSize(width: 100, height: 100), backingScale: 2)
        z.zoom(by: 4, around: .zero)
        XCTAssertTrue(z.isFit)
        XCTAssertEqual(z.imageFrame, .zero)
        XCTAssertFalse(z.canZoom)
    }
}
