import Foundation
import GRDB
@testable import RollCore
@testable import RollEngine
import XCTest

final class PresetEngineTests: XCTestCase {
    private func preset(_ name: String, _ group: String = Preset.ownGroup) -> Preset {
        var values = PresetValues()
        values.look.grain = 20
        return Preset(name: name, group: group, values: values, createdAt: Date(timeIntervalSince1970: 1_000))
    }

    func testSavingAndDeletingPresets() async throws {
        let engine = try EngineHarness(self).makeEngine(start: false)
        let events = engine.events()
        var mine = preset("Mine")
        let film = preset("Film", "Group")
        try await engine.savePresets([mine, film])
        // The app reads them from the file.
        let app = try Catalog.openReadOnly(path: engine.catalogPath)
        XCTAssertEqual(try app.presets(), [mine, film])
        mine.name = "Winter"
        try await engine.savePresets([mine])
        XCTAssertEqual(try app.presets(), [mine, film])
        try await engine.deletePresets(ids: [film.id])
        XCTAssertEqual(try app.presets(), [mine])
        // Nothing changes: no event.
        try await engine.savePresets([])
        try await engine.deletePresets(ids: [film.id])
        await engine.emitEvent(.spaceChanged)
        var iterator = events.makeAsyncIterator()
        for expected in [EngineEvent.assetsChanged, .assetsChanged, .assetsChanged, .spaceChanged] {
            let event = await iterator.next()
            XCTAssertEqual(event, expected)
        }
        await engine.stop()
    }

    func testADeletedPresetChangesNoPhoto() async throws {
        let engine = try EngineHarness(self).makeEngine(start: false)
        let asset = try engine.catalog.insertAsset(
            Asset(contentHash: "h", originalName: "a", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "r"),
            subjects: [], collections: [])
        let id = try XCTUnwrap(asset.id), mine = preset("Mine")
        var recipe = EditRecipe()
        recipe.preset = AppliedPreset(mine, amount: 70)
        try await engine.savePresets([mine])
        try engine.catalog.saveEdit(assetID: id, recipe: recipe, now: Date())
        try await engine.deletePresets(ids: [mine.id])
        let after = try await engine.edit(assetID: id)
        XCTAssertEqual(after, recipe)
    }

    /// The backup makes a new copy of the catalog when this text changes.
    func testPresetsAreAChangeOfTheLibrary() throws {
        let catalog = try Catalog.inMemory()
        // The text of an empty library from before presets: the update alone is no change.
        let before = "2:cc2adad3a99f1ea78e32a8ccc0e9d44c629b8dd6b5c7bd27cf3efe08b5cabee0"
        XCTAssertEqual(try catalog.snapshotFingerprint(), before)
        var mine = preset("Mine")
        try catalog.savePresets([mine])
        let one = try catalog.snapshotFingerprint()
        XCTAssertNotEqual(one, before)
        mine.values.look.grain = 21
        try catalog.savePresets([mine])
        XCTAssertNotEqual(try catalog.snapshotFingerprint(), one)
        try catalog.deletePresets(ids: [mine.id])
        XCTAssertEqual(try catalog.snapshotFingerprint(), before)
    }
}
