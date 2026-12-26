import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// The editing copies in the backup, and a recovery that uses them.
final class SpaceBackupTests: XCTestCase {
    private static let gigabyte: Int64 = 1_000_000_000

    private func here(_ mac: TestMac) throws -> [String] {
        try XCTUnwrap(mac.engine).catalog.allAssets().filter { $0.localPath != nil }.map(\.originalName).sorted()
    }

    private func copies(_ cloud: TestCloud) -> [String] { cloud.names().filter { $0.hasSuffix(RemoteKeys.editingEnding) } }

    // MARK: - In the backup

    /// The third object: encrypted, next to the original, in both places. It never counts for "safe".
    func testTheEditingCopyGoesToBothPlaces() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(limit: nil)
        let asset = try library.mac.asset("A.JPG"), daily = try XCTUnwrap(try library.mac.vault.dailyIdentity())
        for cloud in library.clouds.all {
            XCTAssertEqual(copies(cloud), [RemoteKeys.original(asset).replacingOccurrences(of: ".age", with: ".edit.age")])
            let plain = try Age.decrypt(Data(contentsOf: cloud.file(copies(cloud)[0])), identities: [daily])
            XCTAssertEqual(String(decoding: plain, as: UTF8.self), StandInCopies.text(asset.contentHash))
        }
        // Lost in both places, and the library is as safe as before.
        try library.change("UPDATE uploadJob SET status = 'pending', nextAttemptAt = '2099-01-01 00:00:00.000' WHERE role = 'editing'")
        var status = await engine.status()
        XCTAssertEqual(status.health, .safe)
        XCTAssertEqual(status.pendingUploads, 0)
        // And the other way: with the copies alone nothing is safe.
        try library.change("UPDATE uploadJob SET status = 'verified', nextAttemptAt = NULL WHERE role = 'editing'")
        try library.change("UPDATE uploadJob SET status = 'pending' WHERE role = 'original' AND destinationID = 'cold'")
        status = await engine.status()
        XCTAssertNotEqual(status.health, .safe)
    }

    func testAPurgeTakesTheEditingCopyToo() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        let engine = try await library.open(limit: nil, start: true)
        let id = try library.mac.id("A.JPG"), asset = try library.mac.asset("A.JPG")
        let copy = engine.localCopies.url(asset)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        try await engine.deleteAssets(ids: [id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path), "Recently Deleted can be undone")
        _ = try await engine.purgeDeleted(ids: [id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        let waiting = try await engine.catalog.database.read {
            try String.fetchAll($0, sql: "SELECT DISTINCT remoteKey FROM remoteDeletion ORDER BY remoteKey")
        }
        XCTAssertEqual(Set(waiting), [RemoteKeys.original(asset), RemoteKeys.sidecar(asset), RemoteKeys.editing(asset)])
        try await library.mac.wait("the purge of cloud copy 1") {
            library.clouds.hot.deletes.contains(RemoteKeys.editing(asset))
        }
        // The other photo keeps everything.
        for cloud in library.clouds.all { XCTAssertTrue(copies(cloud).contains(RemoteKeys.editing(try library.mac.asset("B.JPG")))) }
    }

    // MARK: - A new Mac

    private final class Log: Sendable {
        let steps = Mutex<[RecoveryStep]>([])
    }

    /// Runs Fill in on a new Mac with this limit and this free space.
    private func newMac(
        _ library: SpaceLibrary, limit: Int64?, free: Int64 = 500 * gigabyte, log: Log = Log(),
        change: (inout EngineTestHooks) -> Void = { _ in }
    ) async throws -> TestMac {
        let mac = try TestMac(self, clouds: library.clouds, name: "New Mac", clock: library.mac.clock)
        mac.config.originalsLimit = limit
        library.clouds.all.forEach { $0.forgetLog() }
        try await mac.open { hooks in
            hooks.copies = library.copies.maker
            hooks.mayMakeCopies = { true }
            hooks.freeBytes = { _ in free }
            hooks.recoveryStep = { step in log.steps.withLock { $0.append(step) } }
            change(&hooks)
        }
        return mac
    }

    /// First what the user asked for, then the pictures of all photos, then the originals, the newest first.
    func testTheOrderOfFillIn() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG", "D.JPG", "V1.MP4"])
        let engine = try await library.open(limit: nil), now = library.mac.clock.now()
        for (day, name) in library.names.enumerated() {
            try library.change(
                "UPDATE asset SET captureDate = ? WHERE originalName = ?", [Date(timeIntervalSince1970: 1_750_000_000 + 86_400 * Double(day)), name])
        }
        func item(_ name: String, change: (inout RecoveryItem) -> Void = { _ in }) throws {
            var item = RecoveryItem(assetID: try library.mac.id(name), state: .fill)
            change(&item)
            try engine.catalog.saveRecoveryItem(item)
        }
        try item("A.JPG")
        try item("B.JPG") { $0.wantedAt = now }
        try item("C.JPG") { $0.hasCopy = true }
        // Its copy did not come twice: the original is the way.
        try item("D.JPG") { $0.attempts = 2 }
        try item("V1.MP4")
        let order = try engine.catalog.dueRecoveryItems(now: now, limit: 10).map { try engine.catalog.asset(id: $0.assetID)?.originalName }
        XCTAssertEqual(order, ["B.JPG", "A.JPG", "V1.MP4", "D.JPG", "C.JPG"])
    }

    /// Every photo gets its picture, and the originals stop at the limit, the newest first.
    func testFillInBringsThePicturesFirstAndTheOriginalsUpToTheLimit() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG", "D.JPG"])
        let old = try await library.open(limit: nil, start: true)
        // Four days of June: D is the newest.
        for (day, name) in library.names.enumerated() {
            try library.change(
                "UPDATE asset SET captureDate = ? WHERE originalName = ?", [Date(timeIntervalSince1970: 1_750_000_000 + 86_400 * Double(day)), name])
        }
        var recipe = EditRecipe()
        recipe.light.exposure = 0.4
        try await old.saveEdit(assetID: library.mac.id("A.JPG"), recipe: recipe)
        try await old.runCatalogBackup()
        try await library.mac.settle()
        await library.mac.quit()

        let log = Log()
        library.copies.forget()
        let limit = Int64(library.bytes["D.JPG"]!.count + library.bytes["C.JPG"]!.count)
        let mac = try await newMac(library, limit: limit, log: log)
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.settle()
        XCTAssertEqual(try here(mac), ["C.JPG", "D.JPG"])
        let steps = log.steps.withLock { $0 }
        XCTAssertEqual(steps.count { $0 == .copyStored }, 4)
        XCTAssertEqual(steps.count { $0 == .originalStored }, 2)
        // The other two were not even downloaded.
        let originals = library.clouds.all.flatMap(\.downloads).filter { $0.hasPrefix("20") && !$0.hasSuffix(".edit.age") && !$0.hasSuffix(".json.age") }
        XCTAssertEqual(Set(originals), Set(try ["C.JPG", "D.JPG"].map { RemoteKeys.original(try mac.asset($0)) }))
        XCTAssertEqual(library.copies.made, [], "no copy had to be made again")
        let engine = try XCTUnwrap(mac.engine)
        for name in library.names {
            let asset = try mac.asset(name)
            XCTAssertNotNil(engine.localCopies.readyURL(asset), name)
            let file = ImportPipeline.thumbnailURL(root: mac.config.thumbsURL, contentHash: asset.contentHash, tier: .medium)
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), name)
        }
        // The one with the edit shows it.
        let edited = try mac.asset("A.JPG")
        let file = ImportPipeline.thumbnailURL(root: mac.config.thumbsURL, contentHash: edited.contentHash, tier: .medium)
        XCTAssertEqual(try Data(contentsOf: file), StandInCopies.thumbnail(engine.localCopies.url(edited), recipe))
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
        let url = try await engine.originalURL(assetID: XCTUnwrap(edited.id))
        XCTAssertEqual(try Data(contentsOf: url), library.bytes["A.JPG"])
        XCTAssertEqual(library.clouds.all.flatMap(\.deletes), [])
        XCTAssertEqual(library.clouds.all.flatMap(\.uploads).filter { $0.hasPrefix("20") }, [])
    }

    /// Three photos stand before the decision at the same moment: together they stay within the limit, and the newest come.
    func testTheLanesShareTheLimit() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG"])
        try await library.open(limit: nil)
        try datesInOrder(library)
        try await XCTUnwrap(library.mac.engine).runCatalogBackup()
        await library.mac.quit()
        let limit = Int64(library.bytes["B.JPG"]!.count + library.bytes["C.JPG"]!.count)
        let meeting = Meeting(of: Engine.fillLanes)
        let mac = try await newMac(library, limit: limit) { hooks in
            hooks.recoveryStep = { if $0 == .deciding { await meeting.arrive() } }
        }
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.settle()
        let hasMet = await meeting.isComplete
        XCTAssertTrue(hasMet, "every lane was there before the first decision")
        XCTAssertEqual(try here(mac), ["B.JPG", "C.JPG"])
    }

    /// The oldest photo asks first: the room of the newer ones that are due is not for it. Room that they cannot use is.
    func testAnOlderPhotoLeavesTheRoomToTheNewerOnes() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG"])
        let engine = try await library.open(limit: nil), now = library.mac.clock.now(), catalog = engine.catalog
        try datesInOrder(library)
        try library.change("UPDATE asset SET localPath = NULL")
        for name in library.names { try catalog.saveRecoveryItem(RecoveryItem(assetID: library.mac.id(name), state: .fill)) }
        let (a, b, c) = try (library.mac.asset("A.JPG"), library.mac.asset("B.JPG"), library.mac.asset("C.JPG"))
        func used(before asset: Asset, claimed: [SpaceClaims.Amount] = [], limit: Int64) throws -> Int64 {
            try catalog.originalBytes(before: XCTUnwrap(asset.id), claimed: claimed, limit: limit, now: now)
        }
        XCTAssertEqual(try used(before: c, limit: .max), 0)
        XCTAssertEqual(try used(before: b, limit: .max), c.byteSize)
        XCTAssertEqual(try used(before: a, limit: .max), b.byteSize + c.byteSize)
        // C is on its way, and then it is here: it counts once.
        let claim = SpaceClaims.Amount(assetID: c.id, disk: 3 * c.byteSize, originals: c.byteSize)
        XCTAssertEqual(try used(before: a, claimed: [claim], limit: .max), b.byteSize + c.byteSize)
        try library.change("UPDATE asset SET localPath = '/somewhere' WHERE id = ?", [c.id])
        XCTAssertEqual(try used(before: a, claimed: [claim], limit: .max), b.byteSize + c.byteSize)
        XCTAssertEqual(try used(before: a, limit: .max), b.byteSize + c.byteSize)
        // B waits for its next try: nobody holds a place for it.
        try catalog.saveRecoveryItem(RecoveryItem(assetID: XCTUnwrap(b.id), state: .fill, nextAttemptAt: now + 60))
        XCTAssertEqual(try used(before: a, limit: .max), c.byteSize)
        // B does not fit at all.
        try catalog.saveRecoveryItem(RecoveryItem(assetID: XCTUnwrap(b.id), state: .fill))
        try library.change("UPDATE asset SET byteSize = 1000000000 WHERE id = ?", [b.id])
        XCTAssertEqual(try used(before: a, limit: c.byteSize + a.byteSize), c.byteSize)
    }

    /// A.JPG is the oldest photo, and each following name is a day newer.
    private func datesInOrder(_ library: SpaceLibrary) throws {
        for (day, name) in library.names.enumerated() {
            try library.change(
                "UPDATE asset SET captureDate = ? WHERE originalName = ?", [Date(timeIntervalSince1970: 1_750_000_000 + 86_400 * Double(day)), name])
        }
    }

    /// Without a limit every original comes back, as before.
    func testFillInWithoutALimitBringsEverything() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "V1.MP4"])
        let mac = try await newMac(library, limit: nil)
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.settle()
        XCTAssertEqual(try here(mac), ["A.JPG", "V1.MP4"])
        for name in library.names {
            XCTAssertEqual(FileManager.default.contents(atPath: try XCTUnwrap(try mac.asset(name).localPath)), library.bytes[name])
        }
    }

    /// Over the limit, a photo that one place lacks or has damaged comes to this Mac and stays: it must go to that place
    /// again.
    func testOverTheLimitOnlySafeOriginalsStayInTheBackup() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG"])
        try await library.open(limit: nil)
        try library.clouds.cold.remove(RemoteKeys.original(library.mac.asset("A.JPG")))
        try library.clouds.hot.damage(RemoteKeys.original(library.mac.asset("B.JPG")))
        await library.mac.quit()
        let stored = Mutex<[String]>([])
        let box = Mutex<Catalog?>(nil)
        let mac = try await newMac(library, limit: 0) { hooks in
            hooks.recoveryStep = { step in
                guard step == .originalStored, let catalog = box.withLock({ $0 }) else { return }
                let names = try catalog.allAssets().filter { $0.localPath != nil }.map(\.originalName)
                stored.withLock { $0 += names }
            }
        }
        box.withLock { $0 = mac.engine?.catalog }
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.settle()
        XCTAssertEqual(Set(stored.withLock { $0 }), ["A.JPG", "B.JPG"])
        let engine = try XCTUnwrap(mac.engine)
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        for name in library.names {
            let jobs = try engine.catalog.jobs(assetID: mac.id(name)).filter { $0.status == .verified }
            for id in ["hot", "cold"] { XCTAssertNotNil(StagingStore.completePair(jobs, destination: id), "\(name) \(id)") }
        }
    }

    /// While a place does not answer, no photo is called finished without its original.
    func testOverTheLimitWithAPlaceThatDoesNotAnswer() async throws {
        let library = try await SpaceLibrary(self)
        let mac = try await newMac(library, limit: 0)
        let engine = try XCTUnwrap(mac.engine)
        let found = try await engine.findLibrary(key: .passphrase(SpaceLibrary.passphrase))
        library.clouds.cold.isDown = true
        try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
        try await mac.wait("the picture") { try engine.catalog.recoveryItem(assetID: mac.id("A.JPG"))?.hasCopy == true }
        try await Task.sleep(for: .seconds(1))
        let item = try XCTUnwrap(try engine.catalog.recoveryItem(assetID: mac.id("A.JPG")))
        XCTAssertEqual(item.state, .fill)
        XCTAssertNil(try mac.asset("A.JPG").localPath)
        library.clouds.cold.isDown = false
        mac.clock.advance(days: 0.1)
        try await mac.settle()
        XCTAssertEqual(try here(mac), [])
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
    }

    /// A video has no small copy in the backup: it is made from the original that Fill in downloaded, before that goes. One
    /// that cannot be made keeps its original here, also over the limit.
    func testAVideoOverTheLimit() async throws {
        let library = try await SpaceLibrary(self, names: ["V1.MP4", "V2.MP4"])
        library.copies.fail("V2.MP4", with: VideoCopyError.cannotMake("a strange video"))
        let mac = try await newMac(library, limit: 0)
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.settle()
        XCTAssertEqual(try here(mac), ["V2.MP4"])
        let engine = try XCTUnwrap(mac.engine)
        XCTAssertNotNil(engine.localCopies.readyURL(try mac.asset("V1.MP4")))
        XCTAssertEqual(library.copies.mostAtOnce, 1)
        XCTAssertEqual(FileManager.default.contents(atPath: try XCTUnwrap(try mac.asset("V2.MP4").localPath)), library.bytes["V2.MP4"])
    }

    /// A copy that is damaged in both clouds: the original comes instead, and the clouds get a new copy.
    func testADamagedEditingCopyInTheBackup() async throws {
        let library = try await SpaceLibrary(self)
        for cloud in library.clouds.all { try cloud.damage(copies(cloud)[0]) }
        let mac = try await newMac(library, limit: nil)
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.settle()
        XCTAssertEqual(try here(mac), ["A.JPG"])
        let engine = try XCTUnwrap(mac.engine)
        try await mac.wait("new editing copies") {
            try engine.catalog.jobs(assetID: mac.id("A.JPG")).filter { $0.role == .editing && $0.status == .verified }.count == 2
        }
        let daily = try XCTUnwrap(try mac.vault.dailyIdentity())
        for cloud in library.clouds.all {
            let good = copies(cloud).filter { (try? Age.decrypt(Data(contentsOf: cloud.file($0)), identities: [daily])) != nil }
            XCTAssertEqual(good.count, 1, cloud.id)
        }
        XCTAssertEqual(library.clouds.all.flatMap(\.deletes), [])
    }

    /// The Mac stops when a photo has its copy and not its original: the next start goes on with the original.
    func testAStopBetweenTheCopyAndTheOriginal() async throws {
        let library = try await SpaceLibrary(self)
        for cloud in library.clouds.all { cloud.refuseDownloads { $0.hasPrefix("20") && !$0.hasSuffix(".edit.age") && !$0.hasSuffix(".json.age") } }
        let mac = try await newMac(library, limit: nil)
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.wait("the picture") { try mac.engine?.catalog.recoveryItem(assetID: mac.id("A.JPG"))?.hasCopy == true }
        await mac.quit()
        for cloud in library.clouds.all { cloud.refuseDownloads(nil) }
        mac.clock.advance(days: 0.1)
        library.clouds.all.forEach { $0.forgetLog() }
        try await mac.open { $0.copies = library.copies.maker; $0.mayMakeCopies = { true } }
        try await mac.settle()
        XCTAssertEqual(try here(mac), ["A.JPG"])
        XCTAssertEqual(FileManager.default.contents(atPath: try XCTUnwrap(try mac.asset("A.JPG").localPath)), library.bytes["A.JPG"])
        XCTAssertEqual(library.clouds.all.flatMap(\.downloads).filter { $0.hasSuffix(".edit.age") }, [], "the copy is here already")
    }
}
