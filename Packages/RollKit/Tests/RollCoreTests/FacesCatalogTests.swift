import CoreGraphics
import Foundation
import GRDB
@testable import RollCore
import XCTest

final class FacesCatalogTests: XCTestCase {
    func testM1CatalogMigratesToFaces() throws {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue, upTo: "v1")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO person (name, createdAt) VALUES ('Nora', ?)", arguments: [Date()])
        }
        try Migrations.migrator.migrate(queue)
        try queue.read { db in
            XCTAssertTrue(try db.tableExists("face"))
            XCTAssertEqual(try Bool.fetchOne(db, sql: "SELECT hidden FROM person"), false)
            XCTAssertNil(try Int64.fetchOne(db, sql: "SELECT coverFaceID FROM person"))
            XCTAssertTrue(try db.columns(in: "asset").contains { $0.name == "facesScannedAt" })
        }
    }

    func testEmbeddingIsStoredAsLittleEndianFloat32() {
        let vector: [Float] = [1, -0.5, 0.25, .leastNonzeroMagnitude]
        let data = Catalog.encode(vector)
        XCTAssertEqual(data.count, 16)
        XCTAssertEqual(Array(data.prefix(4)), [0x00, 0x00, 0x80, 0x3F])
        XCTAssertEqual(Catalog.decode(data), vector)
    }

    func testFacesKeepAssetPeopleInSyncAndDeleteCascades() throws {
        let catalog = try Catalog.inMemory()
        let assets = try (0..<3).map { try catalog.insertAsset(makeAsset(hash: "h\($0)"), subjects: [], collections: []).id! }
        let box = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        let first = try catalog.saveFaces(
            assetID: assets[0], faces: [NewFace(rect: box, quality: 0.2, embedding: [1, 0], personID: nil)], scannedAt: Date())
        let person = try XCTUnwrap(first.first?.personID)
        try catalog.saveFaces(
            assetID: assets[1], faces: [NewFace(rect: box, quality: 0.9, embedding: [1, 0], personID: person)], scannedAt: Date())
        try catalog.saveFaces(
            assetID: assets[2], faces: [NewFace(rect: box, quality: 0.5, embedding: [1, 0], personID: person)], scannedAt: Date())

        let listed = try XCTUnwrap(try catalog.people().first)
        XCTAssertEqual(listed.count, 3)
        // The cover is the best face, and the cover asset is its photo.
        let best = try XCTUnwrap(try catalog.faces(assetID: assets[1]).first)
        XCTAssertEqual(listed.coverFaceID, best.id)
        XCTAssertEqual(listed.coverAssetID, assets[1])
        XCTAssertEqual(best.rect, box)
        XCTAssertEqual(try catalog.faceScanCounts().done, 3)

        // A re-scan that finds nobody removes the asset from the person.
        try catalog.saveFaces(assetID: assets[2], faces: [], scannedAt: Date())
        XCTAssertEqual(try catalog.people(assetID: assets[2]).count, 0)
        XCTAssertEqual(try catalog.faces(personID: person).count, 2)
        // Under 3 faces: not listed any more.
        XCTAssertTrue(try catalog.people().isEmpty)

        // Deleting an asset deletes its faces and clears a cover that pointed at them.
        try catalog.database.write { db in try db.execute(sql: "DELETE FROM asset WHERE id = ?", arguments: [assets[1]]) }
        XCTAssertEqual(try catalog.faces(personID: person).count, 1)
        XCTAssertNil(try catalog.database.read { db in
            try Int64.fetchOne(db, sql: "SELECT coverFaceID FROM person WHERE id = ?", arguments: [person])
        })
    }

    /// A person whose photos are all in Recently Deleted is not listed in People (no "0 photos" without a cover),
    /// and comes back when one photo is restored.
    func testPersonWithOnlyDeletedPhotosIsNotListed() throws {
        let catalog = try Catalog.inMemory()
        let assets = try (0..<3).map { try catalog.insertAsset(makeAsset(hash: "d\($0)"), subjects: [], collections: []).id! }
        let box = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        var person: Int64?
        for asset in assets {
            let saved = try catalog.saveFaces(
                assetID: asset, faces: [NewFace(rect: box, quality: 0.5, embedding: [1, 0], personID: person)],
                scannedAt: Date())
            person = saved.first?.personID
        }
        XCTAssertEqual(try catalog.people().map(\.count), [3])
        try catalog.database.write { db in try db.execute(sql: "UPDATE asset SET deletedAt = ?", arguments: [Date()]) }
        XCTAssertEqual(try catalog.people().count, 0, "a person with no photo outside Recently Deleted is not listed")
        XCTAssertEqual(try catalog.people(assetID: assets[0]).count, 1, "the photo view of a deleted item still shows its people")
        try catalog.database.write { db in
            try db.execute(sql: "UPDATE asset SET deletedAt = NULL WHERE id = ?", arguments: [assets[2]])
        }
        XCTAssertEqual(try catalog.people().map(\.count), [1])
    }

    func testHiddenPeopleAreListedApart() throws {
        let catalog = try Catalog.inMemory()
        let assets = try (0..<3).map { try catalog.insertAsset(makeAsset(hash: "x\($0)"), subjects: [], collections: []).id! }
        let box = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)
        var person: Int64?
        for asset in assets {
            person = try catalog.saveFaces(
                assetID: asset, faces: [NewFace(rect: box, quality: 0.5, embedding: [1, 0], personID: person)],
                scannedAt: Date()).first?.personID
        }
        let id = try XCTUnwrap(person)
        XCTAssertTrue(try catalog.hiddenPeople().isEmpty)
        try catalog.setPersonHidden(id: id, hidden: true)
        XCTAssertTrue(try catalog.people().isEmpty)
        XCTAssertEqual(try catalog.hiddenPeople().map(\.id), [id])
        XCTAssertEqual(try catalog.hiddenPeople().first?.count, 3)
        try catalog.setPersonHidden(id: id, hidden: false)
        XCTAssertTrue(try catalog.hiddenPeople().isEmpty)
        XCTAssertEqual(try catalog.people().map(\.id), [id])
    }

    func testRenameWithoutAMatchingNameOnlyRenames() throws {
        let catalog = try Catalog.inMemory()
        let a = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: [])
        let nora = try catalog.insertPerson(name: "Nora", assetIDs: [a.id!])
        let other = try catalog.insertPerson(name: nil, assetIDs: [a.id!])
        XCTAssertEqual(try catalog.renameOrMergePerson(id: other, name: "Maya"), other)
        XCTAssertEqual(Set(try catalog.people().compactMap(\.name)), ["Nora", "Maya"])
        // People made before face recognition merge too, photos included.
        XCTAssertEqual(try catalog.renameOrMergePerson(id: other, name: "NORA"), nora)
        XCTAssertEqual(try catalog.people().map(\.id), [nora])
        XCTAssertThrowsError(try catalog.renameOrMergePerson(id: 999, name: "x"))
    }
}

// MARK: - Fix round 1

final class FacesCatalogFixTests: XCTestCase {
    private let box = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4)

    func testMergeGivesTheTargetsPhotosTheNewName() throws {
        let catalog = try Catalog.inMemory()
        let x = try catalog.insertAsset(makeAsset(hash: "x"), subjects: [], collections: []).id!
        let y = try catalog.insertAsset(makeAsset(hash: "y"), subjects: [], collections: []).id!
        let target = try XCTUnwrap(try catalog.saveFaces(
            assetID: x, faces: [NewFace(rect: box, quality: 0.5, embedding: [1, 0], personID: nil)], scannedAt: Date())
            .first?.personID)
        let source = try XCTUnwrap(try catalog.saveFaces(
            assetID: y, faces: [NewFace(rect: box, quality: 0.5, embedding: [1, 0], personID: nil)], scannedAt: Date())
            .first?.personID)
        try catalog.renameOrMergePerson(id: source, name: "Nora")
        try catalog.mergePeople([source], into: target)
        // The target took the name; both photos are found by it, the target's own photo too.
        XCTAssertEqual(Set(try catalog.search(SearchQuery(text: "nora")).compactMap(\.id)), [x, y])
    }

    func testHiddenPersonIsNotASearchSuggestion() throws {
        let catalog = try Catalog.inMemory()
        let a = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: [])
        let bea = try catalog.insertPerson(name: "Bea", assetIDs: [a.id!])
        XCTAssertTrue(try catalog.suggestions(prefix: "be", excluding: [], limitPerKind: 5).contains { $0.token == .person(bea) })
        try catalog.setPersonHidden(id: bea, hidden: true)
        XCTAssertFalse(try catalog.suggestions(prefix: "be", excluding: [], limitPerKind: 5).contains { $0.token == .person(bea) })
        XCTAssertFalse(try catalog.suggestions(prefix: "", excluding: [], limitPerKind: 5).contains { $0.token == .person(bea) })
    }

    func testFaceThatStartsNobodyIsSavedWithoutAPerson() throws {
        let catalog = try Catalog.inMemory()
        let a = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: []).id!
        let saved = try catalog.saveFaces(
            assetID: a, faces: [NewFace(rect: box, quality: 0.1, embedding: [1, 0], personID: nil, startsPerson: false)],
            scannedAt: Date())
        XCTAssertNil(saved.first?.personID)
        XCTAssertEqual(try catalog.faceCount(), 1)
        XCTAssertEqual(try catalog.database.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM person") }, 0)
        XCTAssertTrue(try catalog.people(assetID: a).isEmpty)
    }

    func testScanListCanSkipPhotos() throws {
        let catalog = try Catalog.inMemory()
        let a = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: []).id!
        let b = try catalog.insertAsset(makeAsset(hash: "b"), subjects: [], collections: []).id!
        XCTAssertEqual(try catalog.assetsNeedingFaceScan(limit: 10, excluding: [a]).compactMap(\.id), [b])
    }

    func testFaceScanSkipsPhotosInRecentlyDeleted() throws {
        let catalog = try Catalog.inMemory()
        let a = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: []).id!
        let b = try catalog.insertAsset(makeAsset(hash: "b"), subjects: [], collections: []).id!
        try markDeleted(catalog, b)
        XCTAssertEqual(try catalog.assetsNeedingFaceScan(limit: 10).compactMap(\.id), [a])
        let counts = try catalog.faceScanCounts()
        XCTAssertEqual(counts.total, 1)
        XCTAssertEqual(counts.done, 0)
    }

    func testPeopleAndFacetsLeaveOutDeletedPhotosAndHiddenPeople() throws {
        let catalog = try Catalog.inMemory()
        let assets = try (0..<3).map {
            try catalog.insertAsset(
                makeAsset(hash: "h\($0)", date: utcDate(2026, 12, 10 + $0)), subjects: [], collections: []).id!
        }
        // Nora's best face is on the photo that goes to Recently Deleted.
        let first = try catalog.saveFaces(
            assetID: assets[0], faces: [NewFace(rect: box, quality: 0.2, embedding: [1, 0], personID: nil)], scannedAt: Date())
        let nora = try XCTUnwrap(first.first?.personID)
        try catalog.saveFaces(
            assetID: assets[1], faces: [NewFace(rect: box, quality: 0.5, embedding: [1, 0], personID: nora)], scannedAt: Date())
        try catalog.saveFaces(
            assetID: assets[2], faces: [NewFace(rect: box, quality: 0.9, embedding: [1, 0], personID: nora)], scannedAt: Date())
        XCTAssertEqual(try catalog.renameOrMergePerson(id: nora, name: "Nora"), nora)
        let bea = try catalog.insertPerson(name: "Bea", assetIDs: [assets[0]])
        try catalog.setPersonHidden(id: bea, hidden: true)
        try markDeleted(catalog, assets[2])

        let people = try catalog.people()
        XCTAssertEqual(people.map(\.id), [nora], "hidden people are left out")
        XCTAssertEqual(people.first?.count, 2, "photos in Recently Deleted are not counted")
        XCTAssertNil(people.first?.coverFaceID, "a cover face on a deleted photo is not shown")
        XCTAssertEqual(people.first?.coverAssetID, assets[1], "the cover is the newest photo that is not deleted")

        let facets = try catalog.suggestions(prefix: "", excluding: [], limitPerKind: 5).filter { $0.kind == .person }
        XCTAssertEqual(facets.map(\.token), [.person(nora)])
        XCTAssertEqual(facets.first?.count, 2)
    }

    private func markDeleted(_ catalog: Catalog, _ assetID: Int64) throws {
        try catalog.database.write { db in
            try db.execute(sql: "UPDATE asset SET deletedAt = ? WHERE id = ?", arguments: [Date(), assetID])
        }
    }
}
