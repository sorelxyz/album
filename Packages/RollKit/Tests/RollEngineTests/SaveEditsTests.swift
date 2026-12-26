import Foundation
import RollCore
@testable import RollEngine
import RollIngest
import XCTest

/// One edit on many photos.
final class SaveEditsTests: XCTestCase {
    private var library: ShareHarness!
    private var engine: Engine { library.engine }

    override func setUp() async throws {
        library = try ShareHarness(self)
        try library.start()
    }

    private func addPhotos(_ count: Int) throws -> [Int64] {
        try (0..<count).map { try library.add("P\($0).JPG", ShareHarness.jpeg(shade: 0.1 + Double($0) / 10)) }
    }

    private var brighter: EditRecipe {
        var recipe = EditRecipe()
        recipe.light.exposure = 1
        return recipe
    }

    private func thumbnail(_ id: Int64) throws -> Data? {
        let hash = try XCTUnwrap(engine.catalog.asset(id: id)).contentHash
        return try? Data(contentsOf: ImportPipeline.thumbnailURL(root: library.base.config.thumbsURL, contentHash: hash, tier: .small))
    }

    private func waitForThumbnails() async throws {
        let catalog = engine.catalog
        try await library.base.wait(timeout: 60, "the thumbnails") { try catalog.staleThumbnailAssetIDs().isEmpty }
    }

    func testManyPhotosAndBack() async throws {
        let ids = try addPhotos(4)
        try await engine.saveEdits(ids.map { SavedEdit(assetID: $0, recipe: brighter) })
        for id in ids { XCTAssertEqual(try engine.catalog.edit(assetID: id), brighter) }
        try await waitForThumbnails()
        let edited = try ids.map { try XCTUnwrap(thumbnail($0)) }

        // An empty recipe takes the edit away.
        try await engine.saveEdits(ids.map { SavedEdit(assetID: $0, recipe: EditRecipe()) })
        for id in ids { XCTAssertNil(try engine.catalog.edit(assetID: id)) }
        try await waitForThumbnails()
        for (id, before) in zip(ids, edited) { XCTAssertNotEqual(try thumbnail(id), before) }
    }

    /// The undo comes while the thumbnails of the paste are made: at the end they show what is stored.
    func testAnUndoAtOnce() async throws {
        let ids = try addPhotos(4)
        try await engine.saveEdits(ids.map { SavedEdit(assetID: $0, recipe: EditRecipe()) })
        try await waitForThumbnails()
        let plain = try ids.map { try XCTUnwrap(thumbnail($0)) }
        try await engine.saveEdits(ids.map { SavedEdit(assetID: $0, recipe: brighter) })
        try await engine.saveEdits(ids.map { SavedEdit(assetID: $0, recipe: EditRecipe()) })
        try await waitForThumbnails()
        XCTAssertEqual(try ids.map { try thumbnail($0) }, plain)
    }

    /// Every photo of a large paste counts as used, so its original stays on this Mac.
    func testAllPhotosOfALargePasteAreInUse() async throws {
        let ids = try (0..<1_001).map { index in
            try XCTUnwrap(engine.catalog.insertAsset(
                Asset(
                    contentHash: String(format: "%064x", index + 1), originalName: "P\(index).JPG", kind: .photo,
                    captureDate: Date(timeIntervalSince1970: 1_797_000_000), byteSize: 1, remoteID: RemoteID.make()),
                subjects: [], collections: []).id)
        }
        try await engine.saveEdits(ids.map { SavedEdit(assetID: $0, recipe: brighter) })
        XCTAssertEqual(try engine.catalog.allAssets().filter { $0.lastUsedAt == nil }.count, 0)
    }

    func testAVideoOrAnUnknownPhotoSavesNone() async throws {
        let photo = try addPhotos(1)[0]
        let video = try library.add("B.MP4", Data("a video".utf8), kind: .video)
        for other in [video, 999] {
            do {
                try await engine.saveEdits([photo, other].map { SavedEdit(assetID: $0, recipe: brighter) })
                XCTFail("expected an error")
            } catch {
                XCTAssertEqual(error as? EditError, other == video ? .notAPhoto("B.MP4") : nil)
            }
        }
        XCTAssertNil(try engine.catalog.edit(assetID: photo))
    }

    /// The end of the engine does not wait for all of them. What is left is made later.
    func testTheEngineEndsInTheMiddle() async throws {
        let ids = try addPhotos(6)
        try await engine.saveEdits(ids.map { SavedEdit(assetID: $0, recipe: brighter) })
        try await library.restart()
        for id in ids { XCTAssertEqual(try engine.catalog.edit(assetID: id), brighter) }
        await engine.remakeStaleThumbnails()
        XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [])
        for id in ids { XCTAssertNotNil(try thumbnail(id)) }
    }
}
