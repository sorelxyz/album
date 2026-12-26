import Foundation
import GRDB
@testable import RollCore
import XCTest

/// The catalog side of a recovery: the migration of a live catalog, the copy before it, and the one step that puts a
/// recovered catalog in place.
final class RecoveryCatalogTests: XCTestCase {
    private struct CopyFailed: Error {}

    func testACatalogOfAnOlderVersionIsOfferedBeforeItsMigration() throws {
        let file = try OldCatalogs.copy(OldCatalogs.favourites, for: self)
        var offered: [String] = []
        _ = try Catalog(path: file, beforeMigration: { old in
            offered = try old.database.read { try Migrations.migrator.appliedMigrations($0) }
        })
        XCTAssertEqual(offered.last, "m5-favourites-ai")

        // Not again: the file is up to date now. And never for a new file.
        _ = try Catalog(path: file, beforeMigration: { _ in XCTFail("no migration is due") })
        let new = file.deletingLastPathComponent().appendingPathComponent("new.sqlite")
        _ = try Catalog(path: new, beforeMigration: { _ in XCTFail("a new file has nothing to keep") })
    }

    func testNoMigrationRunsWhenTheCopyFails() throws {
        let file = try OldCatalogs.copy(OldCatalogs.favourites, for: self)
        XCTAssertThrowsError(try Catalog(path: file, beforeMigration: { _ in throw CopyFailed() })) {
            XCTAssertTrue($0 is CopyFailed)
        }
        let queue = try DatabaseQueue(path: file.path)
        XCTAssertEqual(try queue.read { try Migrations.migrator.appliedMigrations($0) }.last, "m5-favourites-ai")
        XCTAssertFalse(try queue.read { try $0.tableExists("libraryInfo") })
    }

    func testObjectsWithoutAPhotoAreUploadedFirst() throws {
        let catalog = try Catalog.inMemory()
        let asset = try catalog.insertAsset(
            Asset(contentHash: "a", originalName: "A.JPG", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "a"),
            subjects: [], collections: [])
        func enqueue(_ key: String, _ role: ObjectRole, _ assetID: Int64?) throws {
            _ = try catalog.enqueue(UploadJob(
                assetID: assetID, role: role, destinationID: "hot", remoteKey: key, localFile: key, byteCount: 1,
                sha256Hex: "x", crc64: 0))
        }
        try enqueue("2026/01/a.age", .original, asset.id)
        try enqueue("2026/01/a.json.age", .sidecar, asset.id)
        try enqueue("library/000001-aaaa.json.age", .library, nil)
        try enqueue("catalog/roll.sqlite.age", .snapshot, nil)
        XCTAssertEqual(
            try catalog.dueJobs(destinationID: "hot", now: Date(), limit: 10).map(\.role),
            [.library, .snapshot, .original, .sidecar])
    }

    func testReplacingTheContentIsOneStep() throws {
        let source = try OldCatalogs.copy(OldCatalogs.favourites, for: self)
        let prepared = try Catalog.openCopy(path: source)
        let wanted = try CatalogRows.all(prepared.database)
        try prepared.close()

        let file = source.deletingLastPathComponent().appendingPathComponent("live.sqlite")
        let live = try Catalog(path: file)
        _ = try live.insertAsset(
            Asset(contentHash: "mine", originalName: "MINE.JPG", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "mine"),
            subjects: [("dog", 1)], collections: ["Mine"])
        let before = try CatalogRows.all(live.database)
        let reader = try Catalog.openReadOnly(path: file)

        // A file that is no catalog of this version changes nothing.
        let foreign = source.deletingLastPathComponent().appendingPathComponent("foreign.sqlite")
        try DatabaseQueue(path: foreign.path).write { try $0.execute(sql: "CREATE TABLE asset (id INTEGER)") }
        XCTAssertThrowsError(try live.replaceContent(withCatalogAt: foreign))
        XCTAssertEqual(try CatalogRows.all(live.database), before)

        try live.replaceContent(withCatalogAt: source)
        var after = try CatalogRows.all(live.database)
        // The search index is made again: its shadow tables can differ, its answers not.
        for table in after.keys where table.hasPrefix("assetSearch_") { after[table] = wanted[table] }
        XCTAssertEqual(after, wanted)
        XCTAssertEqual(try live.search(SearchQuery(text: "lisbon")).count, 2)
        XCTAssertEqual(try live.search(SearchQuery(text: "dog")).count, 0)
        XCTAssertEqual(try reader.search(SearchQuery()).count, try live.search(SearchQuery()).count)
        try live.database.read { db in
            XCTAssertEqual(try Bool.fetchOne(db, sql: "PRAGMA foreign_keys"), true)
        }
        // The next photo gets an id that no photo had.
        let highest = try live.database.read { try Int64.fetchOne($0, sql: "SELECT MAX(id) FROM asset") ?? 0 }
        let added = try live.insertAsset(
            Asset(contentHash: "new", originalName: "N.JPG", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "new"),
            subjects: [], collections: [])
        XCTAssertGreaterThan(try XCTUnwrap(added.id), highest)
    }

    func testACopyIsCheckedBeforeItIsOpened() throws {
        let good = try OldCatalogs.copy(OldCatalogs.favourites, for: self)
        let folder = good.deletingLastPathComponent()
        XCTAssertTrue(try Catalog.openCopy(path: good).isUpToDate())

        let newer = folder.appendingPathComponent("newer.sqlite")
        try FileManager.default.copyItem(at: OldCatalogs.favourites, to: newer)
        try DatabaseQueue(path: newer.path).write { try $0.execute(sql: "INSERT INTO grdb_migrations VALUES ('m99-future')") }
        XCTAssertThrowsError(try Catalog.openCopy(path: newer)) { XCTAssertEqual($0 as? CatalogCopyError, .newerVersion) }

        let damaged = folder.appendingPathComponent("damaged.sqlite")
        var bytes = try Data(contentsOf: OldCatalogs.favourites)
        for offset in stride(from: 9_000, to: 120_000, by: 7) { bytes[offset] ^= 0xFF }
        try bytes.write(to: damaged)
        XCTAssertThrowsError(try Catalog.openCopy(path: damaged)) { XCTAssertEqual($0 as? CatalogCopyError, .damaged) }

        let text = folder.appendingPathComponent("text.sqlite")
        try Data("no database".utf8).write(to: text)
        XCTAssertThrowsError(try Catalog.openCopy(path: text)) { XCTAssertEqual($0 as? CatalogCopyError, .damaged) }
        let empty = folder.appendingPathComponent("empty.sqlite")
        try Data().write(to: empty)
        XCTAssertThrowsError(try Catalog.openCopy(path: empty)) { XCTAssertEqual($0 as? CatalogCopyError, .damaged) }
    }

    /// A scan without a picture would save "no faces" for good.
    func testFacesWaitForThePicture() throws {
        let catalog = try Catalog.inMemory()
        for (name, state) in [("a", RecoveryItem.State.fill), ("b", .waiting), ("c", .check)] {
            let asset = try catalog.insertAsset(
                Asset(contentHash: name, originalName: name, kind: .photo, captureDate: Date(), byteSize: 1, remoteID: name),
                subjects: [], collections: [])
            try catalog.saveRecoveryItem(RecoveryItem(assetID: asset.id!, state: state))
        }
        XCTAssertEqual(try catalog.assetsNeedingFaceScan(limit: 10).map(\.originalName), ["c"])
    }
}

/// Every row of every table, as SQL literals.
enum CatalogRows {
    static func all(_ database: any DatabaseReader, without: [String] = []) throws -> [String: [String]] {
        try database.read { db in
            var result: [String: [String]] = [:]
            for table in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name") {
                let columns = try db.columns(in: table).map(\.name).filter { !without.contains($0) }
                let list = columns.map { "'\($0)=' || quote(\"\($0)\")" }.joined(separator: " || ' ' || ")
                result[table] = try String.fetchAll(db, sql: "SELECT \(list) AS line FROM \"\(table)\" ORDER BY line")
            }
            return result
        }
    }
}
