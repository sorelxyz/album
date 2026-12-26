import Foundation
import GRDB
import RollCore
@testable import RollEngine
import RollIngest
import XCTest

final class EditsEngineTests: XCTestCase {
    /// An engine with one imported RW2 photo.
    private func engineWithPhoto() async throws -> (EngineHarness, Engine, Asset) {
        let harness = try EngineHarness(self)
        let engine = try harness.makeEngine()
        let card = try harness.makeCard(names: ["P1000001.RW2"])
        try await harness.importCard(card, into: engine)
        let asset = try XCTUnwrap(try engine.catalog.search(SearchQuery()).first)
        return (harness, engine, asset)
    }

    private func thumbnail(_ harness: EngineHarness, _ asset: Asset, _ tier: ThumbTier) throws -> Data {
        let thumbs = harness.appSupport.appendingPathComponent("thumbs", isDirectory: true)
        return try Data(contentsOf: ImportPipeline.thumbnailURL(root: thumbs, contentHash: asset.contentHash, tier: tier))
    }

    private func editRows(_ engine: Engine) throws -> Int {
        try engine.catalog.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM edit") ?? 0 }
    }

    private var brighter: EditRecipe {
        var recipe = EditRecipe()
        recipe.light.exposure = 1
        recipe.color.saturation = -30
        return recipe
    }

    func testSaveRevertRoundTrip() async throws {
        let (_, engine, asset) = try await engineWithPhoto()
        let id = try XCTUnwrap(asset.id)
        let none = try await engine.edit(assetID: id)
        XCTAssertNil(none)

        try await engine.saveEdit(assetID: id, recipe: brighter)
        let saved = try await engine.edit(assetID: id)
        XCTAssertEqual(saved, brighter)
        XCTAssertEqual(try editRows(engine), 1)

        try await engine.revertEdit(assetID: id)
        let reverted = try await engine.edit(assetID: id)
        XCTAssertNil(reverted)
        XCTAssertEqual(try editRows(engine), 0)

        // The original never changes.
        let path = try XCTUnwrap(try engine.catalog.asset(id: id)?.localPath)
        XCTAssertEqual(try sha256Hex(of: URL(fileURLWithPath: path)), asset.contentHash)

        do {
            try await engine.saveEdit(assetID: 999, recipe: brighter)
            XCTFail("expected an error for an unknown asset")
        } catch {}
    }

    func testSaveRegeneratesThumbnail() async throws {
        let (harness, engine, asset) = try await engineWithPhoto()
        let id = try XCTUnwrap(asset.id)
        let originalSmall = try thumbnail(harness, asset, .small)
        let originalPreview = try thumbnail(harness, asset, .preview)

        let events = engine.events()
        try await engine.saveEdit(assetID: id, recipe: brighter)
        XCTAssertNotEqual(try thumbnail(harness, asset, .small), originalSmall)
        XCTAssertNotEqual(try thumbnail(harness, asset, .preview), originalPreview)
        var sawAssetsChanged = false
        var remade: [String] = []
        for await event in events {
            if case .thumbnailsChanged(let hashes) = event { remade += hashes }
            if case .assetsChanged = event { sawAssetsChanged = true; break }
        }
        XCTAssertTrue(sawAssetsChanged)
        XCTAssertEqual(remade, [asset.contentHash], "the app drops its decoded copies of the remade thumbnails first")

        // Revert gives the M1 thumbnails back, byte for byte.
        try await engine.revertEdit(assetID: id)
        XCTAssertEqual(try thumbnail(harness, asset, .small), originalSmall)
        XCTAssertEqual(try thumbnail(harness, asset, .preview), originalPreview)
    }

    func testIdentitySaveDeletesRow() async throws {
        let (harness, engine, asset) = try await engineWithPhoto()
        let id = try XCTUnwrap(asset.id)
        let originalSmall = try thumbnail(harness, asset, .small)
        try await engine.saveEdit(assetID: id, recipe: brighter)
        XCTAssertEqual(try editRows(engine), 1)

        try await engine.saveEdit(assetID: id, recipe: EditRecipe())
        XCTAssertEqual(try editRows(engine), 0)
        let after = try await engine.edit(assetID: id)
        XCTAssertNil(after)
        XCTAssertEqual(try thumbnail(harness, asset, .small), originalSmall)
    }

    /// Takes the local original away (no cloud copy is verified: the engine is not started), runs
    /// `body`, then puts it back.
    private func withoutOriginal(
        _ engine: Engine, _ harness: EngineHarness, _ asset: Asset, _ body: () async throws -> Void
    ) async throws {
        let id = try XCTUnwrap(asset.id)
        let path = try XCTUnwrap(asset.localPath)
        let away = harness.root.appendingPathComponent("away-\(UUID().uuidString).RW2")
        try FileManager.default.moveItem(atPath: path, toPath: away.path)
        try engine.catalog.markLocal(assetID: id, path: nil, verified: false)
        try await body()
        try FileManager.default.moveItem(atPath: away.path, toPath: path)
        try engine.catalog.markLocal(assetID: id, path: path, verified: true)
    }

    func testUnavailableOriginalKeepsThumbnailsStaleUntilItIsBack() async throws {
        let harness = try EngineHarness(self)
        // Not started: no upload runs, so no cloud copy can stand in for the original.
        let engine = try harness.makeEngine(start: false)
        try await harness.importCard(try harness.makeCard(names: ["P1000001.RW2"]), into: engine)
        let asset = try XCTUnwrap(try engine.catalog.search(SearchQuery()).first)
        let id = try XCTUnwrap(asset.id)
        let original = try thumbnail(harness, asset, .small)

        // Save with the original away: the recipe is saved, the thumbnails are stale and unchanged.
        try await withoutOriginal(engine, harness, asset) {
            do {
                try await engine.saveEdit(assetID: id, recipe: brighter)
                XCTFail("expected thumbnailsFailed")
            } catch let error as EditError {
                guard case .thumbnailsFailed = error else { return XCTFail("\(error)") }
            }
            let saved = try await engine.edit(assetID: id)
            XCTAssertEqual(saved, brighter)
            XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [id])
            XCTAssertEqual(try thumbnail(harness, asset, .small), original)
            // The hourly pass does nothing while the original is away.
            await engine.remakeStaleThumbnails()
            XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [id])
        }
        // The original is back: the hourly pass makes the edited thumbnails and clears the mark.
        await engine.remakeStaleThumbnails()
        let edited = try thumbnail(harness, asset, .small)
        XCTAssertNotEqual(edited, original)
        XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [])

        // Revert with the original away: the row goes, the edited thumbnails stay, marked stale.
        try await withoutOriginal(engine, harness, asset) {
            do {
                try await engine.revertEdit(assetID: id)
                XCTFail("expected thumbnailsFailed")
            } catch is EditError {}
            let reverted = try await engine.edit(assetID: id)
            XCTAssertNil(reverted)
            XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [id])
            XCTAssertEqual(try thumbnail(harness, asset, .small), edited)
        }
        // The next originalURL (a download, or the edit panel opening the photo) makes them again.
        _ = try await engine.originalURL(assetID: id)
        try await harness.wait(timeout: 30, "the unedited thumbnails") {
            try engine.catalog.staleThumbnailAssetIDs().isEmpty
        }
        XCTAssertEqual(try thumbnail(harness, asset, .small), original)
    }

    func testEditCallsCrossXPC() async throws {
        let engine = PreviewEngine(tickInterval: .milliseconds(5))
        let server = XPCEngineServer(engine: engine, listener: .anonymous(), policy: .acceptAll)
        server.resume()
        defer { server.invalidate() }
        let client = XPCEngineClient(endpoint: server.endpoint, catalogPath: engine.catalogPath)
        defer { client.invalidate() }

        let none = try await client.edit(assetID: 1001)
        XCTAssertNil(none)
        try await client.saveEdit(assetID: 1001, recipe: brighter)
        let saved = try await client.edit(assetID: 1001)
        XCTAssertEqual(saved, brighter)
        try await client.revertEdit(assetID: 1001)
        let reverted = try await client.edit(assetID: 1001)
        XCTAssertNil(reverted)

        let requests: [EngineRequest] = [
            .edit(assetID: 1), .saveEdit(assetID: 1, recipe: brighter), .revertEdit(assetID: 1),
        ]
        let data = try JSONEncoder().encode(requests)
        XCTAssertEqual(try JSONDecoder().decode([EngineRequest].self, from: data), requests)
        XCTAssertEqual(requests.map(\.method), ["edit", "saveEdit", "revertEdit"])
        let responses: [EngineResponse] = [.editRecipe(brighter), .editRecipe(nil)]
        XCTAssertEqual(try JSONDecoder().decode([EngineResponse].self, from: JSONEncoder().encode(responses)), responses)
    }
}
