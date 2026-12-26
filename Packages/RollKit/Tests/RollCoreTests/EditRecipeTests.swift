import Foundation
import GRDB
@testable import RollCore
import XCTest

final class EditRecipeTests: XCTestCase {
    /// A recipe with a value away from the default in every section.
    private func editedRecipe() -> EditRecipe {
        var recipe = EditRecipe()
        recipe.light.exposure = 1.25
        recipe.light.contrast = 20
        recipe.light.highlights = -40
        recipe.light.shadows = 35
        recipe.light.whites = 10
        recipe.light.blacks = -15
        recipe.color.temperature = 5200
        recipe.color.tint = 12
        recipe.color.vibrance = 25
        recipe.color.saturation = -10
        recipe.detail.sharpness = 40
        recipe.detail.noiseReduction = 30
        recipe.optics.lensCorrection = false
        return recipe
    }

    func testDefaultIsIdentity() {
        let recipe = EditRecipe()
        XCTAssertEqual(recipe.version, EditRecipe.currentVersion)
        XCTAssertTrue(recipe.isIdentity)
        for section in EditSection.allCases {
            XCTAssertTrue(recipe.isEnabled(section), "\(section)")
            XCTAssertTrue(recipe.isDefault(section), "\(section)")
        }
        XCTAssertEqual(recipe.light.exposure, 0)
        XCTAssertNil(recipe.color.temperature)
        XCTAssertNil(recipe.color.tint)
        XCTAssertTrue(recipe.optics.lensCorrection)

        var exposure = EditRecipe()
        exposure.light.exposure = 0.5
        XCTAssertFalse(exposure.isIdentity)
        XCTAssertFalse(exposure.isDefault(.light))
        // A disabled section renders nothing, so the recipe renders like the original.
        exposure.light.enabled = false
        XCTAssertTrue(exposure.isIdentity)

        var temperature = EditRecipe()
        temperature.color.temperature = 5000
        XCTAssertFalse(temperature.isIdentity)

        var lens = EditRecipe()
        lens.optics.lensCorrection = false
        XCTAssertFalse(lens.isIdentity)

        // Resetting a section gives its defaults again.
        var reset = editedRecipe()
        for section in EditSection.allCases { reset.reset(section) }
        XCTAssertEqual(reset, EditRecipe())
    }

    func testCodableRoundTripAndUnknownFieldsTolerated() throws {
        let recipe = editedRecipe()
        let data = try JSONEncoder().encode(recipe)
        XCTAssertEqual(try JSONDecoder().decode(EditRecipe.self, from: data), recipe)

        // Fields a later version adds are ignored; missing fields take their defaults.
        let json = #"""
            {"version": 1, "light": {"exposure": 0.5, "futureSlider": 3}, "future": {"x": 1},
             "color": {"enabled": false, "tint": 7}}
            """#
        let decoded = try JSONDecoder().decode(EditRecipe.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.light.exposure, 0.5)
        XCTAssertEqual(decoded.light.contrast, 0)
        XCTAssertTrue(decoded.light.enabled)
        XCTAssertFalse(decoded.color.enabled)
        XCTAssertEqual(decoded.color.tint, 7)
        XCTAssertNil(decoded.color.temperature)
        XCTAssertTrue(decoded.optics.lensCorrection)
        XCTAssertEqual(decoded.detail, EditRecipe.Detail())

        XCTAssertEqual(try JSONDecoder().decode(EditRecipe.self, from: Data("{}".utf8)), EditRecipe())

        // Values out of range are clamped, never passed on to the renderer.
        let wild = #"{"light": {"exposure": 40, "contrast": -500}, "color": {"temperature": 90000}, "detail": {"sharpness": -3}}"#
        let clamped = try JSONDecoder().decode(EditRecipe.self, from: Data(wild.utf8))
        XCTAssertEqual(clamped.light.exposure, 5)
        XCTAssertEqual(clamped.light.contrast, -100)
        XCTAssertEqual(clamped.color.temperature, 50000)
        XCTAssertEqual(clamped.detail.sharpness, 0)
    }

    private func decoded(_ json: String) throws -> EditRecipe {
        try JSONDecoder().decode(EditRecipe.self, from: Data(json.utf8))
    }

    func testAnOlderEditKeepsItsToneUntilItIsAskedFor() throws {
        var old = try decoded(#"{"version": 1, "light": {"exposure": 0.5, "highlights": -40}}"#)
        XCTAssertTrue(old.usesOlderTone)
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(old), as: UTF8.self).contains(#""version":1"#))
        // Other changes, hidden parts and a round trip leave it as it is.
        old.light.shadows = 20
        old.color.vibrance = 10
        XCTAssertTrue(old.usesOlderTone)
        XCTAssertTrue(old.applying(sectionsVisible: []).usesOlderTone)
        XCTAssertEqual(try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(old)), old)

        var current = old
        current.useCurrentTone()
        XCTAssertFalse(current.usesOlderTone)
        XCTAssertEqual(current.light, old.light)
        XCTAssertNotEqual(current, old)
        // An edit without a version is one of the first.
        XCTAssertTrue(try decoded(#"{"light": {"contrast": 5}}"#).usesOlderTone)
    }

    func testAnOlderEditWithoutToneIsACurrentOne() throws {
        // Nothing in it renders differently, so the next slider the user moves is the new one.
        let old = try decoded(#"{"version": 1, "light": {"exposure": 0.5}, "color": {"vibrance": 10}}"#)
        XCTAssertFalse(old.usesOlderTone)
        XCTAssertEqual(old.version, EditRecipe.currentVersion)
        XCTAssertEqual(try decoded(#"{"version": 1}"#), EditRecipe())

        // The same once the sliders are back at zero, by hand or by Reset.
        var byHand = try decoded(#"{"version": 1, "light": {"contrast": 30}}"#)
        byHand.light.contrast = 0
        XCTAssertEqual(byHand, EditRecipe())
        var byReset = try decoded(#"{"version": 1, "light": {"contrast": 30}}"#)
        byReset.reset(.light)
        XCTAssertEqual(byReset, EditRecipe())
    }

    func testANewerVersionIsKept() throws {
        // Sharing refuses what this Album cannot show, so the number must not get lost.
        var newer = try decoded(#"{"version": 7, "light": {"contrast": 5}}"#)
        newer.useCurrentTone()
        newer.light.contrast = 0
        XCTAssertEqual(newer.version, 7)
    }

    func testEnhancedIsOffUntilAskedFor() throws {
        XCTAssertFalse(EditRecipe().detail.enhanced)
        XCTAssertFalse(try decoded(#"{"version": 1, "detail": {"sharpness": 5}}"#).detail.enhanced)
        var recipe = EditRecipe()
        recipe.detail.enhanced = true
        XCTAssertFalse(recipe.isIdentity)
        XCTAssertEqual(try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(recipe)), recipe)
        recipe.reset(.detail)
        XCTAssertEqual(recipe, EditRecipe())
    }

    func testHiddenSectionsBecomeDisabled() {
        let recipe = editedRecipe()
        let applied = recipe.applying(sectionsVisible: [.light, .detail])
        XCTAssertTrue(applied.light.enabled)
        XCTAssertTrue(applied.detail.enabled)
        XCTAssertFalse(applied.color.enabled)
        XCTAssertFalse(applied.optics.enabled)
        // The values stay; only the flags change.
        XCTAssertEqual(applied.color.temperature, 5200)
        XCTAssertFalse(applied.optics.lensCorrection)

        // Before/After: no section visible renders the original.
        XCTAssertTrue(recipe.applying(sectionsVisible: []).isIdentity)
        XCTAssertEqual(recipe.applying(sectionsVisible: Set(EditSection.allCases)), recipe)

        // A section that is off stays off, also when it is visible.
        var off = recipe
        off.color.enabled = false
        XCTAssertFalse(off.applying(sectionsVisible: Set(EditSection.allCases)).color.enabled)
    }

    func testCatalogStoresOneRecipePerAssetAndCascades() throws {
        let catalog = try Catalog.inMemory()
        let asset = try catalog.insertAsset(
            Asset(contentHash: "h1", originalName: "P1.RW2", kind: .photo, captureDate: Date(timeIntervalSince1970: 0),
                  byteSize: 1, remoteID: "r1", importedAt: Date(timeIntervalSince1970: 0)),
            subjects: [], collections: [])
        let id = try XCTUnwrap(asset.id)
        XCTAssertNil(try catalog.edit(assetID: id))

        var recipe = EditRecipe()
        recipe.light.exposure = 1
        try catalog.saveEdit(assetID: id, recipe: recipe, now: Date(timeIntervalSince1970: 5))
        XCTAssertEqual(try catalog.edit(assetID: id), recipe)
        recipe.light.exposure = 2
        try catalog.saveEdit(assetID: id, recipe: recipe, now: Date(timeIntervalSince1970: 6))
        XCTAssertEqual(try catalog.edit(assetID: id), recipe)
        XCTAssertEqual(try catalog.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM edit") }, 1)

        XCTAssertThrowsError(try catalog.saveEdit(assetID: 999, recipe: recipe, now: Date()))

        try catalog.database.write { try $0.execute(sql: "DELETE FROM asset WHERE id = ?", arguments: [id]) }
        XCTAssertEqual(try catalog.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM edit") }, 0)

        XCTAssertFalse(try catalog.deleteEdit(assetID: id))
    }

    func testStaleThumbnailMarkClearsOnlyForTheStoredRecipe() throws {
        let catalog = try Catalog.inMemory()
        let asset = try catalog.insertAsset(
            Asset(contentHash: "h2", originalName: "P2.RW2", kind: .photo, captureDate: Date(timeIntervalSince1970: 0),
                  byteSize: 1, remoteID: "r2", importedAt: Date(timeIntervalSince1970: 0)),
            subjects: [], collections: [])
        let id = try XCTUnwrap(asset.id)
        var first = EditRecipe()
        first.light.exposure = 1
        var second = first
        second.light.exposure = 2

        try catalog.setEdit(assetID: id, recipe: first, now: Date(), markThumbnailsStale: true)
        XCTAssertEqual(try catalog.staleThumbnailAssetIDs(), [id])
        // A newer save came in: a render of the first recipe does not clear the mark.
        try catalog.setEdit(assetID: id, recipe: second, now: Date(), markThumbnailsStale: true)
        XCTAssertFalse(try catalog.clearStaleThumbnails(assetID: id, rendered: first))
        XCTAssertEqual(try catalog.staleThumbnailAssetIDs(), [id])
        XCTAssertTrue(try catalog.clearStaleThumbnails(assetID: id, rendered: second))
        XCTAssertEqual(try catalog.staleThumbnailAssetIDs(), [])

        // A revert (nil recipe) marks too, and clears only for a render without a recipe.
        try catalog.setEdit(assetID: id, recipe: nil, now: Date(), markThumbnailsStale: true)
        XCTAssertNil(try catalog.edit(assetID: id))
        XCTAssertFalse(try catalog.clearStaleThumbnails(assetID: id, rendered: second))
        XCTAssertTrue(try catalog.clearStaleThumbnails(assetID: id, rendered: nil))
    }
}
