import Foundation
import RollCore
@testable import RollEngine
import RollShare
import RollSync
import XCTest

/// "Stop sharing", and photos that are deleted: what people could open yesterday is gone, or Album says that it is not.
final class ShareStopTests: XCTestCase {
    private var h: ShareHarness!

    override func setUpWithError() throws {
        h = try ShareHarness(self)
        try h.start()
    }

    private func addPhotos(_ count: Int = 2) throws -> [Int64] {
        try (0..<count).map { try h.add("P\($0).jpg", ShareHarness.jpeg(shade: 0.1 + Double($0) * 0.2)) }
    }

    func testAStopRemovesEverythingPageAndListFirst() async throws {
        _ = try addPhotos()
        let share = try await h.share()
        h.store.forgetCalls()
        try await h.engine.stopShare(id: share.id)
        try await h.waitUntilGone(share.id)
        XCTAssertEqual(h.store.keys, [])
        XCTAssertEqual(Array(h.store.calls.prefix(2)), [.delete("s/\(share.id)/list"), .delete("s/\(share.id)/index.html")])
        XCTAssertEqual(h.store.calls.suffix(2), [.list, .list], "nobody looked whether the files are gone")
        XCTAssertEqual(try h.engine.catalog.shareFiles(shareID: share.id), [])
    }

    func testAStopGoesOnAfterARestart() async throws {
        _ = try addPhotos()
        let share = try await h.share()
        h.store.fail(DestinationError.unreachable("offline"))
        try await h.engine.stopShare(id: share.id)
        try await h.waitForProblem(share.id, "The storage does not answer.")
        let waiting = try await h.summary(share.id)
        XCTAssertEqual(waiting.state, .stopping)
        XCTAssertTrue(waiting.isOpen)
        XCTAssertFalse(h.store.keys.isEmpty)
        try await h.restart()
        try await h.waitForProblem(share.id, "The storage does not answer.")
        h.store.fail(nil)
        try await h.waitUntilGone(share.id)
        XCTAssertEqual(h.store.keys, [])
    }

    /// The first list says "nothing there" while the files are still public.
    func testAWrongListEndsNoLink() async throws {
        _ = try addPhotos()
        let share = try await h.share()
        let folder = "s/\(share.id)/"
        // Files that this Mac does not know of: only a list can find them.
        h.store.add(folder + "files/00000000000000000000000000000000")
        h.store.answerEmptyLists(1)
        try await h.engine.stopShare(id: share.id)
        try await h.waitUntilGone(share.id)
        XCTAssertEqual(h.store.keys, [])
    }

    func testAStorageThatKeepsTheFilesIsNeverCalledStopped() async throws {
        _ = try addPhotos()
        let share = try await h.share()
        h.store.keepFiles(true)
        try await h.engine.stopShare(id: share.id)
        try await h.waitForProblem(share.id, "The storage did not delete all files.")
        let still = try await h.summary(share.id)
        XCTAssertEqual(still.state, .stopping)
        h.store.keepFiles(false)
        try await h.waitUntilGone(share.id)
        XCTAssertEqual(h.store.keys, [])
    }

    func testAStopDuringTheUploadLeavesNothing() async throws {
        _ = try addPhotos(3)
        let gate = Gate(), store = h.store
        store.beforePut { key in
            if store.puts.count == 3 {
                store.add(key)
                try await gate.wait()
            }
        }
        let share = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: true)
        try await h.base.wait("the third file") { gate.reached > 0 }
        try await h.engine.stopShare(id: share.id)
        try await h.waitUntilGone(share.id)
        XCTAssertEqual(store.keys, [])
        // A stopped link cannot come back.
        do {
            try await h.engine.updateShare(id: share.id)
            XCTFail("a stopped link was updated")
        } catch { XCTAssertEqual(error as? EngineError, .unknownShare) }
    }

    func testOtherLinksStayWhenOneStops() async throws {
        _ = try addPhotos(1)
        try h.add("O.jpg", ShareHarness.jpeg(shade: 0.9), to: "Oslo")
        let rome = try await h.share(), oslo = try await h.share("Oslo")
        try await h.engine.stopShare(id: rome.id)
        try await h.waitUntilGone(rome.id)
        XCTAssertNoThrow(try h.open(oslo.url))
        XCTAssertTrue(h.store.keys.allSatisfy { $0.hasPrefix("s/\(oslo.id)/") })
    }

    func testALinkWhoseAlbumIsGoneCanBeStopped() async throws {
        let ids = try addPhotos(1)
        let share = try await h.share()
        try await h.engine.removeFromCollection(assetIDs: ids, name: "Rome", deletingIfEmpty: true)
        let orphan = try await h.summary(share.id)
        XCTAssertNil(orphan.collection)
        XCTAssertEqual(orphan.title, "Rome")
        do {
            try await h.engine.updateShare(id: share.id)
            XCTFail("an update without an album")
        } catch { XCTAssertEqual(error as? EngineError, .sharedAlbumGone) }
        try await h.engine.stopShare(id: share.id)
        try await h.waitUntilGone(share.id)
        XCTAssertEqual(h.store.keys, [])
    }

    // MARK: - A storage that is gone for good

    /// The account is closed: the stop never ends. Only the user can say that Album forgets the link.
    func testAStopThatCannotEndCanBeForgotten() async throws {
        _ = try addPhotos(1)
        try h.add("O.jpg", ShareHarness.jpeg(shade: 0.9), to: "Oslo")
        let rome = try await h.share(), oslo = try await h.share("Oslo")
        func refusal(_ id: String) async -> EngineError? {
            do { try await h.engine.forgetShare(id: id) } catch { return error as? EngineError }
            return nil
        }
        let open = await refusal(rome.id)
        XCTAssertEqual(open, .shareCannotBeForgotten, "people can open it, and it can be stopped")
        h.store.fail(DestinationError.authenticationFailed)
        try await h.engine.stopShare(id: rome.id)
        try await h.base.wait("the failed stop") { try h.engine.catalog.share(id: rome.id)?.problem != nil }
        let forgotten = await refusal(rome.id)
        XCTAssertNil(forgotten)
        let left = try await h.engine.shares()
        XCTAssertEqual(left.map(\.id), [oslo.id])
        XCTAssertEqual(try h.engine.catalog.shareFiles(shareID: rome.id), [])
        XCTAssertEqual(try h.engine.catalog.shareFiles(shareID: oslo.id).count, 2)
        let unknown = await refusal(rome.id)
        XCTAssertEqual(unknown, .unknownShare)
    }

    /// After a recovery: nothing goes up by itself, and a stop goes on.
    func testLinksFromAnotherMacWaitForTheUser() async throws {
        _ = try addPhotos(1)
        try h.add("O.jpg", ShareHarness.jpeg(shade: 0.9), to: "Oslo")
        let gate = Gate()
        h.store.beforePut { key in if key.contains("/files/") { try await gate.wait() } }
        let rome = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: true)
        let oslo = try await h.engine.createShare(collection: "Oslo", password: nil, allowsRAW: true)
        try await h.base.wait("the upload") { gate.reached > 0 }
        h.store.fail(DestinationError.unreachable("offline"))
        try await h.engine.stopShare(id: oslo.id)
        await h.engine.stop()
        XCTAssertEqual(try h.engine.catalog.holdUnfinishedShares(ShareWords.unfinished), 1)
        h.store.fail(nil)
        h.store.beforePut(nil)
        h.store.forgetCalls()
        try await h.restart()
        try await h.waitUntilGone(oslo.id)
        let held = try await h.summary(rome.id)
        XCTAssertEqual(held.state, .failed("This link was not finished on your old Mac. Update it or stop it."))
        XCTAssertEqual(held.waits, .user)
        XCTAssertEqual(h.store.puts, [])
        try await h.engine.updateShare(id: rome.id)
        try await h.waitUntilReady(rome.id)
        let ready = try await h.summary(rome.id)
        XCTAssertNil(ready.waits)
    }

    // MARK: - Deleted photos

    func testADeletedPhotoLeavesTheLinkByItself() async throws {
        let ids = try addPhotos()
        let share = try await h.share()
        let gone = try h.open(share.url).list.items[0]
        // Also while uploads are paused: this makes something private, and sends only a small list.
        try await h.engine.setUploadsPaused(true)
        try await h.engine.deleteAssets(ids: [ids[0]])
        try await h.base.wait("the photo to leave") { try h.engine.catalog.deletedAssetsInShares().isEmpty }
        let visitor = try h.open(share.url)
        XCTAssertEqual(visitor.list.items.map(\.name), ["P1.jpg"])
        XCTAssertNoThrow(try visitor.file(visitor.list.items[0].jpg))
        for id in [gone.preview, try XCTUnwrap(gone.jpg)] {
            XCTAssertFalse(h.store.keys.contains("s/\(share.id)/files/\(id)"))
        }
        let after = try await h.summary(share.id)
        XCTAssertEqual(after.changesSince, 0)
        XCTAssertEqual(after.state, .ready)
        // It comes back only when the user says so.
        try await h.engine.restoreAssets(ids: [ids[0]])
        let restored = try await h.summary(share.id)
        XCTAssertEqual(restored.changesSince, 1)
        XCTAssertEqual(try h.open(share.url).list.items.count, 1)
    }

    /// "Update link" after a photo left the album takes the photo out, also while nothing may go up.
    func testAPhotoThatLeftTheAlbumLeavesTheLinkDuringAPause() async throws {
        let ids = try addPhotos()
        let share = try await h.share()
        let gone = try h.open(share.url).list.items[0]
        try await h.engine.setUploadsPaused(true)
        try h.add("New.jpg", ShareHarness.jpeg(shade: 0.9))
        try await h.engine.removeFromCollection(assetIDs: [ids[0]], name: "Rome", deletingIfEmpty: false)
        h.store.forgetCalls()
        try await h.engine.updateShare(id: share.id)
        try await h.base.wait("the photo to leave") { try h.open(share.url).list.items.map(\.name) == ["P1.jpg"] }
        try await h.base.wait("its files to go") {
            [gone.preview, gone.jpg].allSatisfy { !h.store.keys.contains("s/\(share.id)/files/\($0 ?? "")") }
        }
        let waiting = try await h.summary(share.id)
        XCTAssertEqual(waiting.state, .preparing(done: 1, total: 2))
        XCTAssertEqual(waiting.waits, .paused(.userPaused))
        XCTAssertEqual(h.store.puts, ["s/\(share.id)/list"], "something went up during the pause")
        XCTAssertNotNil(try h.engine.catalog.asset(id: ids[0]), "the photo itself stays in the library")
        try await h.engine.setUploadsPaused(false)
        try await h.waitUntilReady(share.id)
        XCTAssertEqual(try h.open(share.url).list.items.map(\.name).sorted(), ["New.jpg", "P1.jpg"])
    }

    func testADeletedPhotoLeavesBeforeAnUploadGoesOn() async throws {
        let ids = try addPhotos()
        let share = try await h.share()
        let gate = Gate()
        h.store.beforePut { key in if key.contains("/files/") { try await gate.wait() } }
        try h.add("New.jpg", ShareHarness.jpeg(shade: 0.9))
        try await h.engine.updateShare(id: share.id)
        try await h.base.wait("the upload") { gate.reached > 0 }
        try await h.engine.deleteAssets(ids: [ids[0]])
        try await h.base.wait("the photo to leave") { try h.engine.catalog.deletedAssetsInShares().isEmpty }
        XCTAssertEqual(try h.open(share.url).list.items.map(\.name), ["P1.jpg"])
        gate.open()
        try await h.waitUntilReady(share.id)
        XCTAssertEqual(try h.open(share.url).list.items.map(\.name), ["P1.jpg", "New.jpg"])
    }

    /// The photo was deleted while the storage did not answer, and then the Mac was off.
    func testADeletedPhotoLeavesAfterARestart() async throws {
        let ids = try addPhotos()
        let share = try await h.share()
        h.store.fail(DestinationError.unreachable("offline"))
        try await h.engine.deleteAssets(ids: [ids[1]])
        try await h.waitForProblem(share.id, "The storage does not answer.")
        XCTAssertEqual(try h.open(share.url).list.items.count, 2)
        await h.engine.stop()
        h.store.fail(nil)
        try await h.restart()
        try await h.base.wait("the photo to leave") { try h.engine.catalog.deletedAssetsInShares().isEmpty }
        XCTAssertEqual(try h.open(share.url).list.items.map(\.name), ["P0.jpg"])
        try await h.waitUntilReady(share.id)
    }
}
