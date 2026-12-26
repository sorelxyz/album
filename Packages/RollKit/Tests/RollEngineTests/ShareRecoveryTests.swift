import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollSync
import Synchronization
import XCTest

/// Links together with the recovery, the backup places and the space rule. The new Mac knows the links from the copy of
/// the library data; the storage of the links is not in it.
final class ShareRecoveryTests: XCTestCase {
    private let settings = ShareStorageSettings(
        endpoint: "https://s3.example.test", region: "r1", bucket: "album-shares", accessKeyID: "SHAREKEY")
    private let store = MemoryShareStore()

    @discardableResult
    private func open(_ mac: TestMac, change: (inout EngineTestHooks) -> Void = { _ in }) async throws -> Engine {
        let vault = mac.vault
        addTeardownBlock { try? vault.delete(account: Engine.shareSecretAccount) }
        return try await mac.open {
            $0.sharing = ShareTestHooks(quickWith: store)
            change(&$0)
        }
    }

    private func enterKey(_ engine: Engine, _ settings: ShareStorageSettings) async throws {
        let result = try await engine.testShareStorage(settings, secret: "share-secret-key")
        XCTAssertEqual(result.message, "Sharing works.")
    }

    private func link(_ mac: TestMac, _ photo: String, _ album: String) async throws -> ShareSummary {
        let engine = try XCTUnwrap(mac.engine)
        try await engine.addToCollection(assetIDs: [mac.id(photo)], name: album)
        return try await engine.createShare(collection: album, password: nil, allowsRAW: false)
    }

    private func summary(_ mac: TestMac, _ id: String) async throws -> ShareSummary? {
        try await mac.engine?.shares().first { $0.id == id }
    }

    private func waitForProblem(_ mac: TestMac, _ id: String, _ problem: String) async throws {
        try await mac.wait("the problem \(problem)") { try await summary(mac, id)?.problem == problem }
    }

    private struct Links { var ready, stopping, unfinished: ShareSummary }

    /// Three links in the last copy of the library data. The Mac is lost while one goes up and one is being stopped.
    private func lose(_ old: OldLibrary, storage: ShareStorageSettings) async throws -> Links {
        try await old.update()
        // The stop is not tried again while the other link goes up.
        let engine = try await open(old.mac) { $0.sharing.retryDelay = { _ in .seconds(600) } }
        try await enterKey(engine, storage)
        let ready = try await link(old.mac, "P1010.JPG", "Ready"), stopping = try await link(old.mac, "P1011.JPG", "Stopping")
        for id in [ready.id, stopping.id] {
            try await old.mac.wait("the link") { try await summary(old.mac, id)?.state == .ready }
        }
        store.failDeletes(DestinationError.unreachable("offline"))
        try await engine.stopShare(id: stopping.id)
        try await waitForProblem(old.mac, stopping.id, "The storage does not answer.")
        let gate = Gate()
        store.beforePut { key in if key.contains("/files/") { try await gate.wait() } }
        let unfinished = try await link(old.mac, "P1012.JPG", "Unfinished")
        try await old.mac.wait("the upload") { gate.reached > 0 }
        try await old.copyCatalog()
        await old.mac.quit()
        store.failDeletes(nil)
        store.beforePut(nil)
        store.forgetCalls()
        return Links(ready: ready, stopping: stopping, unfinished: unfinished)
    }

    // MARK: - A new Mac

    func testLinksOnANewMac() async throws {
        let old = try OldLibrary(self)
        let links = try await lose(old, storage: settings)
        let mac = try old.newMac(self)
        let engine = try await open(mac)
        try await mac.recover(old.passphrase)

        // The one that was ready stays, the one that went up waits for its owner, and the stop goes on.
        let ready = try await summary(mac, links.ready.id)
        XCTAssertEqual(ready?.state, .ready)
        XCTAssertEqual(ready?.isOpen, true)
        XCTAssertEqual(ready?.url, links.ready.url)
        XCTAssertEqual(ready?.bucket?.bucket, "album-shares")
        let held = try await summary(mac, links.unfinished.id)
        XCTAssertEqual(held?.state, .failed("This link was not finished on your old Mac. Update it or stop it."))
        XCTAssertEqual(held?.waits, .user)
        try await waitForProblem(
            mac, links.stopping.id, "The settings do not have the bucket of this link. Enter its key there.")
        XCTAssertEqual(store.calls, [], "a storage was opened without its key")

        try await enterKey(engine, settings)
        try await mac.wait("the end of the stopped link") { try await summary(mac, links.stopping.id) == nil }
        XCTAssertFalse(store.puts.contains { $0.contains("/files/") }, "the unfinished link went on by itself")
        XCTAssertTrue(store.keys.contains("s/\(links.ready.id)/list"))
        XCTAssertFalse(store.keys.contains { $0.contains(links.stopping.id) })

        try await engine.updateShare(id: links.unfinished.id)
        try await mac.wait("the finished link") { try await summary(mac, links.unfinished.id)?.state == .ready }
    }

    /// The last copy of the library data is from before the end of an upload. People open that link, so no word may say that
    /// nobody can. The new Mac asks the storage as soon as it knows it.
    func testAPublicLinkIsNotCalledClosedOnANewMac() async throws {
        let old = try OldLibrary(self), list = Gate(), files = Gate()
        try await old.update()
        let engine = try await open(old.mac)
        try await enterKey(engine, settings)
        store.beforePut { key in if key.hasSuffix("/list") { try await list.wait() } }
        let open = try await link(old.mac, "P1010.JPG", "Open")
        try await old.mac.wait("the list") { list.reached > 0 }
        let closed = try await link(old.mac, "P1011.JPG", "Closed")
        try await old.copyCatalog()
        store.beforePut { key in if key.contains("/files/") { try await files.wait() } }
        list.open()
        try await old.mac.wait("the link") { try await summary(old.mac, open.id)?.isOpen == true }
        try await old.mac.wait("the next upload") { files.reached > 0 }
        await old.mac.quit()
        store.beforePut(nil)
        store.forgetCalls()

        let mac = try old.newMac(self), asked = LockedList<URL>(), answers = Mutex(false), store = self.store
        let new = try await self.open(mac) {
            $0.sharing.read = { url in
                asked.append(url)
                guard url.query() != nil || !url.path().hasSuffix("/list") || answers.withLock({ $0 }) else { throw URLError(.timedOut) }
                var visitor = ShareVisitor(store: store)
                visitor.missing = 404
                return try visitor.read(url)
            }
        }
        try await mac.recover(old.passphrase)
        func state(_ id: String) async throws -> [Bool] {
            let share = try await summary(mac, id)
            XCTAssertEqual(share?.waits, .user)
            return [share?.isOpen, share?.mayBeOpen].compactMap(\.self)
        }
        for id in [open.id, closed.id] {
            let before = try await state(id)
            XCTAssertEqual(before, [false, true], "nobody knows yet")
        }
        XCTAssertEqual(asked.values, [], "a storage was asked before the new Mac knew it")

        // No answer is no "no".
        try await enterKey(new, settings)
        func looks(_ id: String) -> Int { asked.values.count { $0.absoluteString == "https://album-shares.s3.example.test/s/\(id)/list" } }
        try await mac.wait("a second look") { looks(open.id) > 1 && looks(closed.id) > 1 }
        for id in [open.id, closed.id] {
            let still = try await state(id)
            XCTAssertEqual(still, [false, true])
        }
        answers.withLock { $0 = true }
        for (id, answer) in [(open.id, [true, false]), (closed.id, [false, false])] {
            try await mac.wait("the answer") { try await state(id) == answer }
        }
        // Once.
        let count = asked.values.count
        try await new.updateShare(id: closed.id)
        try await mac.wait("the finished link") { try await summary(mac, closed.id)?.state == .ready }
        XCTAssertEqual(asked.values.count, count)
        XCTAssertFalse(store.puts.contains { $0.contains(open.id) }, "a look changed the link")

        // A photo of the open link is deleted: its list goes, because this Mac does not know what is in it.
        try await new.deleteAssets(ids: [mac.id("P1010.JPG")])
        try await mac.wait("the list to go") { try await state(open.id) == [false, false] }
        XCTAssertFalse(store.keys.contains("s/\(open.id)/list"))
    }

    /// The new Mac has a backup place that is the bucket of the links. The photos come back all the same, and no link
    /// touches the backup.
    func testARecoveryGoesOnWhenABackupPlaceIsTheBucketOfTheLinks() async throws {
        let old = try OldLibrary(self)
        // On the old Mac the backup was somewhere else.
        old.mac.config.destinations[1].bucket = "old-backup"
        try old.mac.config.save(to: old.mac.config.configURL)
        var storage = settings
        storage.bucket = "album"
        let links = try await lose(old, storage: storage)
        let mac = try old.newMac(self)
        let engine = try await open(mac)
        XCTAssertEqual(mac.config.destinations[1].bucket, "album")
        try await mac.recover(old.passphrase)
        XCTAssertEqual(try mac.names(), OldLibrary.names)

        let sentence = "The bucket of this link is a backup place too. Choose another bucket for the backup in the settings."
        try await waitForProblem(mac, links.stopping.id, sentence)
        let held = try await summary(mac, links.unfinished.id)
        XCTAssertEqual(held?.waits, .user)
        do {
            _ = try await engine.testShareStorage(storage, secret: "share-secret-key")
            XCTFail("the bucket of a backup became public")
        } catch { XCTAssertEqual(error as? EngineError, .shareStorageIsBackup) }
        XCTAssertEqual(store.calls, [], "a link used the bucket of a backup")
        try await mac.settle()

        // The way out.
        var place = mac.config.destinations[1]
        place.bucket = "new-backup"
        try await engine.saveDestination(place, secret: nil)
        try await enterKey(engine, storage)
        try await mac.wait("the end of the stopped link") { try await summary(mac, links.stopping.id) == nil }
    }

    /// "Use this Mac again" puts another catalog in the place of this one, and there the numbers of the photos mean others.
    func testNoLinkGoesUpWhileALibraryComesBack() async throws {
        let old = try OldLibrary(self), gate = Gate(), running = Mutex(0), duringLoad = Mutex<Int?>(nil)
        try await old.update()
        let engine = try await open(old.mac) {
            // Nothing but the recovery itself may end this upload.
            $0.sharing.watch = .seconds(600)
            $0.recoveryStep = { step in
                if step == .replacing { duringLoad.withLock { $0 = running.withLock { $0 } } }
            }
        }
        try await enterKey(engine, settings)
        store.beforePut { key in
            guard key.contains("/files/") else { return }
            running.withLock { $0 += 1 }
            defer { running.withLock { $0 -= 1 } }
            try await gate.wait()
        }
        _ = try await link(old.mac, "P1010.JPG", "Mine")
        try await old.mac.wait("the upload") { gate.reached > 0 }
        let new = try old.newMac(self)
        try await open(new)
        try await new.recover(old.passphrase)
        try await new.settle()
        await engine.readLibraryInformation()
        try await engine.takeOverLibrary()
        XCTAssertEqual(duringLoad.withLock { $0 }, 0, "an upload ran while the catalog was replaced")
        // Sharing works again without a restart.
        store.beforePut(nil)
        let next = try await link(old.mac, "P1011.JPG", "Next")
        try await old.mac.wait("the next link") { try await summary(old.mac, next.id)?.state == .ready }
    }

    // MARK: - Backup places

    /// Every way that saves a backup place goes through one check. The links count also when their storage is not in the
    /// settings, as after a recovery.
    func testNoWayToABackupPlaceTakesTheBucketOfTheLinks() async throws {
        let h = try ShareHarness(self)
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        _ = try await h.share()
        let engine = h.engine!
        func save(_ place: DestinationSettings) async -> EngineError? {
            do {
                try await engine.saveDestination(place, secret: nil)
                return nil
            } catch { return error as? EngineError }
        }
        let folder = h.base.root.appendingPathComponent("backup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let other = DestinationSettings(id: "hot", kind: .local, path: folder.path)
        let first = await save(other)
        XCTAssertNil(first)
        let bucket = DestinationSettings(
            id: "hot", kind: .s3, endpoint: "s3.example.test", region: "r1", bucket: "album-shares", accessKeyID: "BACKUPKEY")
        var new = bucket
        new.id = "cold"
        for hasStorage in [true, false] {
            if !hasStorage { try await engine.changeConfig { $0.shareStorage = nil } }
            let changed = await save(bucket)
            XCTAssertEqual(changed, .backupInShareStorage, "a place was moved into the bucket, storage: \(hasStorage)")
            let added = await save(new)
            XCTAssertEqual(added, .backupInShareStorage, "a place was added, storage: \(hasStorage)")
        }
        let places = await engine.currentConfig.destinations
        XCTAssertEqual(places, [other])

        // A place that was there before the links came back still takes its new key: its backup must go on.
        try await engine.changeConfig { $0.destinations = [bucket] }
        var newKey = bucket
        newKey.accessKeyID = "NEWKEY"
        let key = await save(newKey)
        XCTAssertNil(key)
    }

    // MARK: - Space

    /// The space rule takes originals away. One that a link reads now stays until its files are up.
    func testAnOriginalStaysWhileALinkReadsIt() async throws {
        let library = try await SpaceLibrary(self)
        let vault = library.mac.vault, store = self.store, gate = Gate()
        defer { gate.open() }
        addTeardownBlock { try? vault.delete(account: Engine.shareSecretAccount) }
        let engine = try await library.open(limit: 0, start: true) { $0.sharing = ShareTestHooks(quickWith: store) }
        try await library.mac.wait("the original to leave") { try library.mac.asset("A.JPG").localPath == nil }
        try await enterKey(engine, settings)
        store.beforePut { key in if key.contains("/files/") { try await gate.wait() } }
        let share = try await link(library.mac, "A.JPG", "Rome")
        try await library.mac.wait("the upload") { gate.reached > 0 }
        // Longer than an original counts as used after it was opened.
        library.mac.clock.advance(days: 1)
        let id = try library.mac.id("A.JPG")
        let reason = await engine.removeOriginal(assetID: id)
        XCTAssertEqual(reason, .inUse)
        try library.assertStays()
        gate.open()
        try await library.mac.wait("the link") { try await summary(library.mac, share.id)?.state == .ready }
        try await library.mac.wait("the original to leave again") {
            library.mac.clock.advance(days: 1)
            _ = await engine.removeOriginal(assetID: id)
            return try library.mac.asset("A.JPG").localPath == nil
        }
    }

    // MARK: - Another Mac

    /// Another Mac took the library over, or a recovery began, while the engine looked at the photos of the link.
    func testALinkIsNotWrittenAfterTheMacLostTheLibrary() async throws {
        let h = try ShareHarness(self), yes = Mutex(Int.max)
        h.hooks.mayChange = { yes.withLock { left in left -= 1; return left >= 0 } }
        // It is not started, so nothing but the test asks who is active.
        h.engine = try h.base.makeEngine(keyVault: h.vault, sharing: h.hooks, start: false)
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        yes.withLock { $0 = 1 }
        do {
            _ = try await h.engine.createShare(collection: "Rome", password: "long enough", allowsRAW: true)
            XCTFail("this Mac is not the active one")
        } catch { XCTAssertEqual(error as? EngineError, .sharingOnOtherMac) }
        XCTAssertEqual(try h.engine.catalog.shares().count, 0)
        yes.withLock { $0 = .max }
        let id = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: true).id
        let before = try h.engine.catalog.share(id: id)
        yes.withLock { $0 = 1 }
        do {
            try await h.engine.updateShare(id: id)
            XCTFail("this Mac is not the active one")
        } catch { XCTAssertEqual(error as? EngineError, .sharingOnOtherMac) }
        XCTAssertEqual(try h.engine.catalog.share(id: id)?.revision, before?.revision)
    }
}
