import Foundation
import GRDB
@testable import RollCore
@testable import RollEngine
import XCTest

/// What the user did on a new Mac before the old library came back: it comes along, and it replaces nothing of that library.
final class RecoveryMergeTests: XCTestCase {
    private var mine: Catalog!
    private var recovered: Catalog!
    private let start = Date(timeIntervalSince1970: 1_797_000_000)

    override func setUpWithError() throws {
        mine = try Catalog.inMemory()
        recovered = try Catalog.inMemory()
    }

    /// Photos with these names, by name. The same name is the same content on both Macs.
    @discardableResult
    private func add(_ names: String, to catalog: Catalog) throws -> [String: Int64] {
        for name in names.map(String.init) {
            let asset = Asset(
                contentHash: "hash \(name)", originalName: "\(name).JPG", kind: .photo, captureDate: start, byteSize: 5,
                remoteID: RemoteID.make(), importedAt: start)
            _ = try catalog.insertAsset(asset, subjects: [], collections: [])
        }
        return try ids(catalog)
    }

    private func ids(_ catalog: Catalog) throws -> [String: Int64] {
        try Dictionary(uniqueKeysWithValues: catalog.allAssets().map { (String($0.originalName.prefix(1)), $0.id!) })
    }

    private func merge(isSameLibrary: Bool = false) throws {
        let local = LibraryLoader.LocalLibrary(
            catalog: mine, thumbsRoot: FileManager.default.temporaryDirectory.appendingPathComponent("none"), isSameLibrary: isSameLibrary)
        try recovered.apply(LibraryLoader.merge(local, into: recovered), now: start)
        XCTAssertEqual(try recovered.database.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }, [])
    }

    private func setFound(_ first: Int64, _ others: Int64..., in catalog: Catalog) throws {
        try catalog.saveLikeness(assetID: first, sharpness: 1, alike: [], scannedAt: start)
        for other in others { try catalog.saveLikeness(assetID: other, sharpness: 1, alike: [first], scannedAt: start) }
    }

    /// The groups of the recovered library: the names of each, the one on top in capitals.
    private func groups() throws -> [String] {
        let names = Dictionary(uniqueKeysWithValues: try ids(recovered).map { ($1, $0) })
        return Set(try recovered.groups().values.map { group in
            group.members.compactMap { names[$0] }.sorted().map { $0 == names[group.top] ? $0 : $0.lowercased() }.joined()
        }).sorted()
    }

    // MARK: Presets

    private func preset(_ name: String, id: UUID = UUID(), grain: Double = 20) -> Preset {
        var values = PresetValues()
        values.look.grain = grain
        return Preset(id: id, name: name, group: Preset.ownGroup, values: values, missing: ["A profile"], createdAt: start)
    }

    func testPresetsComeAlongAndReplaceNone() throws {
        let both = UUID(), old = preset("Old", id: both, grain: 5), new = preset("New")
        try recovered.savePresets([old])
        try mine.savePresets([preset("Changed here", id: both), new])
        try merge()
        XCTAssertEqual(try recovered.presets(), [new, old])
    }

    // MARK: Location

    func testALocationFillsOnlyAnEmptyOne() throws {
        let here = try add("ABC", to: mine), there = try add("AB", to: recovered)
        try mine.setLocation(assetIDs: Array(here.values), place: "Rome")
        try recovered.setLocation(assetIDs: [XCTUnwrap(there["B"])], place: "Oslo")
        try merge()
        XCTAssertEqual(try recovered.allAssets().map(\.place), ["Rome", "Oslo", "Rome"])
        func found(_ text: String) throws -> [String] {
            try recovered.search(SearchQuery(text: text)).map(\.originalName).sorted()
        }
        XCTAssertEqual(try found("Rome"), ["A.JPG", "C.JPG"])
        XCTAssertEqual(try found("Oslo"), ["B.JPG"])
    }

    // MARK: Groups

    func testAGroupMadeByHandComesAlong() throws {
        // The numbers of the groups are the same on both Macs, and they mean different ones.
        let here = try add("CDX", to: mine), there = try add("ABC", to: recovered)
        try mine.groupPhotos(ids: [here["C"]!, here["D"]!])
        try mine.putOnTop(assetID: here["C"]!)
        try recovered.groupPhotos(ids: [there["A"]!, there["B"]!])
        try recovered.putOnTop(assetID: there["A"]!)
        try merge()
        XCTAssertEqual(try groups(), ["Ab", "Cd"])
        // It stays a decision of the user: the engine does not join the two.
        let now = try ids(recovered)
        try recovered.saveLikeness(assetID: now["D"]!, sharpness: 1, alike: [now["A"]!], scannedAt: start)
        XCTAssertEqual(try groups(), ["Ab", "Cd"])
    }

    /// What the engine found here it finds again: it did not look at these photos in the recovered library yet.
    func testAGroupOfTheEngineIsNotADecision() throws {
        let here = try add("AB", to: mine)
        try setFound(here["A"]!, here["B"]!, in: mine)
        try merge()
        XCTAssertEqual(try groups(), [])
        XCTAssertEqual(try recovered.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM assetLikeness") }, 0)
    }

    func testTheDecisionsOfTheRecoveredLibraryWin() throws {
        let here = try add("ABCDEF", to: mine), there = try add("ABCDEF", to: recovered)
        // Here A and C, D and E, and F alone; there A and B, D out of every group, and F on top of a group with E.
        try mine.groupPhotos(ids: [here["A"]!, here["C"]!])
        try mine.groupPhotos(ids: [here["D"]!, here["E"]!, here["F"]!])
        try mine.takeOutOfGroup(ids: [here["F"]!])
        try recovered.groupPhotos(ids: [there["A"]!, there["B"]!])
        try setFound(there["D"]!, there["E"]!, there["F"]!, in: recovered)
        try recovered.takeOutOfGroup(ids: [there["D"]!])
        try recovered.putOnTop(assetID: there["F"]!)
        let before = try rows(recovered)
        try merge()
        XCTAssertEqual(try rows(recovered), before)
    }

    private func rows(_ catalog: Catalog) throws -> [Row] {
        try catalog.database.read { try Row.fetchAll($0, sql: "SELECT * FROM assetGroup ORDER BY assetID") }
    }

    func testADecisionOfThisMacChangesAGroupThatTheEngineFound() throws {
        let here = try add("ABCDE", to: mine), there = try add("ABCDE", to: recovered)
        try setFound(there["A"]!, there["B"]!, there["C"]!, there["D"]!, there["E"]!, in: recovered)
        XCTAssertEqual(try groups().count, 1)
        // One group there, and the user made two of it here and took one photo out.
        try mine.groupPhotos(ids: [here["A"]!, here["B"]!])
        try mine.putOnTop(assetID: here["A"]!)
        try mine.groupPhotos(ids: [here["C"]!, here["D"]!, here["E"]!])
        try mine.putOnTop(assetID: here["C"]!)
        try mine.takeOutOfGroup(ids: [here["E"]!])
        try merge()
        XCTAssertEqual(try groups(), ["Ab", "Cd"])
        // The engine does not take it back in.
        try recovered.saveLikeness(assetID: there["E"]!, sharpness: 1, alike: [there["D"]!], scannedAt: start)
        XCTAssertEqual(try groups(), ["Ab", "Cd"])
    }

    /// "Put on top" in a group that the engine found: the group stays whole.
    func testAPhotoThatWasPutOnTopHereIsOnTop() throws {
        let here = try add("ABC", to: mine), there = try add("ABC", to: recovered)
        try setFound(here["A"]!, here["B"]!, here["C"]!, in: mine)
        try mine.putOnTop(assetID: here["B"]!)
        try setFound(there["A"]!, there["B"]!, there["C"]!, in: recovered)
        try merge()
        XCTAssertEqual(try groups(), ["aBc"])
    }

    /// Photos that are only here: the engine finds the others again, and they join the one on top.
    func testAPhotoOnTopWaitsForItsGroup() throws {
        let here = try add("AB", to: mine)
        try setFound(here["A"]!, here["B"]!, in: mine)
        try mine.putOnTop(assetID: here["A"]!)
        try merge()
        XCTAssertEqual(try groups(), [])
        let now = try ids(recovered)
        try setFound(now["A"]!, now["B"]!, in: recovered)
        XCTAssertEqual(try groups(), ["Ab"])
    }

    // MARK: The same library

    /// "Use this Mac again": the recovered copy is the newer state of the same library, so an older state adds nothing to it.
    func testAnEarlierStateOfTheSameLibraryAddsNothing() throws {
        let here = try add("AB", to: mine)
        try add("AB", to: recovered)
        try mine.savePresets([preset("Deleted meanwhile")])
        try mine.setLocation(assetIDs: Array(here.values), place: "Rome")
        try mine.groupPhotos(ids: Array(here.values))
        try merge(isSameLibrary: true)
        XCTAssertEqual(try recovered.presets(), [])
        XCTAssertEqual(try recovered.allAssets().map(\.place), [nil, nil])
        XCTAssertEqual(try rows(recovered), [])
    }

    // MARK: On two Macs

    private func files(_ old: OldLibrary, new: [String], again: [String]) throws -> [URL] {
        let drop = old.clouds.root.appendingPathComponent("drop", isDirectory: true)
        return try TestPictures.files(new, in: drop) + again.map { name in
            let copy = drop.appendingPathComponent("Again \(name)")
            try FileManager.default.copyItem(at: OldLibrary.source.appendingPathComponent("Library/2025/06/\(name)"), to: copy)
            return copy
        }
    }

    func testTheWorkOfANewMacComesAlong() async throws {
        let old = try OldLibrary(self)
        try await old.mac.open()
        try await old.mac.settle()
        let before = try XCTUnwrap(old.mac.engine)
        try await before.savePresets([preset("Old")])
        try await before.setLocation(assetIDs: [old.mac.id("P1016.JPG")], place: "Oslo")
        try await before.groupPhotos(ids: [old.mac.id("P1011.JPG"), old.mac.id("P1012.JPG")])
        try await old.copyCatalog()
        await old.mac.quit()

        let mac = try old.newMac(self), engine = try await mac.open()
        try await mac.add(files(old, new: ["LATER1.JPG", "LATER2.JPG", "LATER3.JPG"], again: ["P1015.JPG", "P1016.JPG"]))
        try await engine.savePresets([preset("New")])
        try await engine.setLocation(
            assetIDs: ["LATER1.JPG", "Again P1015.JPG", "Again P1016.JPG"].map { try mac.id($0) }, place: "Rome")
        try await engine.groupPhotos(ids: [mac.id("LATER2.JPG"), mac.id("Again P1015.JPG")])
        try await mac.recover(old.passphrase)
        try await mac.settle()

        XCTAssertEqual(try engine.catalog.presets().map(\.name), ["New", "Old"])
        for (name, place) in [("LATER1.JPG", "Rome"), ("P1015.JPG", "Rome"), ("P1016.JPG", "Oslo")] {
            XCTAssertEqual(try mac.asset(name).place, place, name)
        }
        XCTAssertEqual(
            try engine.catalog.search(SearchQuery(text: "Rome")).map(\.originalName).sorted(), ["LATER1.JPG", "P1015.JPG"])
        func group(_ name: String) throws -> [String]? {
            try engine.catalog.group(of: mac.id(name))?.members.compactMap { try engine.catalog.asset(id: $0)?.originalName }.sorted()
        }
        XCTAssertEqual(try group("P1015.JPG"), ["LATER2.JPG", "P1015.JPG"])
        XCTAssertEqual(try group("P1011.JPG"), ["P1011.JPG", "P1012.JPG"])
    }

    /// The first thing on a new Mac can be an import of presets.
    func testPresetsOfAMacWithoutPhotosComeAlong() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self), engine = try await mac.open()
        let copy = mac.appSupport.appendingPathComponent("catalog-before-recovery.sqlite")
        try await engine.savePresets([preset("New")])
        try await mac.recover(old.passphrase)
        try await mac.settle()
        XCTAssertEqual(try engine.catalog.presets().map(\.name), ["New"])
        XCTAssertEqual(try mac.names(), OldLibrary.names)
        XCTAssertEqual(try Catalog.openCopy(path: copy).presets().map(\.name), ["New"], "the catalog from before stays in a file")
    }
}
