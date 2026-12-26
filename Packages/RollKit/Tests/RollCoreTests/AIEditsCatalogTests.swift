import CoreGraphics
import Foundation
import GRDB
@testable import RollCore
import XCTest

final class AIEditsCatalogTests: XCTestCase {
    /// An AI edit as the engine adds it: only the facts of its own file.
    @discardableResult
    private func addEdit(_ catalog: Catalog, of source: Int64, hash: String, prompt: String = "Remove the car") throws -> Asset {
        try catalog.insertAIEdit(
            Asset(
                contentHash: hash, originalName: "P1000001 AI.jpg", kind: .photo, captureDate: Date(timeIntervalSince1970: 0),
                byteSize: 10, pixelWidth: 300, pixelHeight: 200, remoteID: "r" + hash, localPath: "/x/\(hash).jpg",
                localVerified: true, importedAt: utcDate(2026, 12, 24), aiPrompt: prompt),
            of: source, subjects: [("dog", 0.5), ("dog", 0.9)])
    }

    private func photo(_ catalog: Catalog, _ hash: String, _ date: Date, collections: [String] = []) throws -> Int64 {
        try catalog.insertAsset(makeAsset(hash: hash, date: date, place: "Sinaia"), subjects: [], collections: collections).id!
    }

    private func face(_ person: Int64?, _ quality: Float = 0.5) -> NewFace {
        NewFace(rect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), quality: quality, embedding: [1, 0], personID: person)
    }

    // MARK: The new row

    func testAIEditHasTheFactsOfItsOriginalAndIsHeld() throws {
        let catalog = try Catalog.inMemory()
        // A date that has no exact number of milliseconds.
        let date = Date(timeIntervalSince1970: 1_797_750_720.123_456)
        let original = try photo(catalog, "a", date)
        let edit = try addEdit(catalog, of: original, hash: "e1")

        let source = try XCTUnwrap(try catalog.asset(id: original))
        XCTAssertEqual(edit.captureDate, source.captureDate)
        XCTAssertEqual(edit.timeZoneOffsetSeconds, source.timeZoneOffsetSeconds)
        XCTAssertEqual(edit.cameraModel, source.cameraModel)
        XCTAssertEqual(edit.lensModel, source.lensModel)
        XCTAssertEqual(edit.place, "Sinaia")
        XCTAssertEqual(edit.pixelWidth, 300)
        XCTAssertEqual(edit.aiSourceID, original)
        XCTAssertEqual(edit.aiPrompt, "Remove the car")
        XCTAssertTrue(edit.aiHeld)
        XCTAssertTrue(edit.isAIEdit)
        XCTAssertFalse(source.isAIEdit)
        // The search finds it by what is on it.
        XCTAssertEqual(try catalog.search(SearchQuery(text: "dog")).map(\.id), [edit.id])
        XCTAssertEqual(try catalog.subjects(assetID: edit.id!), ["dog"])
    }

    func testAnEditOfAnEditBelongsToTheFirstOriginal() throws {
        let catalog = try Catalog.inMemory()
        let original = try photo(catalog, "a", utcDate(2026, 12, 1))
        let first = try addEdit(catalog, of: original, hash: "e1")
        let second = try addEdit(catalog, of: first.id!, hash: "e2")
        XCTAssertEqual(second.aiSourceID, original)
        XCTAssertEqual(try catalog.original(of: second.id!).id, original)
        XCTAssertEqual(try catalog.nextAIEditNumber(originalID: original), 3)
    }

    // MARK: Order

    func testAIEditsStandDirectlyAfterTheirOriginalInBothOrders() throws {
        let catalog = try Catalog.inMemory()
        let burst = utcDate(2026, 12, 10)
        let old = try photo(catalog, "old", utcDate(2026, 12, 1), collections: ["Trip"])
        // Two photos of the same moment: the edits must not mix.
        let one = try photo(catalog, "one", burst, collections: ["Trip"])
        let two = try photo(catalog, "two", burst, collections: ["Trip"])
        let new = try photo(catalog, "new", utcDate(2026, 12, 20))
        let oneA = try addEdit(catalog, of: one, hash: "1a").id!
        let twoA = try addEdit(catalog, of: two, hash: "2a").id!
        let oneB = try addEdit(catalog, of: oneA, hash: "1b").id!

        XCTAssertEqual(try catalog.search(SearchQuery()).map(\.id), [new, two, twoA, one, oneA, oneB, old])
        XCTAssertEqual(
            try catalog.search(SearchQuery(), order: .oldestFirst).map(\.id), [old, one, oneA, oneB, two, twoA, new])

        // The cover of an album is the photo, not its edit.
        try catalog.addAssets([oneA, twoA], toCollection: "Trip")
        XCTAssertEqual(try catalog.collections().first?.coverAssetIDs, [two, twoA, one, oneA])

        // Recently Deleted, moved there together.
        try catalog.database.write { db in
            try db.execute(sql: "UPDATE asset SET deletedAt = ? WHERE id IN (?, ?, ?)", arguments: [Date(), one, oneA, oneB])
        }
        XCTAssertEqual(try catalog.recentlyDeleted().map(\.id), [one, oneA, oneB])
    }

    func testFamily() throws {
        let catalog = try Catalog.inMemory()
        let original = try photo(catalog, "a", utcDate(2026, 12, 1))
        let alone = try photo(catalog, "b", utcDate(2026, 12, 1))
        let first = try addEdit(catalog, of: original, hash: "e1").id!
        let second = try addEdit(catalog, of: original, hash: "e2").id!
        let third = try addEdit(catalog, of: second, hash: "e3").id!

        for id in [original, first, third] {
            XCTAssertEqual(try catalog.family(of: id).map(\.id), [original, first, second, third])
        }
        XCTAssertEqual(try catalog.family(of: alone).map(\.id), [alone])
        XCTAssertThrowsError(try catalog.family(of: 999))

        func delete(_ id: Int64) throws {
            try catalog.database.write { try $0.execute(sql: "UPDATE asset SET deletedAt = ? WHERE id = ?", arguments: [Date(), id]) }
        }
        try delete(second)
        XCTAssertEqual(try catalog.family(of: first).map(\.id), [original, first, third])
        // Without its original, the edits are still a family.
        try delete(original)
        XCTAssertEqual(try catalog.family(of: first).map(\.id), [first, third])
        // A name never comes back.
        XCTAssertEqual(try catalog.nextAIEditNumber(originalID: original), 4)
    }

    // MARK: Hold

    func testReleaseLeavesDeletedOnesHeld() throws {
        let catalog = try Catalog.inMemory()
        let original = try photo(catalog, "a", utcDate(2026, 12, 1))
        let ids = try (1...3).map { try addEdit(catalog, of: original, hash: "e\($0)").id! }
        try catalog.database.write { try $0.execute(sql: "UPDATE asset SET deletedAt = ? WHERE id = ?", arguments: [Date(), ids[2]]) }

        XCTAssertEqual(try catalog.releaseAIEdits(ids: nil, madeBefore: utcDate(2026, 12, 23)), [])
        XCTAssertEqual(try catalog.releaseAIEdits(ids: [ids[0], ids[2], original]), [ids[0]])
        XCTAssertEqual(try catalog.releaseAIEdits(ids: nil), [ids[1]])
        XCTAssertEqual(try ids.map { try XCTUnwrap(try catalog.asset(id: $0)).aiHeld }, [false, false, true])
    }

    // MARK: People

    func testAIEditHasThePeopleOfItsOriginalAndNoFaces() throws {
        let catalog = try Catalog.inMemory()
        let original = try photo(catalog, "a", utcDate(2026, 12, 1))
        let others = try [photo(catalog, "b", utcDate(2026, 12, 2)), photo(catalog, "c", utcDate(2026, 12, 3))]
        let nora = try XCTUnwrap(try catalog.saveFaces(assetID: original, faces: [face(nil)], scannedAt: Date()).first?.personID)
        for id in others { try catalog.saveFaces(assetID: id, faces: [face(nora)], scannedAt: Date()) }
        try catalog.renamePerson(id: nora, name: "Nora")

        let edit = try addEdit(catalog, of: original, hash: "e1").id!
        XCTAssertEqual(try catalog.people(assetID: edit).map(\.name), ["Nora"])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.person(nora)], text: "nora")).count, 4)
        XCTAssertTrue(try catalog.faces(assetID: edit).isEmpty)

        // The scan never asks for it, and does not wait for it.
        XCTAssertTrue(try catalog.assetsNeedingFaceScan(limit: 10).isEmpty)
        let counts = try catalog.faceScanCounts()
        XCTAssertEqual(counts.done, 3)
        XCTAssertEqual(counts.total, 3)
    }

    func testPeopleOfTheEditFollowTheOriginal() throws {
        let catalog = try Catalog.inMemory()
        let original = try photo(catalog, "a", utcDate(2026, 12, 1))
        let other = try photo(catalog, "b", utcDate(2026, 12, 2))
        // Made before the original was scanned.
        let edit = try addEdit(catalog, of: original, hash: "e1").id!
        XCTAssertTrue(try catalog.people(assetID: edit).isEmpty)

        let found = try catalog.saveFaces(assetID: original, faces: [face(nil), face(nil)], scannedAt: Date())
        let nora = found[0].personID!, ion = found[1].personID!
        try catalog.renamePerson(id: nora, name: "Nora")
        try catalog.renamePerson(id: ion, name: "Ion")
        XCTAssertEqual(Set(try people(catalog, edit)), [nora, ion])

        // A merge moves the edit too, and its search text.
        let maria = try XCTUnwrap(try catalog.saveFaces(assetID: other, faces: [face(nil), face(ion)], scannedAt: Date()).first?.personID)
        try catalog.renamePerson(id: maria, name: "Maria")
        try catalog.mergePeople([nora], into: maria)
        XCTAssertEqual(Set(try people(catalog, edit)), [maria, ion])
        XCTAssertEqual(try catalog.search(SearchQuery(text: "maria")).map(\.id), [other, original, edit])
        XCTAssertTrue(try catalog.search(SearchQuery(text: "nora")).isEmpty)

        // A new scan that finds one person fewer.
        try catalog.saveFaces(assetID: original, faces: [face(maria)], scannedAt: Date())
        XCTAssertEqual(try people(catalog, edit), [maria])
    }

    private func people(_ catalog: Catalog, _ asset: Int64) throws -> [Int64] {
        try catalog.database.read { db in
            try Int64.fetchAll(db, sql: "SELECT personID FROM assetPerson WHERE assetID = ? ORDER BY personID", arguments: [asset])
        }
    }

    func testPurgeOfTheOriginalKeepsItsEditsAndTheirPeople() throws {
        let catalog = try Catalog.inMemory()
        let original = try photo(catalog, "a", utcDate(2026, 12, 1))
        let found = try catalog.saveFaces(assetID: original, faces: [face(nil), face(nil)], scannedAt: Date())
        let nora = found[0].personID!, unnamed = found[1].personID!
        try catalog.renamePerson(id: nora, name: "Nora")
        let edit = try addEdit(catalog, of: original, hash: "e1").id!

        try catalog.database.write { db in
            try db.execute(sql: "UPDATE asset SET deletedAt = ?, purgedAt = ? WHERE id = ?", arguments: [Date(), Date(), original])
        }
        try catalog.clearPurgedAsset(assetID: original)

        let kept = try XCTUnwrap(try catalog.asset(id: edit))
        // The row of the original is a tombstone, and the edit still points at it: a new edit gets the next name.
        XCTAssertEqual(kept.aiSourceID, original)
        XCTAssertEqual(try catalog.family(of: edit).map(\.id), [edit])
        XCTAssertEqual(try people(catalog, edit), [nora])
        XCTAssertEqual(try catalog.search(SearchQuery(text: "nora")).map(\.id), [edit])
        // Nobody is left in People without a name and without a face.
        XCTAssertEqual(try catalog.people().map(\.id), [nora])
        XCTAssertNil(try catalog.database.read { try Int64.fetchOne($0, sql: "SELECT id FROM person WHERE id = ?", arguments: [unnamed]) })

        // An edit of the edit: the facts come from the tombstone, the people from the edit.
        let next = try addEdit(catalog, of: edit, hash: "e2")
        XCTAssertEqual(next.aiSourceID, original)
        XCTAssertEqual(next.captureDate, kept.captureDate)
        XCTAssertEqual(try people(catalog, next.id!), [nora])
        // A rename still reaches both.
        try catalog.renameOrMergePerson(id: nora, name: "Anna")
        XCTAssertEqual(try catalog.search(SearchQuery(text: "anna")).map(\.id), [edit, next.id])
    }

    // MARK: Favourites

    func testFavouritesAreASearch() throws {
        let catalog = try Catalog.inMemory()
        let ids = try (1...4).map { try photo(catalog, "f\($0)", utcDate(2026, 12, $0), collections: ["Farm"]) }
        XCTAssertTrue(try catalog.suggestions(prefix: "fav", excluding: [], limitPerKind: 5).isEmpty)

        XCTAssertEqual(try catalog.setFavourite(ids: [ids[0], ids[2], ids[2], 99], isFavourite: true), [ids[0], ids[2]])
        // Nothing changes the second time.
        XCTAssertEqual(try catalog.setFavourite(ids: [ids[0]], isFavourite: true), [])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.favourites])).map(\.id), [ids[2], ids[0]])
        XCTAssertEqual(try catalog.asset(id: ids[0])?.isFavourite, true)

        for typed in ["fav", "Favourites", "favorites", "FAVO"] {
            let found = try catalog.suggestions(prefix: typed, excluding: [], limitPerKind: 5)
            XCTAssertEqual(found.map(\.token), [.favourites], typed)
            XCTAssertEqual(found.first?.label, "Favourites")
            XCTAssertEqual(found.first?.count, 2)
        }
        // With another word, only the favourites of that search count; the word itself is not offered again.
        XCTAssertEqual(
            try catalog.suggestions(prefix: "fa", excluding: [], limitPerKind: 5, within: [.month(year: 2026, month: 12)]).map(\.token),
            [.collection("Farm"), .favourites])
        XCTAssertTrue(
            try catalog.suggestions(prefix: "fav", excluding: [.favourites], limitPerKind: 5, within: [.favourites]).isEmpty)

        XCTAssertEqual(try catalog.setFavourite(ids: ids, isFavourite: false), [ids[0], ids[2]])
        XCTAssertTrue(try catalog.search(SearchQuery(tokens: [.favourites])).isEmpty)
    }
}
