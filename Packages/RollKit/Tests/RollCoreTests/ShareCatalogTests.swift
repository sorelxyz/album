import Foundation
import GRDB
@testable import RollCore
import XCTest

/// The catalog's side of a shared album: requests that cross each other, photos that are deleted, and links that outlive
/// their album.
final class ShareCatalogTests: XCTestCase {
    private var catalog: Catalog!
    private let now = utcDate(2026, 12, 25)

    override func setUpWithError() throws { catalog = try Catalog.inMemory() }

    private func photo(_ hash: String, day: Int = 1, in album: String? = "Ski") throws -> Int64 {
        try catalog.insertAsset(
            makeAsset(hash: hash, date: utcDate(2026, 12, day)), subjects: [], collections: album.map { [$0] } ?? []).id!
    }

    private func delete(_ id: Int64) throws {
        try catalog.database.write { try $0.execute(sql: "UPDATE asset SET deletedAt = ? WHERE id = ?", arguments: [now, id]) }
    }

    @discardableResult
    private func share(_ id: String = "a", album: String = "Ski", items: [Int64]? = nil) throws -> Bool {
        let found = try XCTUnwrap(try catalog.albumForSharing(name: album))
        return try catalog.insertShare(
            ShareRecord(
                id: id, collectionID: found.id, title: found.name, createdAt: now, allowsRAW: true, hasPassword: false,
                linkKey: Data([1]), salt: Data([2]), shareKey: Data([3]), endpoint: "https://s3.example.test",
                region: "r", bucket: "shares", publicAddress: "https://shares.s3.example.test"),
            items: (items ?? found.items.compactMap(\.asset.id)).enumerated().map {
                ShareItemRecord(shareID: id, assetID: $1, position: $0, source: "s\($1)")
            })
    }

    private func file(_ id: String, _ asset: Int64, share: String = "a") -> ShareFileRecord {
        ShareFileRecord(id: id, shareID: share, assetID: asset, role: .preview, source: "s", width: 1, height: 1, bytes: 1)
    }

    func testAnAlbumGivesItsLivePhotosWithTheirEditsOldestFirst() throws {
        let second = try photo("b", day: 2), first = try photo("a", day: 1), deleted = try photo("c", day: 3)
        _ = try photo("d", in: "Other")
        try catalog.saveEdit(assetID: second, recipe: EditRecipe(), now: now)
        try delete(deleted)
        let album = try XCTUnwrap(try catalog.albumForSharing(name: "ski"))
        XCTAssertEqual(album.name, "Ski")
        XCTAssertEqual(album.items.map(\.asset.id), [first, second])
        XCTAssertNil(album.items[0].recipe)
        XCTAssertNotNil(album.items[1].recipe)
        XCTAssertNil(try catalog.albumForSharing(name: "Nothing"))
    }

    func testAnAlbumHasOneLink() throws {
        _ = try photo("a")
        XCTAssertTrue(try share("a"))
        XCTAssertFalse(try share("b"))
        XCTAssertEqual(try catalog.shares().map(\.id), ["a"])
    }

    /// The runner finished an older request: the newer one still has to be done.
    func testWorkForAnOlderRequestNeverCountsAsDone() throws {
        let id = try photo("a")
        try share()
        XCTAssertTrue(try catalog.requestShareUpdate(
            id: "a", title: "Ski 2", items: [ShareItemRecord(shareID: "a", assetID: id, position: 0, source: "new")], now: now))
        XCTAssertFalse(try catalog.finishShare(id: "a", revision: 1))
        XCTAssertEqual(try catalog.share(id: "a")?.state, .working)
        XCTAssertTrue(try catalog.finishShare(id: "a", revision: 2))
        XCTAssertEqual(try catalog.share(id: "a")?.state, .ready)
        XCTAssertEqual(try catalog.shareItems(shareID: "a").map(\.source), ["new"])
    }

    func testAStopWinsOverEveryOtherRequest() throws {
        _ = try photo("a")
        try share()
        try catalog.requestShareStop(id: "a")
        XCTAssertFalse(try catalog.requestShareUpdate(id: "a", title: "Ski", items: [], now: now))
        XCTAssertFalse(try catalog.finishShare(id: "a", revision: 1))
        XCTAssertEqual(try catalog.share(id: "a")?.state, .stopping)
    }

    /// Nothing marks the work: the deleted photo itself does, also when the app was killed right after the delete.
    /// The catalog came to a new Mac: only what was in the middle of an upload waits for the user.
    func testOnlyUnfinishedLinksWaitAfterARecovery() throws {
        for (index, name) in ["Working", "Ready", "Stopping"].enumerated() {
            _ = try photo("\(index)", in: name)
            XCTAssertTrue(try share(name, album: name))
        }
        XCTAssertTrue(try catalog.finishShare(id: "Ready", revision: 1))
        try catalog.requestShareStop(id: "Stopping")
        XCTAssertEqual(try catalog.holdUnfinishedShares("Update it or stop it."), 1)
        XCTAssertEqual(try catalog.share(id: "Working")?.state, .held)
        XCTAssertEqual(try catalog.share(id: "Working")?.problem, "Update it or stop it.")
        XCTAssertEqual(try catalog.share(id: "Ready")?.state, .ready)
        XCTAssertEqual(try catalog.share(id: "Stopping")?.state, .stopping)
        XCTAssertEqual(try catalog.holdUnfinishedShares("again"), 0)
        // The user decides: an update, and in the end a stop.
        XCTAssertTrue(try catalog.requestShareUpdate(id: "Working", title: "Working", items: [], now: now))
        XCTAssertEqual(try catalog.share(id: "Working")?.state, .working)
        XCTAssertNil(try catalog.share(id: "Working")?.problem)
    }

    // MARK: - Another catalog

    /// "Use this Mac again" puts a catalog here in which the photos have other numbers.
    func testLinksStayWhenAnotherCatalogComes() throws {
        let local = catalog!
        let photos = [try photo("a", in: "Rome"), try photo("b", day: 2, in: "Rome"), try photo("gone", day: 3, in: "Rome")]
        XCTAssertTrue(try share("mine", album: "Rome"))
        for (index, id) in photos.enumerated() { try local.insertShareFile(file("f\(index)", id, share: "mine")) }
        try local.setSharePublished(id: "mine", Data("ids of this catalog".utf8))
        XCTAssertTrue(try local.finishShare(id: "mine", revision: 1))
        for (index, name) in ["Taken", "Stopping", "Both", "Closed", "Ended"].enumerated() {
            _ = try photo(name, day: 4 + index, in: name)
            XCTAssertTrue(try share(name.lowercased(), album: name))
        }
        for id in ["stopping", "ended"] { try local.requestShareStop(id: id) }
        for id in ["both", "stopping"] { try local.setShareListMark(id: id, .maybe) }

        catalog = try Catalog.inMemory()
        for name in ["x", "y", "b", "a"] { _ = try photo(name, in: "Rome") }
        for name in ["Taken", "Both", "Closed", "Ended"] {
            _ = try photo(name, in: name)
            // The album "Taken" has another link here.
            XCTAssertTrue(try share(name == "Taken" ? "other" : name.lowercased(), album: name))
            XCTAssertTrue(try catalog.finishShare(id: name == "Taken" ? "other" : name.lowercased(), revision: 1))
        }
        // Several times gives the same.
        for _ in 1...3 { try catalog.keepShares(of: local, problem: "Update it or stop it.") }

        let shares = Dictionary(uniqueKeysWithValues: try catalog.shares().map { ($0.id, $0) })
        XCTAssertEqual(shares.keys.sorted(), ["both", "closed", "ended", "mine", "other", "stopping", "taken"])
        let mine = try XCTUnwrap(shares["mine"]), before = try XCTUnwrap(try local.share(id: "mine"))
        XCTAssertEqual([mine.linkKey, mine.salt, mine.shareKey], [before.linkKey, before.salt, before.shareKey])
        XCTAssertEqual([mine.endpoint, mine.bucket, mine.publicAddress], [before.endpoint, before.bucket, before.publicAddress])
        XCTAssertEqual(mine.state, .held)
        XCTAssertEqual(mine.problem, "Update it or stop it.")
        XCTAssertTrue(mine.mayBeOpen)
        XCTAssertEqual(mine.listMark, .kept, "the other Mac can have stopped it")
        XCTAssertNil(mine.published, "it names photos by the numbers of the other catalog")
        XCTAssertEqual(mine.collectionID, try catalog.albumForSharing(name: "Rome")?.id)
        // The photos by their content. One is not here: the link stays, and its file is not forgotten.
        let ids = try ["a", "b"].map { hash in try XCTUnwrap(try catalog.asset(contentHash: hash)?.id) }
        XCTAssertNotEqual(ids, Array(photos.prefix(2)))
        XCTAssertEqual(try catalog.shareItems(shareID: "mine").map(\.assetID), ids)
        XCTAssertEqual(try catalog.shareFiles(shareID: "mine").sorted { $0.id < $1.id }.map(\.assetID), ids + [0])
        XCTAssertEqual(try catalog.deletedAssetsInShares(), ["mine": [0]], "the photo that is not here leaves the link")

        XCTAssertNil(shares["taken"]?.collectionID, "an album has one link")
        XCTAssertEqual(shares["taken"]?.state, .held)
        XCTAssertEqual(shares["stopping"]?.state, .stopping, "the user wants its end")
        XCTAssertNil(shares["stopping"]?.collectionID)
        XCTAssertEqual(shares["ended"]?.state, .stopping, "a stop wins over a link that is ready there")
        // What the other catalog says counts, but no word says "closed" when this Mac knows more.
        XCTAssertEqual(shares["both"]?.state, .ready)
        XCTAssertEqual(shares["both"]?.mayBeOpen, true)
        XCTAssertEqual(shares["closed"]?.mayBeOpen, false)
        // An update, and one more recovery, know that nobody looked yet.
        XCTAssertTrue(try catalog.requestShareUpdate(id: "mine", title: "Rome", items: [], now: now))
        XCTAssertEqual(try catalog.share(id: "mine")?.listMark, .kept)
        try catalog.holdUnfinishedShares("x")
        XCTAssertEqual(try catalog.share(id: "mine")?.state, .held)
        XCTAssertEqual(try catalog.share(id: "mine")?.listMark, .kept)
        for id in shares.keys {
            try catalog.requestShareStop(id: id)
            XCTAssertEqual(try catalog.share(id: id)?.state, .stopping)
        }
    }

    /// The mark of a crash belongs to the video and to this Mac.
    func testTheInterruptionsOfAVideo() throws {
        let video = try photo("a"), other = try photo("b", day: 2)
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 0)
        for count in [1, 2, 0, 2] {
            try catalog.setShareEncodeInterruptions(assetID: video, count)
            XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), count)
        }
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: other), 0)
        // It was deleted for good meanwhile.
        try catalog.setShareEncodeInterruptions(assetID: 999, 1)
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: 999), 0)

        try share()
        XCTAssertFalse(try catalog.retryInterruptedShareVideos(id: "a"), "nothing to try")
        XCTAssertEqual(try catalog.share(id: "a")?.revision, 1)
        try catalog.setShareItemLeftOut(shareID: "a", assetID: video, .interrupted)
        try catalog.setShareItemLeftOut(shareID: "a", assetID: other, .size)
        XCTAssertTrue(try catalog.finishShare(id: "a", revision: 1))
        XCTAssertTrue(try catalog.retryInterruptedShareVideos(id: "a"))
        XCTAssertEqual(try catalog.share(id: "a")?.state, .working)
        XCTAssertEqual(try catalog.share(id: "a")?.revision, 2)
        XCTAssertEqual(try catalog.shareItems(shareID: "a").map(\.leftOut), [nil, .size])
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 1, "one more try")

        // Another Mac.
        XCTAssertEqual(try catalog.holdUnfinishedShares("Update it or stop it."), 1)
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 0)
        // A link that waits for its user, or that is being stopped, does not go on because of a video.
        try catalog.setShareItemLeftOut(shareID: "a", assetID: video, .interrupted)
        XCTAssertFalse(try catalog.retryInterruptedShareVideos(id: "a"))
        try catalog.requestShareStop(id: "a")
        XCTAssertFalse(try catalog.retryInterruptedShareVideos(id: "a"))
    }

    func testADeletedPhotoIsFoundInEveryLinkThatHasIt() throws {
        let first = try photo("a"), second = try photo("b", day: 2)
        try catalog.addAssets([first], toCollection: "Dogs")
        try share("a")
        try share("b", album: "Dogs")
        try catalog.insertShareFile(file("f1", first))
        try catalog.insertShareFile(file("f2", second))
        XCTAssertTrue(try catalog.deletedAssetsInShares().isEmpty)
        try delete(first)
        XCTAssertEqual(try catalog.deletedAssetsInShares(), ["a": [first], "b": [first]])

        try catalog.forgetSharedAssets(shareID: "a", assetIDs: [first], revision: 1)
        XCTAssertEqual(try catalog.deletedAssetsInShares(), ["b": [first]])
        XCTAssertEqual(try catalog.shareFiles(shareID: "a").map(\.id), ["f2"])
        XCTAssertEqual(try catalog.shareItems(shareID: "a").map(\.assetID), [second])
        // A link that is being stopped loses every file anyway.
        try catalog.requestShareStop(id: "b")
        XCTAssertTrue(try catalog.deletedAssetsInShares().isEmpty)
    }

    /// Files of an update that never got into the snapshot are found too.
    func testAFileOfADeletedPhotoIsFoundWithoutItsItem() throws {
        let first = try photo("a"), second = try photo("b")
        try share(items: [second])
        try catalog.insertShareFile(file("f1", first))
        try delete(first)
        XCTAssertEqual(try catalog.deletedAssetsInShares(), ["a": [first]])
    }

    /// "Update link" is not for this photo any more, and the storage still has it.
    func testAPhotoThatAnUpdateLeavesOutIsFound() throws {
        let first = try photo("a"), second = try photo("b", day: 2), now = Date()
        func item(_ asset: Int64) -> ShareItemRecord { ShareItemRecord(shareID: "a", assetID: asset, position: 0, source: "s") }
        try share(items: [first, second])
        try catalog.insertShareFile(file("f1", first))
        try catalog.insertShareFile(file("f2", second))
        XCTAssertTrue(try catalog.requestShareUpdate(id: "a", title: "Rome", items: [item(second)], now: now))
        XCTAssertEqual(try catalog.deletedAssetsInShares(), ["a": [first]])
        // The next update has it again, before its files are gone.
        XCTAssertTrue(try catalog.requestShareUpdate(id: "a", title: "Rome", items: [item(first), item(second)], now: now))
        XCTAssertTrue(try catalog.deletedAssetsInShares().isEmpty)
        try catalog.forgetSharedAssets(shareID: "a", assetIDs: [first], revision: 2)
        XCTAssertEqual(try catalog.shareFiles(shareID: "a").map(\.id), ["f2"])
        XCTAssertEqual(Set(try catalog.shareItems(shareID: "a").map(\.assetID)), [first, second])
        // But a photo in Recently Deleted leaves in every case.
        try delete(first)
        try catalog.forgetSharedAssets(shareID: "a", assetIDs: [first], revision: 2)
        XCTAssertEqual(try catalog.shareItems(shareID: "a").map(\.assetID), [second])
    }

    /// The link is still public: somebody has to be able to stop it.
    func testALinkOutlivesItsAlbum() throws {
        let id = try photo("a")
        try share()
        try catalog.removeAssets([id], fromCollection: "Ski", deletingIfEmpty: true)
        let overview = try XCTUnwrap(try catalog.shareOverviews().first)
        XCTAssertNil(overview.share.collectionID)
        XCTAssertNil(overview.collection)
        XCTAssertEqual(overview.share.title, "Ski")
        XCTAssertTrue(overview.album.isEmpty)
        XCTAssertEqual(overview.items.count, 1)
    }

    func testStoppedMeansEverythingIsGone() throws {
        let id = try photo("a")
        try share()
        try catalog.insertShareFile(file("f1", id))
        try catalog.deleteShare(id: "a")
        XCTAssertTrue(try catalog.shares().isEmpty)
        XCTAssertTrue(try catalog.shareItems(shareID: "a").isEmpty)
        XCTAssertTrue(try catalog.shareFiles(shareID: "a").isEmpty)
        XCTAssertNotNil(try catalog.asset(id: id))
    }

    /// The record holds keys, and a log or a failed test prints records.
    func testTheRecordNeverPrintsItsKeys() throws {
        _ = try photo("a")
        try share()
        XCTAssertEqual("\(try XCTUnwrap(try catalog.share(id: "a")))", "share a (working)")
    }
}
