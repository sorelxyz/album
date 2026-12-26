import CoreImage
import Foundation
@testable import RollCore
@testable import RollEngine
import RollIngest
import XCTest

/// The whole way once with the real editing copy of a RAW photo. The other tests use a stand-in for the copies.
final class SpaceRealCopyTests: XCTestCase {
    /// The original leaves, the copy opens without a network, an edit is saved from it, and the original comes back byte for
    /// byte. It also writes down how long the first picture takes.
    func testARAWPhotoWithoutItsOriginal() async throws {
        let source = try Fixtures.require(Fixtures.rw2)
        let name = source.lastPathComponent
        let library = try await SpaceLibrary(self, names: [name], sources: [source], maker: .live)
        let engine = try await library.open(limit: 0)
        let id = try library.mac.id(name), path = try library.path(name)
        let context = CIContext()
        func render(_ source: EditRenderSource, _ recipe: EditRecipe = EditRecipe()) throws -> CGImage {
            let image = source.image(recipe: recipe, maxPixel: 2560)
            return try XCTUnwrap(context.createCGImage(image, from: image.extent.integral))
        }
        // The kernels compile once; that is not the time of the photo.
        _ = try render(EditRenderSource(url: source))
        let clock = ContinuousClock()
        var fromOriginal: (size: CGSize, isRAW: Bool, temperature: Double?)?
        let originalTime = try await clock.measure {
            guard case .original(let url) = try await engine.editSourceURL(assetID: id) else { return XCTFail("the original is here") }
            let opened = try EditRenderSource(url: url)
            _ = try render(opened)
            fromOriginal = (opened.size, opened.isRAW, opened.asShotTemperature)
        }
        library.mac.clock.advance(days: 1)
        let reason = await engine.removeOriginal(assetID: id)
        XCTAssertNil(reason)
        try library.assertGone(name, from: path)
        library.clouds.all.forEach { $0.isDown = true }

        let copyTime = try await clock.measure {
            guard case .editingCopy(let url) = try await engine.editSourceURL(assetID: id) else { return XCTFail("only the copy is here") }
            let opened = try EditRenderSource(editingCopy: url)
            _ = try render(opened)
            XCTAssertEqual(opened.size, fromOriginal?.size)
            XCTAssertEqual(opened.isRAW, fromOriginal?.isRAW)
            XCTAssertEqual(opened.asShotTemperature, fromOriginal?.temperature)
        }
        print("TIMES first picture at 2560 px: from the original \(originalTime), from the editing copy \(copyTime)")

        // An edit is saved, and the grid shows it, without any place.
        let asset = try library.mac.asset(name)
        let thumbnail = ImportPipeline.thumbnailURL(root: library.mac.config.thumbsURL, contentHash: asset.contentHash, tier: .large)
        let before = try Data(contentsOf: thumbnail)
        var recipe = EditRecipe()
        recipe.light.exposure = 1
        let saveTime = try await clock.measure { try await engine.saveEdit(assetID: id, recipe: recipe) }
        print("TIMES saved an edit with its thumbnails from the copy: \(saveTime)")
        XCTAssertNotEqual(try Data(contentsOf: thumbnail), before)
        XCTAssertEqual(try engine.catalog.edit(assetID: id), recipe)
        XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [])
        XCTAssertNil(try library.mac.asset(name).localPath)

        library.clouds.all.forEach { $0.isDown = false }
        let back = try await engine.originalURL(assetID: id)
        XCTAssertEqual(back.path, path)
        try library.assertStays(name)
        XCTAssertEqual(try engine.catalog.edit(assetID: id), recipe, "the edit is the same with the original")
    }
}
