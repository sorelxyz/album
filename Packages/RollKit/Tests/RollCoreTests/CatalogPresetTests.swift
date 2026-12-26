import CoreGraphics
import Foundation
import GRDB
import XCTest
@testable import RollCore

final class CatalogPresetTests: XCTestCase {
    private func preset(_ name: String, _ group: String = Preset.ownGroup, day: Double = 0) -> Preset {
        var values = PresetValues()
        values.light.exposure = 0.5
        values.look.curve = [.init(x: 0, y: 0.1), .init(x: 1, y: 0.9)]
        return Preset(
            name: name, group: group, values: values, missing: ["a mask"], createdAt: Date(timeIntervalSince1970: day * 86_400))
    }

    func testOwnOnesFirstThenTheNewestGroup() throws {
        let catalog = try Catalog.inMemory()
        XCTAssertEqual(try catalog.presets(), [])
        try catalog.savePresets([
            preset("Rome", "Trips", day: 1), preset("Film 10", "Old films", day: 2), preset("Film 2", "Old films", day: 3),
            preset("Zurich", day: 1), preset("amber", day: 9), preset("Athens", "Trips", day: 2),
        ])
        XCTAssertEqual(try catalog.presets().map(\.name), ["amber", "Zurich", "Film 2", "Film 10", "Athens", "Rome"])
    }

    func testEverythingOfAPresetComesBack() throws {
        let catalog = try Catalog.inMemory()
        var one = preset("One", "Group", day: 3)
        try catalog.savePresets([one, preset("Two")])
        XCTAssertEqual(try catalog.presets().last, one)

        // The same id: it takes the place of the one before.
        (one.name, one.group) = ("Another", "Else")
        one.values.look.grain = 12
        one.missing = []
        try catalog.savePresets([one])
        XCTAssertEqual(try catalog.presets().count, 2)
        XCTAssertEqual(try catalog.presets().last, one)

        XCTAssertEqual(try catalog.deletePresets(ids: [one.id, UUID()]), 1)
        XCTAssertEqual(try catalog.presets().map(\.name), ["Two"])
        XCTAssertEqual(try catalog.deletePresets(ids: [one.id]), 0)
    }

    func testANameIsNeeded() throws {
        let catalog = try Catalog.inMemory()
        XCTAssertThrowsError(try catalog.savePresets([preset("Good"), preset(" \n")])) {
            XCTAssertEqual($0 as? CatalogError, .invalidName)
        }
        XCTAssertEqual(try catalog.presets(), [], "all of them or none")
        try catalog.savePresets([preset(" My look ")])
        XCTAssertEqual(try catalog.presets().map(\.name), ["My look"])
    }

    /// A row that this version cannot read hides no other one.
    func testAPresetThatCannotBeReadIsLeftOut() throws {
        let catalog = try Catalog.inMemory()
        let (good, bad) = (preset("Good"), preset("Bad"))
        try catalog.savePresets([good, bad])
        try catalog.database.write {
            try $0.execute(sql: "UPDATE preset SET content = 'no text' WHERE id = ?", arguments: [bad.id.uuidString])
        }
        XCTAssertEqual(try catalog.presets(), [good])
    }

    func testPresetsSurviveACatalogCopy() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("presets-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let catalog = try Catalog(path: folder.appendingPathComponent("catalog.sqlite"))
        let presets = [preset("Mine", day: 1), preset("Bought", "Group", day: 2)]
        try catalog.savePresets(presets)

        // The copy that the backup takes, and a library that a recovery puts in place from it.
        let copy = folder.appendingPathComponent("copy.sqlite")
        try catalog.snapshot(to: copy)
        XCTAssertEqual(try Catalog.openReadOnly(path: copy).presets(), presets)
        let recovered = try Catalog(path: folder.appendingPathComponent("recovered.sqlite"))
        try recovered.savePresets([preset("Gone")])
        try recovered.replaceContent(withCatalogAt: copy)
        XCTAssertEqual(try recovered.presets(), presets)
    }

    // MARK: The shapes of the edited photos

    private func insertPhoto(_ catalog: Catalog, _ name: String) throws -> Int64 {
        try XCTUnwrap(catalog.insertAsset(
            Asset(contentHash: name, originalName: "\(name).RW2", kind: .photo, captureDate: Date(timeIntervalSince1970: 0),
                  byteSize: 1, pixelWidth: 6000, pixelHeight: 4000, remoteID: name, importedAt: Date(timeIntervalSince1970: 0)),
            subjects: [], collections: []).id)
    }

    func testShapesWithManyMasksLoadFast() throws {
        let catalog = try Catalog.inMemory()
        var recipe = EditRecipe()
        recipe.crop.quarterTurns = 1
        // Half of the text is a picture, half are the numbers of strokes.
        let picture = Data((0..<23_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let points = (0..<2_100).map { CGPoint(x: Double($0 % 97) / 97, y: Double($0 % 89) / 89) }
        recipe.masks = [EditMask(parts: [
            .init(.picture(MaskPicture(png: picture))), .init(.brush(BrushStroke(points: points, size: 0.1))),
        ])]
        XCTAssertGreaterThan(try JSONEncoder().encode(recipe.masks).count, 60_000)
        for index in 0..<500 {
            try catalog.saveEdit(assetID: insertPhoto(catalog, "p\(index)"), recipe: recipe, now: Date())
        }
        let start = ContinuousClock.now
        let shapes = try catalog.editedAspectRatios()
        let took = ContinuousClock.now - start
        XCTAssertEqual(shapes.count, 500)
        XCTAssertEqual(try XCTUnwrap(shapes.values.first), 4000.0 / 6000, accuracy: 0.001)
        XCTAssertLessThan(took, .milliseconds(300))
    }

    /// One damaged row changes nothing for the other photos.
    func testAnEditThatCannotBeReadHasNoShape() throws {
        let catalog = try Catalog.inMemory()
        var recipe = EditRecipe()
        recipe.crop.quarterTurns = 1
        var ids: [Int64] = []
        for (index, text) in [nil, "no text", #"{"crop": "#, #"{"crop": 7}"#, #"{"version": 2}"#].enumerated() {
            let id = try insertPhoto(catalog, "p\(index)")
            ids.append(id)
            try catalog.saveEdit(assetID: id, recipe: recipe, now: Date())
            guard let text else { continue }
            try catalog.database.write {
                try $0.execute(sql: "UPDATE edit SET recipe = ? WHERE assetID = ?", arguments: [text, id])
            }
        }
        XCTAssertEqual(try catalog.editedAspectRatios().keys.sorted(), [ids[0]])
    }
}
