import Foundation
import GRDB
@testable import RollCore
import XCTest

/// `Tests/OldCatalogs/m2-faces.sqlite` is a catalog file that Album 1 made (commit 1e62f69), with its own code: photos
/// and a video, one with an edit, one with stale thumbnails, one in Recently Deleted, one purged, one that is not on the
/// Mac; albums, named, hidden and face-less people, faces, card files, jobs in every state and a remote deletion.
enum OldCatalogs {
    static let faces = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("OldCatalogs/m2-faces.sqlite")

    /// The catalog of `Tests/OldCatalogs/m5-library`, a whole library that Album 2 made with its own code (commit 8eef8b8),
    /// with its two places: photos, a video, an AI edit, a favourite, an edit, albums, named, hidden and unnamed people, one
    /// photo in Recently Deleted, one purged whose copy in the second place still waits for its removal. The keys in
    /// `test-keys.json` were made for this file and open nothing else.
    static let favourites = faces.deletingLastPathComponent().appendingPathComponent("m5-library/catalog.sqlite")

    /// A copy that the test may change.
    static func copy(_ source: URL = faces, for test: XCTestCase) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("old-catalog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("catalog.sqlite")
        try FileManager.default.copyItem(at: source, to: file)
        return file
    }
}

final class OldCatalogTests: XCTestCase {
    private static let newColumns = ["isFavourite", "aiSourceID", "aiPrompt", "aiHeld"]
    private static let recoveryTables = ["libraryInfo", "catalogCopy", "recoveryItem", "placeCheck", "keyRemoval"]
    private static let shareTables = ["share", "shareItem", "shareFile", "shareEncode"]
    private static let spaceColumns = ["lastUsedAt", "cleanedAt"]
    private static let groupTables = ["assetLikeness", "assetGroup"]
    private static let spaceTables = ["localCopy", "leavingOriginal", "damagedOriginal", "refusedRemoval"]
    private static let presetTables = ["preset"]

    func testMigrationToFavouritesAndAIKeepsEverything() throws {
        let file = try OldCatalogs.copy(for: self)
        let before: [String: [String]]
        do {
            let old = try DatabaseQueue(path: file.path)
            before = try CatalogRows.all(old)
            XCTAssertEqual(try old.read { try Migrations.migrator.appliedMigrations($0) }.last, "m2-faces")
            try old.close()
        }
        // The file has something in every table that a user would miss.
        for table in [
            "asset", "assetSubject", "collection", "assetCollection", "person", "assetPerson", "cardFile", "uploadJob", "edit",
            "editThumbnailStale", "remoteDeletion", "face", "assetSearch",
        ] {
            XCTAssertFalse(before[table]?.isEmpty ?? true, table)
        }

        let catalog = try Catalog(path: file)
        var after = try CatalogRows.all(catalog.database, without: Self.newColumns + Self.spaceColumns)
        after["grdb_migrations"]?.removeAll { $0.contains("m5-favourites-ai") || $0.contains("m6-") || $0.contains("m7-") }
        let newTables = Self.recoveryTables + Self.shareTables + Self.spaceTables + Self.presetTables + Self.groupTables
        for table in newTables { XCTAssertEqual(after.removeValue(forKey: table), [], table) }
        XCTAssertEqual(Set(after.keys), Set(before.keys))
        for (table, lines) in before { XCTAssertEqual(after[table], lines, table) }

        // The new columns say: no favourite, no AI edit, nothing held.
        for asset in try catalog.database.read({ try Asset.fetchAll($0) }) {
            XCTAssertFalse(asset.isFavourite)
            XCTAssertNil(asset.aiSourceID)
            XCTAssertNil(asset.aiPrompt)
            XCTAssertFalse(asset.aiHeld)
        }
        XCTAssertEqual(try catalog.search(SearchQuery()).count, 6)
        XCTAssertEqual(try catalog.recentlyDeleted().count, 1)
        XCTAssertEqual(try catalog.search(SearchQuery(text: "ana")).count, 3)
        try catalog.database.read { db in
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok")
        }
    }

    /// The catalog of the installed app: the migrations for the recovery, for sharing, for the space and for presets only add
    /// empty tables and empty columns: nothing was used yet, nothing is leaving, and no copy or link is there.
    func testMigrationToRecoveryKeepsEverything() throws {
        let file = try OldCatalogs.copy(OldCatalogs.favourites, for: self)
        let old = try DatabaseQueue(path: file.path)
        let before = try CatalogRows.all(old)
        try old.close()

        let catalog = try Catalog(path: file)
        var after = try CatalogRows.all(catalog.database, without: Self.spaceColumns)
        after["grdb_migrations"]?.removeAll { $0.contains("m6-") || $0.contains("m7-") }
        let newTables = Self.recoveryTables + Self.shareTables + Self.spaceTables + Self.presetTables + Self.groupTables
        for table in newTables { XCTAssertEqual(after.removeValue(forKey: table), [], table) }
        XCTAssertEqual(Set(after.keys), Set(before.keys))
        for (table, lines) in before { XCTAssertEqual(after[table], lines, table) }
        XCTAssertEqual(try catalog.search(SearchQuery()).count, 8)
        XCTAssertEqual(try catalog.recentlyDeleted().count, 1)
    }
}
