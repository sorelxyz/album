import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// A purge takes one photo after the other, and one can be a long video. What was true before the first photo can be wrong
/// before the second: another Mac has the library now, or the numbers of the photos mean other photos.
final class PurgeStopTests: XCTestCase {
    /// Something that a hook does once. The hook gets it after the engine is there.
    private final class Once: Sendable {
        private let work = Mutex<(@Sendable () async throws -> Void)?>(nil)
        func set(_ new: @escaping @Sendable () async throws -> Void) { work.withLock { $0 = new } }
        func run() async {
            let now = work.withLock { work in
                defer { work = nil }
                return work
            }
            do { try await now?() } catch { XCTFail("\(error)") }
        }
    }

    private func names(_ ids: [Int64], _ mac: TestMac, _ isIncluded: (Asset) -> Bool) throws -> [String] {
        try ids.compactMap { try XCTUnwrap(mac.engine).catalog.asset(id: $0) }.filter(isIncluded).map(\.originalName)
    }

    private func hasFile(_ asset: Asset) -> Bool { asset.localPath.map(FileManager.default.fileExists) ?? false }

    /// The old Mac does not know yet that a new one has the library. It learns it while it reads the first photo of a purge.
    func testThePurgeStopsAtTheNextPhotoWhenAnotherMacHasTheLibrary() async throws {
        // The photos of a new purge, and those of one whose files could not go before.
        for wasClaimed in [false, true] {
            let old = try OldLibrary(self)
            try await old.update()
            let new = try old.newMac(self)
            try await new.open()
            try await new.recover(old.passphrase)
            try await new.settle()
            await new.quit()
            old.mac.forgetTheNews()
            let once = Once(), refusesTrash = Mutex(wasClaimed)
            let engine = try await old.mac.open(start: false) { hooks in
                hooks.purgeReadFile = { await once.run() }
                hooks.trashItem = { file in
                    if refusesTrash.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
                    try FileManager.default.removeItem(at: file)
                }
            }
            let ids = try ["P1010.JPG", "P1011.JPG", "P1012.JPG"].map(old.mac.id)
            try await engine.deleteAssets(ids: ids)
            if wasClaimed {
                // Without a network: this purge must not hear the news.
                for cloud in old.clouds.all { cloud.isDown = true }
                let result = try await engine.purgeDeleted(ids: ids)
                XCTAssertEqual(result.failed, 3)
                for cloud in old.clouds.all { cloud.isDown = false }
                refusesTrash.withLock { $0 = false }
            }
            once.set { await engine.readLibraryInformation() }
            do {
                _ = try await engine.purgeDeleted(ids: ids)
                XCTFail("the purge must stop")
            } catch {
                XCTAssertEqual(error as? EngineError, .notActiveMac(name: "New Mac"))
            }
            // The one that was already on its way is gone.
            XCTAssertEqual(try names(ids, old.mac, hasFile), ["P1011.JPG", "P1012.JPG"])
            if !wasClaimed { XCTAssertEqual(try names(ids, old.mac) { $0.purgedAt != nil }, ["P1010.JPG"]) }
        }
    }

    /// The daily purge was asked for by nobody. After a sleep in the middle of it, it waits for a new answer, as at its start.
    func testTheDailyPurgeStopsAfterASleep() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let once = Once(), slept = Mutex(Duration.zero)
        let engine = try await old.mac.open(start: false) { hooks in
            hooks.purgeReadFile = { await once.run() }
            hooks.timeAsleep = { slept.withLock { $0 } }
        }
        // The last one was deleted in the old version.
        let ids = try ["P1010.JPG", "P1011.JPG", "P1012.JPG", "P1013.JPG"].map(old.mac.id)
        try await engine.deleteAssets(ids: ids)
        old.mac.clock.advance(days: 31)
        await engine.readLibraryInformation()
        once.set { slept.withLock { $0 += .seconds(7 * 86_400) } }
        await engine.runDailyPurgeIfDue()
        let left = try names(ids, old.mac, hasFile)
        XCTAssertEqual(left.count, 3, "\(left)")
        // It goes on with the next answer, and not a day later.
        await engine.runDailyPurgeIfDue()
        XCTAssertEqual(try names(ids, old.mac, hasFile), left)
        await engine.readLibraryInformation()
        await engine.runDailyPurgeIfDue()
        XCTAssertEqual(try names(ids, old.mac, hasFile), [])
    }

    /// A Mac with photos of its own and no keys. The user empties Recently Deleted and starts a recovery right after. In the
    /// recovered catalog the numbers of the next photos are those of other photos, which have 30 days there.
    func testARecoveryWaitsForThePhotoOfAPurgeAndStopsTheRest() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let oldEngine = try await old.mac.open()
        let deleted = ["P1010.JPG", "P1011.JPG", "P1012.JPG"]
        let ids = try deleted.map(old.mac.id)
        try await oldEngine.deleteAssets(ids: ids)
        try await old.copyCatalog()
        await old.mac.quit()
        let photos = try (old.clouds.hot.names("20"), old.clouds.cold.names("20"))

        let new = try old.newMac(self)
        let once = Once()
        let engine = try await new.open { $0.purgeReadFile = { await once.run() } }
        let own = ["OWN1.JPG", "OWN2.JPG", "OWN3.JPG"]
        try await new.add(TestPictures.files(own, in: old.clouds.root.appendingPathComponent("drop")))
        XCTAssertEqual(try own.map(new.id), ids, "the same numbers in both libraries")
        try await engine.deleteAssets(ids: ids)
        let found = try await engine.findLibrary(key: old.passphrase)
        let copy = try XCTUnwrap(found.copies.first)
        let recovery = Mutex<Task<Void, any Error>?>(nil)
        once.set {
            let hasEnded = Atomic(false)
            let task = Task {
                defer { hasEnded.store(true, ordering: .relaxed) }
                try await engine.recoverLibrary(foundID: found.id, copyID: copy.id)
            }
            recovery.withLock { $0 = task }
            // Reads a long video: long enough for the whole recovery, when that does not wait.
            for _ in 0..<60 where !hasEnded.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(50)) }
        }
        var stop: (any Error)?
        do { _ = try await engine.purgeDeleted(ids: ids) } catch { stop = error }
        try await XCTUnwrap(recovery.withLock { $0 }).value
        try await new.settle()

        for name in deleted {
            let asset = try new.asset(name)
            XCTAssertNotNil(asset.deletedAt, name)
            XCTAssertNil(asset.purgedAt, "\(name) has its 30 days")
        }
        XCTAssertEqual(old.clouds.all.flatMap(\.deletes), [])
        XCTAssertTrue(Set(old.clouds.hot.names("20")).isSuperset(of: photos.0))
        XCTAssertTrue(Set(old.clouds.cold.names("20")).isSuperset(of: photos.1))
        // The photo that the purge worked on is gone; the others wait in Recently Deleted as before.
        for name in own.dropFirst() {
            let asset = try new.asset(name)
            XCTAssertNil(asset.purgedAt, name)
            XCTAssertTrue(hasFile(asset), name)
        }
        XCTAssertFalse(try new.engine!.catalog.allAssets().contains { $0.originalName == own[0] && hasFile($0) })
        XCTAssertEqual(stop as? EngineError, .recoveryInProgress)
    }

    /// The same for the files in the clouds. The new Mac took an older copy of the library, in which these photos are not
    /// deleted, and the clouds have the only files of them.
    func testTheDeletesInTheCloudsStopWhenAnotherMacHasTheLibrary() async throws {
        for place in ["hot", "cold"] {
            let old = try OldLibrary(self)
            try await old.update()
            let new = try old.newMac(self)
            let once = Once()
            let engine = try await old.mac.open { hooks in
                hooks.removalDestination = { settings, _, _ in old.clouds[settings.id].connect() }
            }
            try await prepareDeletes(old, engine)
            let cloud = old.clouds[place], before = cloud.names("20")
            cloud.onDelete { _ in await once.run() }
            once.set {
                try await new.open()
                try await new.recover(old.passphrase) { $0.copies.last }
                try await new.wait("the claim") { try new.engine?.catalog.libraryRow()?.mustClaim == false }
                try await new.settle()
                XCTAssertNil(try new.asset("P1010.JPG").deletedAt)
                await new.quit()
                await engine.readLibraryInformation()
            }
            if place == "hot" {
                _ = await engine.withDestinationsLockHeld { await engine.removeKnownUnlockedCopies() }
            } else {
                old.mac.clock.advance(days: 9)
                let result = try await engine.removeFromOVH(accessKeyID: "K", secret: "S")
                XCTAssertEqual(result.removed, 1)
                XCTAssertEqual(result.message, EngineError.notActiveMac(name: "New Mac").localizedDescription)
            }
            XCTAssertEqual(cloud.deletes.count, 1, "\(place): only the one that was on its way")
            XCTAssertEqual(Set(before).subtracting(cloud.names("20")), Set(cloud.deletes))
        }
    }

    /// "Use this Mac again" while a file goes with a pasted key: the catalog stays until that delete has its answer and is noted.
    func testUseThisMacAgainWaitsForADeleteWithAPastedKey() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let new = try old.newMac(self)
        let engine = try await old.mac.open { hooks in
            hooks.removalDestination = { settings, _, _ in old.clouds[settings.id].connect() }
        }
        try await prepareDeletes(old, engine)
        old.mac.clock.advance(days: 9)
        let once = Once(), hasEnded = Atomic(false), taking = Mutex<Task<Void, any Error>?>(nil)
        old.clouds.cold.onDelete { _ in await once.run() }
        once.set {
            try await new.open()
            try await new.recover(old.passphrase)
            try await new.settle()
            await new.quit()
            await engine.readLibraryInformation()
            let task = Task {
                try await engine.takeOverLibrary()
                hasEnded.store(true, ordering: .relaxed)
            }
            taking.withLock { $0 = task }
            try await old.mac.wait("the start") { await engine.isLoadingLibrary || hasEnded.load(ordering: .relaxed) }
            for _ in 0..<40 where !hasEnded.load(ordering: .relaxed) { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(hasEnded.load(ordering: .relaxed), "the catalog was replaced during a delete")
        }
        let result = try await engine.removeFromOVH(accessKeyID: "K", secret: "S")
        XCTAssertEqual(result.removed, 1)
        XCTAssertEqual(result.message, EngineError.recoveryInProgress.localizedDescription)
        try await XCTUnwrap(taking.withLock { $0 }).value
        let isActive = await engine.isActiveMac
        XCTAssertTrue(isActive)
        XCTAssertEqual(old.clouds.cold.deletes.count, 1)
    }

    /// The answer of the places, which every delete in a cloud needs, says nothing after a sleep.
    func testTheDeletesInTheCloudsStopAfterASleep() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let slept = Mutex(Duration.zero)
        let engine = try await old.mac.open { hooks in
            hooks.removalDestination = { settings, _, _ in old.clouds[settings.id].connect() }
            hooks.timeAsleep = { slept.withLock { $0 } }
        }
        try await prepareDeletes(old, engine)
        for cloud in old.clouds.all {
            let once = Once()
            once.set { slept.withLock { $0 += .seconds(3600) } }
            cloud.onDelete { _ in await once.run() }
        }
        _ = await engine.withDestinationsLockHeld { await engine.removeKnownUnlockedCopies() }
        XCTAssertEqual(old.clouds.hot.deletes.count, 1)
        old.mac.clock.advance(days: 9)
        var result = try await engine.removeFromOVH(accessKeyID: "K", secret: "S")
        XCTAssertEqual(result.removed, 1)
        XCTAssertNotNil(result.message)
        // Both go on after a new answer.
        _ = await engine.withDestinationsLockHeld { await engine.removeKnownUnlockedCopies() }
        XCTAssertEqual(old.clouds.hot.deletes.count, 4)
        result = try await engine.removeFromOVH(accessKeyID: "K", secret: "S")
        XCTAssertNil(result.message)
        XCTAssertEqual(old.clouds.cold.deletes.count, 6, "with the two of the old version")
    }

    /// Two purged photos whose files wait in both clouds, and a catalog copy there that knows it.
    private func prepareDeletes(_ old: OldLibrary, _ engine: Engine) async throws {
        for cloud in old.clouds.all { cloud.refuseDeletes(true) }
        let ids = try ["P1010.JPG", "P1012.JPG"].map(old.mac.id)
        try await engine.deleteAssets(ids: ids)
        _ = try await engine.purgeDeleted(ids: ids)
        await engine.runDailyPurgeIfDue()
        try await old.mac.wait("a copy that knows it, and the end of the automatic try") {
            try await old.mac.settle()
            return try await engine.hasTriedToRemove(upTo: engine.catalog.remoteDeletions().compactMap(\.id).max() ?? 0)
        }
        for cloud in old.clouds.all {
            cloud.refuseDeletes(false)
            cloud.forgetLog()
        }
    }
}

extension Engine {
    fileprivate func hasTriedToRemove(upTo last: Int64) -> Bool { recovery.removalTask == nil && recovery.removedUpTo >= last }
}
