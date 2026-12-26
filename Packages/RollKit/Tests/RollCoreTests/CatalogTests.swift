import Foundation
import GRDB
@testable import RollCore
import XCTest

/// Builds a UTC date at noon so month and day checks do not depend on the time zone.
func utcDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

func makeAsset(
    hash: String,
    name: String = "P1000001.RW2",
    kind: MediaKind = .photo,
    date: Date = utcDate(2026, 12, 15),
    place: String? = nil,
    camera: String? = "DC-S5M2X",
    lens: String? = "LUMIX S 20-60/F3.5-5.6",
    importedAt: Date = utcDate(2026, 12, 20)
) -> Asset {
    Asset(
        contentHash: hash,
        originalName: name,
        kind: kind,
        captureDate: date,
        timeZoneOffsetSeconds: 0,
        byteSize: 1_000,
        cameraModel: camera,
        lensModel: lens,
        place: place,
        remoteID: "r" + hash,
        importedAt: importedAt
    )
}

final class CatalogTests: XCTestCase {
    func testInsertAndFetchByHash() throws {
        let catalog = try Catalog.inMemory()
        let inserted = try catalog.insertAsset(
            makeAsset(hash: "aaa", place: "Sinaia"),
            subjects: [(label: "dog", confidence: 0.9)],
            collections: ["Winter"]
        )
        let id = try XCTUnwrap(inserted.id)

        let fetched = try XCTUnwrap(try catalog.asset(contentHash: "aaa"))
        XCTAssertEqual(fetched.id, id)
        XCTAssertEqual(fetched, inserted)
        XCTAssertEqual(fetched.originalName, "P1000001.RW2")
        XCTAssertEqual(fetched.captureDate, utcDate(2026, 12, 15))
        XCTAssertEqual(try catalog.asset(id: id), fetched)
        XCTAssertNil(try catalog.asset(contentHash: "missing"))
        XCTAssertEqual(try catalog.subjects(assetID: id), ["dog"])
        XCTAssertEqual(try catalog.collections(assetID: id), ["Winter"])
    }

    func testDuplicateHashIsRejected() throws {
        let catalog = try Catalog.inMemory()
        _ = try catalog.insertAsset(makeAsset(hash: "aaa"), subjects: [], collections: [])
        var second = makeAsset(hash: "aaa", name: "P1000002.RW2")
        second.remoteID = "another-remote-id"
        XCTAssertThrowsError(try catalog.insertAsset(second, subjects: [], collections: []))
        XCTAssertEqual(try catalog.search(SearchQuery()).count, 1)
    }

    func testCollectionsAreIdempotentAndCounted() throws {
        let catalog = try Catalog.inMemory()
        let a = try catalog.insertAsset(makeAsset(hash: "a", date: utcDate(2026, 12, 1)), subjects: [], collections: [])
        let b = try catalog.insertAsset(makeAsset(hash: "b", date: utcDate(2026, 12, 9)), subjects: [], collections: [])
        let c = try catalog.insertAsset(makeAsset(hash: "c", date: utcDate(2025, 6, 1)), subjects: [], collections: ["Old"])

        try catalog.addAssets([a.id!], toCollection: "Iceland")
        try catalog.addAssets([a.id!], toCollection: "Iceland")
        var collections = try catalog.collections()
        XCTAssertEqual(collections.first?.name, "Iceland")
        XCTAssertEqual(collections.first?.count, 1)

        try catalog.addAssets([a.id!, b.id!], toCollection: "Iceland")
        collections = try catalog.collections()
        XCTAssertEqual(collections.map(\.name), ["Iceland", "Old"])  // sorted by lastDate DESC
        let iceland = collections[0]
        XCTAssertEqual(iceland.count, 2)
        XCTAssertEqual(iceland.firstDate, utcDate(2026, 12, 1))
        XCTAssertEqual(iceland.lastDate, utcDate(2026, 12, 9))
        XCTAssertEqual(iceland.coverAssetIDs, [b.id!, a.id!])
        XCTAssertEqual(collections[1].count, 1)
        XCTAssertEqual(collections[1].coverAssetIDs, [c.id!])

        // The same name in another case reuses the collection.
        try catalog.addAssets([c.id!], toCollection: "iceland")
        XCTAssertEqual(try catalog.collections().count, 2)
        XCTAssertEqual(try catalog.collections(assetID: c.id!), ["Iceland", "Old"])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.collection("Iceland")])).count, 3)
    }

    func testRemoveAssetsFromACollection() throws {
        let catalog = try Catalog.inMemory()
        let a = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: ["Trip"])
        let b = try catalog.insertAsset(makeAsset(hash: "b"), subjects: [], collections: ["Trip", "Old"])

        try catalog.removeAssets([a.id!], fromCollection: "trip", deletingIfEmpty: true)
        XCTAssertEqual(try catalog.collections(assetID: a.id!), [])
        XCTAssertEqual(try catalog.collections(assetID: b.id!), ["Old", "Trip"])
        // The search index follows, and the photo stays in the library.
        XCTAssertEqual(try catalog.search(SearchQuery(text: "trip")).map(\.contentHash), ["b"])
        XCTAssertEqual(try catalog.search(SearchQuery()).count, 2)

        // An empty collection stays, unless the call undoes the add that made it.
        try catalog.removeAssets([b.id!], fromCollection: "Old")
        XCTAssertEqual(Set(try catalog.collections().map(\.name)), ["Old", "Trip"])
        try catalog.removeAssets([b.id!], fromCollection: "Trip", deletingIfEmpty: true)
        XCTAssertEqual(try catalog.collections().map(\.name), ["Old"])
        // No collection with this name: nothing happens.
        try catalog.removeAssets([b.id!], fromCollection: "Nowhere", deletingIfEmpty: true)
    }

    func testRenamePerson() throws {
        let catalog = try Catalog.inMemory()
        let a = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: [])
        let personID = try catalog.insertPerson(name: nil, assetIDs: [a.id!])

        XCTAssertEqual(try catalog.people().map(\.name), [nil])
        XCTAssertTrue(try catalog.search(SearchQuery(text: "nora")).isEmpty)

        try catalog.renamePerson(id: personID, name: "Nora")
        let people = try catalog.people()
        XCTAssertEqual(people, [PersonSummary(id: personID, name: "Nora", count: 1, coverAssetID: a.id!)])
        XCTAssertEqual(try catalog.people(assetID: a.id!).map(\.name), ["Nora"])
        // The search index follows the new name.
        XCTAssertEqual(try catalog.search(SearchQuery(text: "no")).map(\.id), [a.id!])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.person(personID)])).map(\.id), [a.id!])

        XCTAssertThrowsError(try catalog.renamePerson(id: 9_999, name: "Nobody"))
    }

    func testSnapshotOpensAsDatabase() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let catalog = try Catalog(path: dir.appendingPathComponent("catalog.sqlite"))
        for i in 0..<3 {
            _ = try catalog.insertAsset(makeAsset(hash: "h\(i)"), subjects: [(label: "dog", confidence: 0.8)], collections: ["C"])
        }
        // Check the writer connection and a reader connection: both must be durable.
        func pragmas(_ db: Database) throws -> [String] {
            [
                try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? "",
                try String.fetchOne(db, sql: "PRAGMA synchronous") ?? "",
                try String.fetchOne(db, sql: "PRAGMA fullfsync") ?? "",
            ]
        }
        let expected = ["wal", "2", "1"]  // WAL, synchronous=FULL, fullfsync=ON
        XCTAssertEqual(try catalog.database.write { try pragmas($0) }, expected, "writer")
        XCTAssertEqual(try catalog.database.read { try pragmas($0) }, expected, "reader")

        let snapshotURL = dir.appendingPathComponent("snapshot.sqlite")
        try catalog.snapshot(to: snapshotURL)

        let snapshot = try Catalog.openReadOnly(path: snapshotURL)
        XCTAssertEqual(try snapshot.search(SearchQuery()).count, 3)
        XCTAssertEqual(try snapshot.search(SearchQuery(text: "do")).count, 3)
        XCTAssertThrowsError(try snapshot.insertAsset(makeAsset(hash: "new"), subjects: [], collections: []))
    }

    func testReadOnlyCatalogSeesLiveWrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }

        let path = dir.appendingPathComponent("catalog.sqlite")
        let writer = try Catalog(path: path)
        let reader = try Catalog.openReadOnly(path: path)
        XCTAssertTrue(try reader.search(SearchQuery()).isEmpty)
        _ = try writer.insertAsset(makeAsset(hash: "a"), subjects: [], collections: [])
        XCTAssertEqual(try reader.search(SearchQuery()).count, 1)
    }

    func testCardFileUpsertKeepsFirstSeen() throws {
        let catalog = try Catalog.inMemory()
        XCTAssertNil(try catalog.cardFile(cameraSerial: "S1", quickKey: "k1"))
        let first = try catalog.upsertCardFile(CardFile(
            cameraSerial: "S1", quickKey: "k1", relativePath: "DCIM/100_PANA/P1000001.RW2",
            firstSeenAt: utcDate(2026, 12, 1)))
        XCTAssertNotNil(first.id)

        let asset = try catalog.insertAsset(makeAsset(hash: "h"), subjects: [], collections: [])
        var changed = first
        changed.id = nil
        changed.contentHash = "h"
        changed.assetID = asset.id
        changed.firstSeenAt = utcDate(2026, 12, 20)
        let second = try catalog.upsertCardFile(changed)
        XCTAssertEqual(second.id, first.id)
        XCTAssertEqual(second.firstSeenAt, utcDate(2026, 12, 1))
        XCTAssertEqual(second.assetID, asset.id)
        XCTAssertEqual(try catalog.cardFile(cameraSerial: "S1", quickKey: "k1"), second)
    }
}
