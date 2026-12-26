import Foundation
import GRDB
@testable import RollCore
import XCTest

/// Similar photos as one group: which photos belong together, which one is on top, and what the user did by hand.
final class GroupTests: XCTestCase {
    private var catalog: Catalog!
    private let start = Date(timeIntervalSince1970: 1_797_000_000)

    override func setUpWithError() throws { catalog = try Catalog.inMemory() }

    /// A photo `seconds` after the first one.
    @discardableResult
    private func add(
        _ seconds: Double, name: String? = nil, camera: String? = "DC-S5M2X", serial: String? = nil, kind: MediaKind = .photo
    ) throws -> Int64 {
        let count = try catalog.database.read { try Asset.fetchCount($0) }
        var asset = makeAsset(
            hash: "h\(count)", name: name ?? "P\(1_000 + count).RW2", kind: kind, date: start.addingTimeInterval(seconds), camera: camera)
        asset.cameraSerial = serial
        return try XCTUnwrap(catalog.insertAsset(asset, subjects: [], collections: []).id)
    }

    /// What the scan does with a photo that is alike with those in `alike`.
    private func scan(_ id: Int64, sharpness: Double = 1, alike: [Int64] = []) throws {
        try catalog.saveLikeness(assetID: id, sharpness: sharpness, alike: alike, scannedAt: start)
    }

    private func groups() throws -> [[Int64]] {
        try Dictionary(grouping: catalog.groups().values, by: \.id).values.map { $0[0].members }.sorted { $0[0] < $1[0] }
    }

    private func setFavourite(_ ids: Int64...) throws { try catalog.setFavourite(ids: ids, isFavourite: true) }

    private func setDeleted(_ id: Int64, _ date: Date?) throws {
        try catalog.database.write { try $0.execute(sql: "UPDATE asset SET deletedAt = ? WHERE id = ?", arguments: [date, id]) }
    }

    // MARK: Which photos

    func testAChainOfPhotosIsOneGroup() throws {
        let ids = try [0, 8, 16, 24].map { try add($0) }
        try scan(ids[0])
        XCTAssertEqual(try groups(), [], "one photo alone is none")
        try scan(ids[1], alike: [ids[0]])
        try scan(ids[2], alike: [ids[1]])
        try scan(ids[3])
        XCTAssertEqual(try groups(), [[ids[2], ids[1], ids[0]]], "newest first, as in the library")
        let group = try XCTUnwrap(catalog.groups()[ids[0]])
        for id in ids.prefix(3) {
            XCTAssertEqual(try catalog.groups()[id], group)
            XCTAssertEqual(try catalog.group(of: id), group)
        }
        XCTAssertNil(try catalog.groups()[ids[3]])
        XCTAssertNil(try catalog.group(of: ids[3]))
    }

    func testAPhotoBetweenTwoGroupsJoinsThem() throws {
        let ids = try [0, 2, 9, 11].map { try add($0) }
        try scan(ids[0])
        try scan(ids[1], alike: [ids[0]])
        try scan(ids[2])
        try scan(ids[3], alike: [ids[2]])
        XCTAssertEqual(try groups().count, 2)
        let late = try add(5)
        try scan(late, alike: [ids[1], ids[2]])
        XCTAssertEqual(try groups(), [[ids[3], ids[2], late, ids[1], ids[0]]])
    }

    /// The photos that the scan compares: the one before and the one after, at most ten seconds away.
    func testTheNeighboursOfAPhoto() throws {
        let first = try add(0), second = try add(10), third = try add(20.5)
        func neighbours(_ id: Int64) throws -> [Int64?] {
            let found = try catalog.neighboursInTime(of: XCTUnwrap(catalog.asset(id: id)), within: 10)
            return [found.before?.id, found.after?.id]
        }
        XCTAssertEqual(try neighbours(first), [nil, nil], "the one after it waits for its own turn")
        XCTAssertEqual(try neighbours(second), [first, nil], "ten seconds are near enough")
        XCTAssertEqual(try neighbours(third), [nil, nil], "ten and a half are not")
        try scan(second)
        XCTAssertEqual(try neighbours(first), [nil, second])

        // Two photos of the same second go by their names.
        let burst = try [3, 1, 2].map { try add(100, name: "P\($0).RW2") }
        XCTAssertEqual(try neighbours(burst[0]), [burst[2], nil])
        XCTAssertEqual(try neighbours(burst[2]), [burst[1], nil])
        XCTAssertEqual(try catalog.assetsNeedingLikeness(limit: 10).suffix(3).map(\.id), [burst[1], burst[2], burst[0]])
    }

    /// The scan asks this for each photo: a look at the whole library each time takes minutes for a large one.
    func testTheNeighboursComeFromTheDatesNotFromTheWholeLibrary() throws {
        let ids = try [0, 1, 2].map { try add($0) }
        for id in ids { try scan(id) }
        let middle = try XCTUnwrap(catalog.asset(id: ids[1]))
        let asked = try statements { XCTAssertNotNil(try catalog.neighboursInTime(of: middle, within: 10).before) }
        XCTAssertEqual(asked.count, 2, "before and after")
        for sql in asked {
            let plan = try catalog.database.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)").map { $0["detail"] as String }
            }
            XCTAssertTrue(
                plan.contains("SEARCH asset USING INDEX asset_on_captureDate (captureDate>? AND captureDate<?)"),
                plan.joined(separator: "\n"))
        }
    }

    /// The questions to the photos that `body` asks, with their values.
    private func statements(_ body: () throws -> Void) throws -> [String] {
        final class Asked: @unchecked Sendable { var sql: [String] = [] }
        // @unchecked: the catalog in memory has one connection, and its calls wait for it.
        let asked = Asked()
        try catalog.database.write { db in
            db.trace { if case .statement(let statement) = $0 { asked.sql.append(statement.expandedSQL) } }
        }
        try body()
        try catalog.database.write { $0.trace(nil) }
        return asked.sql.filter { $0.contains("SELECT asset.*") }
    }

    func testOtherCamerasVideosAndDeletedPhotosAreNoNeighbours() throws {
        let photo = try add(0, serial: "A")
        try add(1, serial: "B")
        try add(1, camera: "iPhone 17")
        try add(1, serial: "A", kind: .video)
        let deleted = try add(1, serial: "A")
        try setDeleted(deleted, start)
        let last = try add(2, serial: "A")
        XCTAssertEqual(try catalog.neighboursInTime(of: XCTUnwrap(catalog.asset(id: last)), within: 10).before?.id, photo)

        // Two files that do not say their camera are not from the same one.
        try add(50, camera: nil)
        let unknown = try add(51, camera: nil)
        XCTAssertNil(try catalog.neighboursInTime(of: XCTUnwrap(catalog.asset(id: unknown)), within: 10).before)
    }

    func testVideosAIEditsAndDeletedPhotosAreNotScanned() throws {
        let photo = try add(0)
        try add(1, kind: .video)
        try setDeleted(add(2), start)
        let made = try catalog.insertAIEdit(makeAsset(hash: "ai"), of: photo, subjects: [])
        XCTAssertTrue(made.isAIEdit)
        XCTAssertEqual(try catalog.assetsNeedingLikeness(limit: 10).map(\.id), [photo])
        XCTAssertEqual(try catalog.assetsNeedingLikeness(limit: 10, excluding: [photo]), [])
        try scan(photo)
        XCTAssertEqual(try catalog.assetsNeedingLikeness(limit: 10), [])
    }

    func testDeletedPhotosAreNotInAGroup() throws {
        let ids = try [0, 1, 2].map { try add($0) }
        try scan(ids[0])
        try scan(ids[1], alike: [ids[0]])
        try scan(ids[2], alike: [ids[1]])
        try setDeleted(ids[1], start)
        XCTAssertEqual(try groups(), [[ids[2], ids[0]]])
        try setDeleted(ids[2], start)
        XCTAssertEqual(try groups(), [])
        try setDeleted(ids[1], nil)
        try setDeleted(ids[2], nil)
        XCTAssertEqual(try groups().first?.count, 3, "a photo that comes back is in its group again")
    }

    // MARK: On top

    func testTheTopPhoto() throws {
        let ids = try [0, 1, 2, 3].map { try add($0) }
        for (index, id) in ids.enumerated() {
            try scan(id, sharpness: [5, 9, 3, 4][index], alike: index == 0 ? [] : [ids[index - 1]])
        }
        func top() throws -> Int64? { try catalog.groups()[ids[0]]?.top }
        XCTAssertEqual(try top(), ids[1], "the sharpest")
        try setFavourite(ids[0], ids[2])
        XCTAssertEqual(try top(), ids[2], "the newest favourite")
        try catalog.putOnTop(assetID: ids[3])
        XCTAssertEqual(try top(), ids[3], "the one that the user chose")
        try catalog.putOnTop(assetID: ids[0])
        XCTAssertEqual(try top(), ids[0], "only one is on top")
        try setDeleted(ids[0], start)
        XCTAssertEqual(try catalog.groups()[ids[1]]?.top, ids[2], "without it, the rule from before")
        try setDeleted(ids[0], nil)
        XCTAssertEqual(try top(), ids[0])

        let alone = try add(100)
        try catalog.putOnTop(assetID: alone)
        XCTAssertNil(try catalog.groups()[alone], "a photo of no group stays alone")
    }

    // MARK: By hand

    func testWhatTheUserDidStays() throws {
        let ids = try [0, 1, 2].map { try add($0) }
        try scan(ids[0])
        try scan(ids[1], alike: [ids[0]])
        try catalog.takeOutOfGroup(ids: [ids[0]])
        XCTAssertEqual(try groups(), [])

        // A photo that comes later goes around the one that is out.
        let late = try add(0.5)
        XCTAssertNil(try catalog.neighboursInTime(of: XCTUnwrap(catalog.asset(id: late)), within: 10).before)
        try scan(late, alike: [ids[0], ids[1]])
        try scan(ids[2], alike: [ids[1]])
        XCTAssertEqual(try groups(), [[ids[2], ids[1], late]])
        XCTAssertNil(try catalog.groups()[ids[0]])

        // Two groups that the user made do not become one, also with photos that are alike.
        let left = try [100, 101].map { try add($0) }, right = try [103, 104].map { try add($0) }
        try catalog.groupPhotos(ids: left)
        try catalog.groupPhotos(ids: right)
        try (left + right).forEach { try scan($0) }
        let between = try add(102)
        try scan(between, alike: [left[1], right[0]])
        let found = try catalog.groups()
        XCTAssertEqual(found[left[0]]?.members, [between, left[1], left[0]])
        XCTAssertEqual(found[right[0]]?.members, [right[1], right[0]])
    }

    /// The photo that the user put on top is still there when its group and another one become one.
    func testTheChosenTopStaysInALargerGroup() throws {
        let ids = try [0, 2, 9, 11].map { try add($0) }
        try scan(ids[0])
        try scan(ids[1], alike: [ids[0]])
        try scan(ids[2])
        try scan(ids[3], sharpness: 9, alike: [ids[2]])
        try catalog.putOnTop(assetID: ids[2])
        try scan(add(5), alike: [ids[1], ids[2]])
        let group = try XCTUnwrap(catalog.groups()[ids[0]])
        XCTAssertEqual(group.members.count, 5)
        XCTAssertEqual(group.top, ids[2])
    }

    func testGroupByHand() throws {
        let near = try [0, 1, 2].map { try add($0) }, far = try add(90_000), video = try add(3, kind: .video)
        try scan(near[0])
        try scan(near[1], alike: [near[0]])
        try catalog.groupPhotos(ids: [far])
        try catalog.groupPhotos(ids: [far, video])
        XCTAssertNil(try catalog.groups()[far], "one photo alone, and a video")

        // The whole group of a photo comes with it: a closed one shows only its top photo.
        try catalog.groupPhotos(ids: [near[1], far, video])
        XCTAssertEqual(try groups(), [[far, near[1], near[0]]])

        // One that was out comes in again.
        try catalog.takeOutOfGroup(ids: [near[0], near[2]])
        XCTAssertEqual(try groups(), [[far, near[1]]])
        try catalog.groupPhotos(ids: [near[0], near[1]])
        XCTAssertEqual(try groups(), [[far, near[1], near[0]]])
    }

    func testARowGoesWithItsPhoto() throws {
        let ids = try [0, 1].map { try add($0) }
        try scan(ids[0])
        try scan(ids[1], alike: [ids[0]])
        try catalog.database.write { try $0.execute(sql: "DELETE FROM asset WHERE id = ?", arguments: [ids[0]]) }
        XCTAssertEqual(try catalog.groups(), [:])
        XCTAssertEqual(try catalog.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM assetLikeness") }, 1)
    }

    // MARK: Location

    func testALocationIsTrimmedAndFound() throws {
        let photo = try add(0), video = try add(1, kind: .video), other = try add(2)
        try catalog.setLocation(assetIDs: [photo, video], place: "  Trattoria da Enzo \n")
        XCTAssertEqual(try catalog.asset(id: photo)?.place, "Trattoria da Enzo")
        XCTAssertEqual(try catalog.search(SearchQuery(text: "enzo")).map(\.id), [video, photo])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.place("Trattoria da Enzo")])).count, 2)

        try catalog.setLocation(assetIDs: [photo], place: "Rome")
        XCTAssertEqual(try catalog.search(SearchQuery(text: "enzo")).map(\.id), [video])
        for empty in ["", " \n", nil] {
            try catalog.setLocation(assetIDs: [photo], place: "Rome")
            try catalog.setLocation(assetIDs: [photo], place: empty)
            XCTAssertNil(try XCTUnwrap(catalog.asset(id: photo)).place)
            XCTAssertEqual(try catalog.search(SearchQuery(text: "rome")), [])
        }
        XCTAssertNil(try catalog.asset(id: other)?.place)
        XCTAssertThrowsError(try catalog.setLocation(assetIDs: [other, 999], place: "Rome"))
        XCTAssertNil(try catalog.asset(id: other)?.place, "all or none")
    }

    // MARK: Many edits

    func testManyEditsAreAllOrNone() throws {
        let ids = try [0, 1].map { try add($0) }
        var recipe = EditRecipe()
        recipe.light.exposure = 0.5
        try catalog.setEdits([(ids[0], recipe), (ids[1], recipe)], now: start)
        XCTAssertEqual(try ids.map { try catalog.edit(assetID: $0) }, [recipe, recipe])
        XCTAssertEqual(Set(try catalog.staleThumbnailAssetIDs()), Set(ids))
        XCTAssertThrowsError(try catalog.setEdits([(ids[0], nil), (999, recipe)], now: start))
        XCTAssertEqual(try catalog.edit(assetID: ids[0]), recipe)
        try catalog.setEdits([(ids[0], nil)], now: start)
        XCTAssertNil(try catalog.edit(assetID: ids[0]))
    }

    // MARK: Delete for good

    /// Only the row that says "deleted for good" stays of the photo.
    func testAPhotoThatIsDeletedForGoodLeavesNoLocationAndNoGroup() throws {
        let ids = try [0, 2, 4, 6].map { try add($0) }
        try scan(ids[0], sharpness: 9)
        for (one, other) in [(1, 0), (2, 1)] { try scan(ids[one], alike: [ids[other]]) }
        try scan(ids[3])
        try catalog.putOnTop(assetID: ids[1])
        try catalog.setLocation(assetIDs: [ids[1], ids[3]], place: "Rome")
        func rows(_ id: Int64) throws -> [Int] {
            try ["assetLikeness", "assetGroup"].map { table in
                try catalog.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table) WHERE assetID = ?", arguments: [id]) ?? 0 }
            }
        }
        func deleteForGood(_ id: Int64) throws {
            try catalog.database.write {
                try $0.execute(sql: "UPDATE asset SET deletedAt = ?, purgedAt = ? WHERE id = ?", arguments: [start, start, id])
            }
            try catalog.clearPurgedAsset(assetID: id)
        }
        XCTAssertEqual(try rows(ids[1]), [1, 1])

        // It stays while the photo can still come back.
        try setDeleted(ids[1], start)
        try catalog.clearPurgedAsset(assetID: ids[1])
        XCTAssertEqual(try rows(ids[1]), [1, 1])
        XCTAssertEqual(try catalog.asset(id: ids[1])?.place, "Rome")

        try deleteForGood(ids[1])
        XCTAssertNil(try catalog.asset(id: ids[1])?.place)
        XCTAssertEqual(try rows(ids[1]), [0, 0])
        XCTAssertEqual(try catalog.search(SearchQuery(text: "Rome")).compactMap(\.id), [ids[3]])
        // The others stay together, with the sharpest on top.
        XCTAssertEqual(try groups(), [[ids[2], ids[0]]])
        XCTAssertEqual(try catalog.group(of: ids[0])?.top, ids[0])
        try deleteForGood(ids[2])
        XCTAssertEqual(try groups(), [], "one photo alone is none")
        XCTAssertNil(try catalog.group(of: ids[0]))
    }
}
