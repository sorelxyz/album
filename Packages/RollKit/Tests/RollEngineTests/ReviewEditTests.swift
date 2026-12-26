import CoreGraphics
import Foundation
import GRDB
import ImageIO
import RollCore
@testable import RollEngine
import RollIngest
import XCTest

/// Edits made in the import review: the card session holds the recipe in memory, the import saves it as the new
/// asset's edit, and a skip, a cancel, a duplicate or the end of the session drops it.
final class ReviewEditTests: XCTestCase {
    private var recipe: EditRecipe {
        var recipe = EditRecipe()
        recipe.light.exposure = 1
        recipe.crop.setAspect(.ratio(width: 1, height: 1), sourceSize: CGSize(width: 6000, height: 4000))
        return recipe
    }

    private func mount(_ card: MountedVolume, in engine: Engine) async throws -> (id: String, items: [ReviewItem]) {
        await engine.handleMountedForTesting(card)
        let first = await engine.cards().first
        let id = try XCTUnwrap(first?.id)
        return (id, try await engine.reviewItems(cardID: id))
    }

    private func image(_ data: Data?) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(try XCTUnwrap(data) as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func editRows(_ engine: Engine) throws -> Int {
        try engine.catalog.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM edit") ?? 0 }
    }

    func testImportSavesTheRecipeAsTheAssetsEdit() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, items) = try await mount(h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2"]), in: engine)
        let none = try await engine.reviewRecipe(cardID: card, itemID: items[0].id)
        XCTAssertNil(none)
        try await engine.saveReviewRecipe(cardID: card, itemID: items[0].id, recipe: recipe)
        let held = try await engine.reviewRecipe(cardID: card, itemID: items[0].id)
        XCTAssertEqual(held, recipe)
        XCTAssertEqual(try editRows(engine), 0, "in memory only until the import")

        try await engine.startImport(cardID: card, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })
        await engine.waitForImport()
        let assets = try engine.catalog.search(SearchQuery())
        let edited = try XCTUnwrap(assets.first { $0.originalName == "P1000001.RW2" })
        let other = try XCTUnwrap(assets.first { $0.originalName == "P1000002.RW2" })
        XCTAssertEqual(try engine.catalog.edit(assetID: XCTUnwrap(edited.id)), recipe)
        XCTAssertNil(try engine.catalog.edit(assetID: XCTUnwrap(other.id)))
        XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [])

        // The thumbnails show the edit (a square crop).
        let url = ImportPipeline.thumbnailURL(
            root: h.appSupport.appendingPathComponent("thumbs"), contentHash: edited.contentHash, tier: .medium)
        let thumb = try image(Data(contentsOf: url))
        XCTAssertEqual(Double(thumb.width), Double(thumb.height), accuracy: 1)
        let after = try await engine.reviewRecipe(cardID: card, itemID: items[0].id)
        XCTAssertNil(after, "the session's recipe is used up")
        // The original in the library is the card's file.
        XCTAssertEqual(try sha256Hex(of: URL(fileURLWithPath: XCTUnwrap(edited.localPath))), edited.contentHash)
    }

    func testASkippedFileDropsItsRecipe() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, items) = try await mount(h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2"]), in: engine)
        try await engine.saveReviewRecipe(cardID: card, itemID: items[1].id, recipe: recipe)
        try await engine.startImport(cardID: card, decisions: [
            ReviewDecision(itemID: items[0].id, keep: true), ReviewDecision(itemID: items[1].id, keep: false),
        ])
        await engine.waitForImport()
        let dropped = try await engine.reviewRecipe(cardID: card, itemID: items[1].id)
        XCTAssertNil(dropped)
        XCTAssertEqual(try editRows(engine), 0)
    }

    func testACancelDropsTheRecipesOfFilesNotCopied() async throws {
        let h = try EngineHarness(self)
        let gate = CopyGate(holdCopy: 2)
        let engine = try h.makeEngine(copySinkFactory: gate.factory)
        let (card, items) = try await mount(
            h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"]), in: engine)
        for item in items { try await engine.saveReviewRecipe(cardID: card, itemID: item.id, recipe: recipe) }
        try await engine.startImport(cardID: card, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })
        try await h.wait("the second copy to start") { gate.isHolding }
        let cancel = Task { try await engine.cancelImport(importID: card) }
        try await h.wait("the cancel to be asked") { await engine.importCancelRequestedForTesting() }
        gate.release()
        try await cancel.value
        await engine.waitForImport()
        XCTAssertEqual(try editRows(engine), 1, "the file copied before the cancel keeps its edit")
        for item in items {
            let left = try await engine.reviewRecipe(cardID: card, itemID: item.id)
            XCTAssertNil(left, item.fileName)
        }
    }

    func testADuplicateKeepsTheExistingEdit() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        try await h.importCard(try h.makeCard("first", names: ["P1000001.RW2"]), into: engine)
        let id = try XCTUnwrap(try engine.catalog.search(SearchQuery()).first?.id)
        var existing = EditRecipe()
        existing.light.contrast = 25
        try await engine.saveEdit(assetID: id, recipe: existing)

        // The same picture under another name.
        await engine.handleMountedForTesting(try h.makeCard("second", names: ["P1000009.RW2"]))
        let second = await engine.cards().first { $0.id.contains("second") }
        let card = try XCTUnwrap(second?.id)
        let item = try await engine.reviewItems(cardID: card)[0]
        try await engine.saveReviewRecipe(cardID: card, itemID: item.id, recipe: recipe)
        try await engine.startImport(cardID: card, decisions: [ReviewDecision(itemID: item.id, keep: true)])
        await engine.waitForImport()
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 1)
        XCTAssertEqual(try engine.catalog.edit(assetID: id), existing)
        let dropped = try await engine.reviewRecipe(cardID: card, itemID: item.id)
        XCTAssertNil(dropped)
    }

    func testRemovingTheCardDropsTheRecipes() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let volume = try h.makeCard(names: ["P1000001.RW2"])
        let (card, items) = try await mount(volume, in: engine)
        try await engine.saveReviewRecipe(cardID: card, itemID: items[0].id, recipe: recipe)
        await engine.handleUnmounted(volume.url)
        do {
            _ = try await engine.reviewRecipe(cardID: card, itemID: items[0].id)
            XCTFail("expected unknownCard")
        } catch {
            XCTAssertEqual(error as? EngineError, .unknownCard(card))
        }
        await engine.handleMountedForTesting(volume)
        let back = try await engine.reviewRecipe(cardID: card, itemID: items[0].id)
        XCTAssertNil(back)
    }

    func testAnIdentityRecipeRemovesTheEditAndUnknownItemsThrow() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, items) = try await mount(h.makeCard(names: ["P1000001.RW2"]), in: engine)
        try await engine.saveReviewRecipe(cardID: card, itemID: items[0].id, recipe: recipe)
        try await engine.saveReviewRecipe(cardID: card, itemID: items[0].id, recipe: EditRecipe())
        let none = try await engine.reviewRecipe(cardID: card, itemID: items[0].id)
        XCTAssertNil(none)
        do {
            try await engine.saveReviewRecipe(cardID: card, itemID: "nope", recipe: recipe)
            XCTFail("expected unknownItem")
        } catch {
            XCTAssertEqual(error as? EngineError, .unknownItem("nope"))
        }
    }

    func testRendersTheCardsOriginal() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, items) = try await mount(h.makeCard(names: ["P1000001.RW2"]), in: engine)
        let id = items[0].id
        let info = try await engine.reviewEditSource(cardID: card, itemID: id)
        XCTAssertTrue(info.isRAW)
        XCTAssertGreaterThan(info.width, 5000)

        func render(_ recipe: EditRecipe, _ maxPixel: Int, whole: Bool = false) async throws -> CGImage {
            let start = ContinuousClock.now
            let data = try await engine.renderReviewItem(
                cardID: card, itemID: id, recipe: recipe, maxPixel: maxPixel, wholeFrame: whole)
            print("render \(maxPixel) whole \(whole): \(ContinuousClock.now - start), \(data.count) bytes")
            return try image(data)
        }
        let full = try await render(EditRecipe(), Int(info.width))
        XCTAssertEqual(Double(full.width), info.width, accuracy: 1, "every pixel of the original")
        let square = try await render(recipe, 1024)
        XCTAssertEqual(square.width, square.height)
        _ = try await render(recipe, 2432)
        // Crop mode: the whole turned photo, with transparent corners.
        var tilted = recipe
        tilted.crop.angle = 5
        let whole = try await render(tilted, 2432, whole: true)
        XCTAssertGreaterThan(whole.width, whole.height)
        XCTAssertFalse([.none, .noneSkipLast, .noneSkipFirst].contains(whole.alphaInfo))

        // The review thumbnails show the edit once it is saved.
        let before = try image(await engine.reviewThumbnail(cardID: card, itemID: id, maxPixel: 512))
        XCTAssertNotEqual(before.width, before.height)
        try await engine.saveReviewRecipe(cardID: card, itemID: id, recipe: recipe)
        let after = try image(await engine.reviewThumbnail(cardID: card, itemID: id, maxPixel: 512))
        XCTAssertEqual(after.width, after.height)
    }

    func testTheRendererDropsAnIdleOriginal() async throws {
        let data = try Data(contentsOf: Fixtures.require(Fixtures.rw2))
        let renderer = ReviewRenderer(idleTime: .milliseconds(100))
        _ = try await renderer.open(key: "a.RW2") { data }
        let open = await renderer.isOpen
        XCTAssertTrue(open)
        try await Task.sleep(for: .milliseconds(600))
        let later = await renderer.isOpen
        XCTAssertFalse(later)
    }
}
