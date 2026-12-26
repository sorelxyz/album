import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// The space rule, the editing copies and a recovery together: what one of them alone does not show.
final class SpaceAfterRecoveryTests: XCTestCase {
    private func here(_ mac: TestMac) throws -> [String] {
        try XCTUnwrap(mac.engine).catalog.allAssets().filter { $0.localPath != nil }.map(\.originalName).sorted()
    }

    private static func isOriginal(_ key: String) -> Bool {
        key.hasPrefix("20") && !key.hasSuffix(RemoteKeys.editingEnding) && !key.hasSuffix(".json.age")
    }

    private func assertStays(
        _ library: SpaceLibrary, _ wanted: StayReason, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let engine = try XCTUnwrap(library.mac.engine), path = try library.mac.asset("A.JPG").localPath
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, wanted, file: file, line: line)
        try library.assertStays(at: path, file: file, line: line)
        XCTAssertEqual(try engine.catalog.leavingOriginals().count, 0, file: file, line: line)
    }

    private func assertLeaves(_ library: SpaceLibrary, file: StaticString = #filePath, line: UInt = #line) async throws {
        let path = try library.path()
        let reason = await library.mac.engine?.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertNil(reason, file: file, line: line)
        try library.assertGone(from: path, file: file, line: line)
    }

    // MARK: - The conditions of a removal

    /// This Mac can have been off for weeks, and another one can have the library now: a place says so first.
    func testNothingLeavesBeforeAPlaceSaidWhoIsActive() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(asksWhoIsActive: false)
        try await assertStays(library, .blocked(.activeMacNotKnown))
        library.clouds.all.forEach { $0.isDown = true }
        await engine.readLibraryInformation()
        try await assertStays(library, .blocked(.activeMacNotKnown))
        library.clouds.all.forEach { $0.isDown = false }
        await engine.readLibraryInformation()
        try await assertLeaves(library)
    }

    func testAnAnswerFromBeforeASleepIsTooOld() async throws {
        let library = try await SpaceLibrary(self)
        let asleep = Mutex(Duration.zero), sleepsAtTheEnd = Mutex(false)
        let engine = try await library.open(change: { hooks in
            hooks.timeAsleep = { asleep.withLock { $0 } }
            hooks.removalStep = { step in
                // Also in the middle of a removal: every answer of the places is older than the sleep.
                if step == .placesConfirmed, sleepsAtTheEnd.withLock({ $0 }) { asleep.withLock { $0 += .seconds(3600) } }
            }
        })
        asleep.withLock { $0 = .seconds(3600) }
        try await assertStays(library, .blocked(.activeMacNotKnown))
        await engine.readLibraryInformation()
        sleepsAtTheEnd.withLock { $0 = true }
        try await assertStays(library, .blocked(.activeMacNotKnown))
        sleepsAtTheEnd.withLock { $0 = false }
        await engine.readLibraryInformation()
        try await assertLeaves(library)
    }

    /// This Mac still has to say in a cloud that it is the active one: another Mac can have taken the library before.
    func testNothingLeavesWithAnOpenClaim() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        try library.change("UPDATE libraryInfo SET claimName = '000009-abcd'")
        try await assertStays(library, .blocked(.activeMacNotKnown))
        try library.change("UPDATE libraryInfo SET claimName = NULL, mustClaim = 1")
        try await assertStays(library, .blocked(.activeMacNotKnown))
        try library.change("UPDATE libraryInfo SET mustClaim = 0")
        try await assertLeaves(library)
    }

    /// A photo whose file is in no place that can be read now: while it waits, no other original goes. It is asked again in the
    /// moment of the removal.
    func testNothingLeavesWhileAPhotoWaits() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        let database = Mutex<Catalog?>(nil), comesInBetween = Mutex(false)
        let waiting = RecoveryItem(assetID: try XCTUnwrap(library.mac.savedAsset("B.JPG").id), state: .waiting, reason: .archived)
        let engine = try await library.open(change: { hooks in
            hooks.removalStep = { step in
                if step == .placesConfirmed, comesInBetween.withLock({ $0 }) { try database.withLock { $0 }?.saveRecoveryItem(waiting) }
            }
        })
        database.withLock { $0 = engine.catalog }
        try engine.catalog.saveRecoveryItem(waiting)
        try await assertStays(library, .blocked(.photosWait))
        try library.change("DELETE FROM recoveryItem")
        comesInBetween.withLock { $0 = true }
        try await assertStays(library, .blocked(.photosWait))
        comesInBetween.withLock { $0 = false }
        try library.change("DELETE FROM recoveryItem")
        try await assertLeaves(library)
    }

    /// The originals on this Mac are over the limit, and a recovery has no room for more of them. The removal makes the room: each one
    /// must not wait for the other.
    func testARecoveryThatWaitsForSpaceDoesNotStopTheRemoval() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG"])
        let engine = try await library.open()
        let (b, c) = try (library.mac.id("B.JPG"), library.mac.id("C.JPG"))
        try engine.catalog.saveRecoveryItem(RecoveryItem(assetID: b, state: .fill))
        try await assertStays(library, .blocked(.recovering))
        var waits = RecoveryItem(assetID: b, state: .fill)
        waits.needsSpace = true
        try engine.catalog.saveRecoveryItem(waits)
        try engine.catalog.saveRecoveryItem(RecoveryItem(assetID: c, state: .check))
        try await assertStays(library, .blocked(.recovering))
        try library.change("DELETE FROM recoveryItem WHERE assetID = ?", [c])
        try await assertLeaves(library)
        // Every other condition holds as before, also for the photo that waits.
        let path = try library.path("B.JPG")
        let reason = await engine.removeOriginal(assetID: b)
        XCTAssertEqual(reason, .recovering)
        try library.assertStays("B.JPG", at: path)
        waits.state = .waiting
        waits.reason = .archived
        try engine.catalog.saveRecoveryItem(waits)
        let blocked = await engine.removeOriginal(assetID: c)
        XCTAssertEqual(blocked, .blocked(.photosWait))
        try library.assertStays("C.JPG")
    }

    /// Cloud copy 2 has the photo, and does not say who the active Mac is. Another Mac can have said it only there.
    func testEveryPlaceSaysWhoIsActive() async throws {
        let library = try await SpaceLibrary(self)
        library.clouds.cold.refuseLists { $0.hasPrefix("library/") }
        let engine = try await library.open()
        let place = try XCTUnwrap(library.mac.config.destinations.last).placeName
        try await assertStays(library, .blocked(.noAnswer(place: place)))
        library.clouds.cold.refuseLists(nil)
        await engine.readLibraryInformation()
        try await assertLeaves(library)
    }

    /// Album starts without a network. When a place answers, the originals leave without another reason to look.
    func testTheRemovalGoesOnWhenAPlaceAnswers() async throws {
        let library = try await SpaceLibrary(self)
        let path = try XCTUnwrap(library.mac.savedAsset("A.JPG").localPath)
        library.clouds.all.forEach { $0.isDown = true }
        let engine = try await library.open(start: true, asksWhoIsActive: false)
        try await library.mac.wait("the reason") { await engine.spaceStatus().blockedReason == SpaceBlock.activeMacNotKnown.message }
        try library.assertStays(at: path)
        library.clouds.all.forEach { $0.isDown = false }
        // Long enough for the next question, and much less than the hour of the next pass.
        library.mac.clock.advance(days: 0.02)
        try await library.mac.wait("the original to leave") { try self.here(library.mac) == [] }
        try library.assertGone(from: path)
    }

    // MARK: - Fill in

    private func newMac(
        _ library: SpaceLibrary, limit: Int64?, configure: (inout EngineConfig) -> Void = { _ in },
        change: (inout EngineTestHooks) -> Void = { _ in }
    ) async throws -> TestMac {
        let mac = try TestMac(self, clouds: library.clouds, name: "New Mac", clock: library.mac.clock)
        mac.config.originalsLimit = limit
        configure(&mac.config)
        library.clouds.all.forEach { $0.forgetLog() }
        try await mac.open { hooks in
            hooks.copies = library.copies.maker
            hooks.mayMakeCopies = { true }
            hooks.freeBytes = { _ in 500_000_000_000 }
            change(&hooks)
        }
        return mac
    }

    private func assertPicture(_ name: String, _ mac: TestMac, file: StaticString = #filePath, line: UInt = #line) throws {
        let asset = try mac.asset(name)
        XCTAssertNotNil(mac.engine?.localCopies.readyURL(asset), "\(name) has no small copy", file: file, line: line)
        let url = ImportPipeline.thumbnailURL(root: mac.config.thumbsURL, contentHash: asset.contentHash, tier: .medium)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(name) has no thumbnail", file: file, line: line)
    }

    /// The original is only in the archive, where it needs hours. The photo is in the grid all the same: its editing copy is
    /// stored so that it can be read at once.
    func testAPhotoThatWaitsForTheArchiveHasItsPicture() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        let key = try RemoteKeys.original(library.mac.savedAsset("A.JPG"))
        try library.clouds.hot.remove(key)
        try library.clouds.hot.remove(key.replacingOccurrences(of: ".age", with: RemoteKeys.editingEnding))
        let mac = try await newMac(library, limit: nil, configure: { $0.destinations[1].storageClass = "DEEP_ARCHIVE" })
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.settle()
        XCTAssertEqual(try here(mac), ["B.JPG"])
        try assertPicture("A.JPG", mac)
        let engine = try XCTUnwrap(mac.engine)
        let item = try XCTUnwrap(engine.catalog.recoveryItem(assetID: mac.id("A.JPG")))
        XCTAssertEqual(item.state, .waiting)
        XCTAssertEqual(item.reason, .archived, "its editing copy in the archive is not its original")
        let status = await engine.status()
        XCTAssertEqual(status.health, .attention(Engine.waitingMessage(archived: 1)))
        XCTAssertFalse(library.clouds.cold.downloads.contains(key))
        // And this Mac keeps every original.
        let block = await engine.spaceBlock()
        XCTAssertEqual(block, .photosWait)
    }

    /// The grid hears of a picture as soon as it came from an editing copy, long before the original.
    func testTheGridHearsOfAPictureFromAnEditingCopy() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        library.clouds.all.forEach { $0.refuseDownloads(Self.isOriginal) }
        let mac = try await newMac(library, limit: nil)
        let engine = try XCTUnwrap(mac.engine), shown = Mutex<Set<String>>([])
        let stream = engine.events()
        let events = Task {
            for await case .thumbnailsChanged(let hashes) in stream { shown.withLock { $0.formUnion(hashes) } }
        }
        defer { events.cancel() }
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        let hashes = Set(try engine.catalog.allAssets().map(\.contentHash))
        try await mac.wait("every picture") { shown.withLock { $0.isSuperset(of: hashes) } }
        XCTAssertEqual(try here(mac), [])
        library.clouds.all.forEach { $0.refuseDownloads(nil) }
        mac.clock.advance(days: 0.1)
        try await mac.settle()
        XCTAssertEqual(try here(mac), ["A.JPG", "B.JPG"])
    }

    /// Right after a recovery no cloud says yet that this Mac is the active one. Over the limit a photo has its picture then, and
    /// waits: its original is not called safe, and it is not downloaded for nothing.
    func testOverTheLimitAPhotoWaitsForTheActiveMac() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "V1.MP4"])
        library.clouds.all.forEach { $0.holdUploads { $0.hasPrefix("library/") } }
        let mac = try await newMac(library, limit: 0)
        let engine = try XCTUnwrap(mac.engine)
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.wait("the pictures") {
            try ["A.JPG", "V1.MP4"].allSatisfy { engine.localCopies.readyURL(try mac.asset($0)) != nil }
        }
        // Some tries later.
        for _ in 0..<3 {
            mac.clock.advance(days: 0.001)
            try await Task.sleep(for: .milliseconds(300))
        }
        let items = try engine.catalog.recoveryItems()
        XCTAssertEqual(items.values.map(\.state), [.fill, .fill])
        XCTAssertEqual(items.values.map(\.attempts), [0, 0], "waiting is no failure")
        XCTAssertEqual(try here(mac), [])
        library.clouds.all.forEach { $0.holdUploads(nil) }
        mac.clock.advance(days: 0.1)
        try await mac.settle()
        XCTAssertEqual(try here(mac), [])
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
        // The video has no editing copy in the backup: one download of its original made it.
        let downloads = library.clouds.all.flatMap(\.downloads).filter(Self.isOriginal)
        XCTAssertEqual(downloads, [try RemoteKeys.original(mac.asset("V1.MP4"))])
    }

    /// Below the floor with an editing copy in the backup: the photo is finished and no original was downloaded.
    func testBelowTheFloorTheEditingCopyIsEnough() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        let mac = try await newMac(library, limit: nil, change: { $0.freeBytes = { _ in 19_000_000_000 } })
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.settle()
        XCTAssertEqual(try here(mac), [])
        for name in library.names { try assertPicture(name, mac) }
        XCTAssertEqual(library.clouds.all.flatMap(\.downloads).filter(Self.isOriginal), [])
        let health = await mac.engine?.status().health
        XCTAssertEqual(health, .safe)
        XCTAssertEqual(library.clouds.all.flatMap(\.deletes), [])
    }

    // MARK: - Editing copies are no part of the backup

    /// One place cut the editing copy off, the other lost it. Nobody calls that a problem of the backup, no photo waits or goes up
    /// again, and both places get the copy again.
    func testAnEditingCopyThatIsCutOffOrMissing() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG"])
        let key = try RemoteKeys.editing(library.mac.savedAsset("A.JPG"))
        try library.clouds.hot.cut(key)
        try library.clouds.cold.remove(key)
        let mac = try await newMac(library, limit: nil)
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.settle()
        let engine = try XCTUnwrap(mac.engine)
        XCTAssertEqual(try here(mac), ["A.JPG"])
        let message = await engine.recoveryStatus().message
        XCTAssertNil(message)
        try await mac.wait("new editing copies") {
            try engine.catalog.jobs(assetID: mac.id("A.JPG")).filter { $0.role == .editing && $0.status == .verified }.count == 2
        }
        let rows = try engine.catalog.jobs(assetID: mac.id("A.JPG"))
        XCTAssertEqual(rows.count { $0.role != .editing && $0.status == .verified }, 4)
        XCTAssertEqual(rows.count { $0.role == .editing && $0.status == .retired }, 2)
        let uploads = library.clouds.all.flatMap(\.uploads).filter { $0.hasPrefix("20") }
        XCTAssertEqual(uploads.count, 2)
        XCTAssertTrue(uploads.allSatisfy { $0.hasSuffix(RemoteKeys.editingEnding) }, "\(uploads)")
        let result = try await engine.testRecovery(key: .passphrase(SpaceLibrary.passphrase))
        XCTAssertTrue(result.ok, "\(result.problems)")
        XCTAssertEqual(library.clouds.all.flatMap(\.deletes), [])
    }

    /// Test recovery says nothing about an editing copy that is cut off: Album makes it again.
    func testACutEditingCopyIsNoProblemOfTheTest() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG"])
        let engine = try await library.open(limit: nil)
        try library.clouds.hot.cut(try RemoteKeys.editing(library.mac.savedAsset("A.JPG")))
        let result = try await engine.testRecovery(key: .passphrase(SpaceLibrary.passphrase))
        XCTAssertTrue(result.ok, "\(result.problems)")
        XCTAssertEqual(result.problems, [])
    }

    /// Only an editing copy is left of a photo in one place: that is not the photo. It goes there again.
    func testAnEditingCopyAloneIsNotThePhoto() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG"])
        let asset = try library.mac.savedAsset("A.JPG")
        try library.clouds.cold.remove(RemoteKeys.original(asset))
        try library.clouds.cold.remove(RemoteKeys.sidecar(asset))
        let mac = try await newMac(library, limit: 0)
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        let engine = try XCTUnwrap(mac.engine)
        try await mac.wait("the photo in both places") { await engine.status().health == .safe }
        XCTAssertEqual(library.clouds.cold.uploads.count { $0.hasPrefix("20") && !$0.hasSuffix(RemoteKeys.editingEnding) }, 2)
        XCTAssertNotNil(StagingStore.completePair(
            try engine.catalog.jobs(assetID: mac.id("A.JPG")).filter { $0.status == .verified }, destination: "cold"))
    }

    /// The status that is asked with this catalog waits for the last photo of the recovery. The engine's own calls do not.
    @TaskLocal private static var waitsForPhoto: Catalog?

    /// The status reads three things one after the other, and waits for the workers between them. A photo that comes back in
    /// that moment has its uploads among the waiting ones, and is open no more: the library is not safe for that.
    func testAPhotoThatEndsDuringTheStatusIsNotSafeYet() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG"])
        let asset = try library.mac.savedAsset("A.JPG"), cold = library.clouds.cold
        for key in [RemoteKeys.original(asset), RemoteKeys.sidecar(asset)] { try cold.remove(key) }
        let mayEnd = Mutex(false)
        let mac = try await newMac(library, limit: 0, change: { hooks in
            hooks.recoveryStep = { step in
                while step == .deciding, !mayEnd.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
            }
            hooks.duringStatus = {
                guard let catalog = Self.waitsForPhoto else { return }
                mayEnd.withLock { $0 = true }
                while let counts = try? catalog.recoveryCounts(), counts.open > 0 { try? await Task.sleep(for: .milliseconds(5)) }
            }
        })
        cold.holdUploads { $0.hasPrefix("20") && !$0.hasSuffix(RemoteKeys.editingEnding) }
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        let engine = try XCTUnwrap(mac.engine)
        try await mac.wait("everything but the photo") {
            let hasCopy = try engine.catalog.allJobs().contains { $0.role == .snapshot && $0.status == .verified }
            return await engine.status().pendingUploads == 0 && hasCopy
        }
        let before = await engine.status()
        XCTAssertEqual(before.health, .backingUp, "the photo is still on its way")

        let status = await Self.$waitsForPhoto.withValue(engine.catalog) { await engine.status() }
        XCTAssertEqual(status.health, .backingUp, "one place does not have the photo")
        XCTAssertEqual(try engine.catalog.recoveryCounts().open, 0)
        XCTAssertFalse(try engine.catalog.isFullyBackedUp(assetID: mac.id("A.JPG"), destinationIDs: ["hot", "cold"]))
        cold.holdUploads(nil)
        try await engine.setUploadsPaused(false)
        try await mac.wait("the photo in both places") { await engine.status().health == .safe }
        XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: mac.id("A.JPG"), destinationIDs: ["hot", "cold"]))
    }

    /// The first pair arrives while a new one waits: the new pair is retired, and an editing copy with the same name is not. An
    /// editing copy at another place is no first pair.
    func testAnEditingCopyIsNoPartOfAPair() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG"])
        let catalog = try await library.open(limit: nil).catalog, id = try library.mac.id("A.JPG"), now = library.mac.clock.now()
        func row(_ role: ObjectRole, _ name: String, _ ending: String, _ place: String, _ status: UploadStatus) -> UploadJob {
            UploadJob(
                assetID: id, role: role, destinationID: place, remoteKey: name + ending, localFile: "", byteCount: 10,
                sha256Hex: "aa", crc64: 1, status: status)
        }
        func put(_ rows: [UploadJob]) throws -> [UploadJob] {
            try catalog.database.write { db in
                try db.execute(sql: "DELETE FROM uploadJob WHERE assetID = ?", arguments: [id])
                return try rows.map { try $0.inserted(db) }
            }
        }
        let (first, new) = ("2025/06/first", "2025/06/new")
        let rows = try put([
            row(.original, first, ".age", "hot", .verified), row(.sidecar, first, ".json.age", "hot", .verified),
            row(.editing, "2025/06/other", RemoteKeys.editingEnding, "hot", .verified),
            row(.original, new, ".age", "cold", .pending), row(.sidecar, new, ".json.age", "cold", .pending),
            row(.editing, new, RemoteKeys.editingEnding, "cold", .pending),
        ])
        XCTAssertEqual(try catalog.pairsElsewhere(than: rows[3]).map { EarlierPair.name($0.original) }, [first])
        let place = library.clouds.cold.connect(), timings = EngineTestHooks().watchdog
        let copyIsTaken = await EarlierPair.take(insteadOf: rows[5], catalog: catalog, destination: place, timings: timings, now: now)
        XCTAssertFalse(copyIsTaken, "an editing copy has no earlier pair")
        XCTAssertTrue(try catalog.take(try XCTUnwrap(catalog.pairsElsewhere(than: rows[3]).first), insteadOf: rows[3], now: now))
        let after = try catalog.jobs(assetID: id).filter { $0.destinationID == "cold" }
        XCTAssertEqual(after.first { $0.role == .editing }?.status, .pending, "it still goes up")
        XCTAssertEqual(after.filter { $0.remoteKey.hasPrefix(new) && $0.role != .editing }.map(\.status), [.retired, .retired])
        XCTAssertEqual(after.filter { $0.remoteKey.hasPrefix(first) }.count, 2)
    }

    /// The question about an earlier pair holds a lane of the uploads. A place that does not answer is asked once and for a short time.
    func testAnEarlierPairIsNotWaitedForLong() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG"])
        let catalog = try await library.open(limit: nil).catalog, id = try library.mac.id("A.JPG"), now = library.mac.clock.now()
        let rows = try await catalog.database.write { db in
            try db.execute(sql: "DELETE FROM uploadJob WHERE assetID = ?", arguments: [id])
            return try [("first", "hot"), ("second", "hot"), ("new", "cold")].flatMap { name, place in
                try [(ObjectRole.original, ".age"), (.sidecar, ".json.age")].map { role, ending in
                    try UploadJob(
                        assetID: id, role: role, destinationID: place, remoteKey: "2025/06/" + name + ending, localFile: "", byteCount: 10,
                        sha256Hex: "aa", crc64: 1, status: place == "hot" ? .verified : .pending).inserted(db)
                }
            }
        }
        let timings = WatchdogTimings(firstByte: .milliseconds(100), stall: .milliseconds(200), tick: .milliseconds(20))
        let cloud = library.clouds.cold
        cloud.hangs = true
        let isTaken = await EarlierPair.take(insteadOf: rows[4], catalog: catalog, destination: cloud.connect(), timings: timings, now: now)
        cloud.hangs = false
        XCTAssertFalse(isTaken)
        XCTAssertEqual(cloud.hung, 1)
        XCTAssertEqual(EarlierPair.limit(.standard, bytes: 5_000_000_000, readsFiles: false), .seconds(15))
        XCTAssertEqual(EarlierPair.limit(.standard, bytes: 5_000_000_000, readsFiles: true), .seconds(215))
    }

    // MARK: - The tables of the old Mac

    /// What the new Mac does with the later tables: no small copy is here, no removal goes on, and every link is there.
    func testTheCatalogOfTheOldMacIsCleared() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG"])
        let catalog = try await library.open(limit: nil).catalog, id = try library.mac.id("A.JPG"), now = library.mac.clock.now()
        XCTAssertNotNil(try catalog.localCopy(assetID: id))
        try await catalog.database.write { db in
            try db.execute(sql: "INSERT INTO leavingOriginal (assetID, path, startedAt) VALUES (?, '/old', ?)", arguments: [id, now])
        }
        try catalog.noteDamagedOriginal(assetID: id, now: now)
        _ = try catalog.clearOldMac(now: now)
        XCTAssertNil(try catalog.localCopy(assetID: id))
        XCTAssertEqual(try catalog.leavingOriginals().count, 0)
        for table in ["localCopy", "leavingOriginal", "damagedOriginal"] {
            let count = try await catalog.database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") }
            XCTAssertEqual(count, 0, table)
        }
        let jobs = try catalog.jobs(assetID: id).filter { $0.role == .editing }
        XCTAssertEqual(jobs.map(\.status), [.unchecked, .unchecked], "its editing copies are in the clouds")
    }
}

private extension TestMac {
    /// A photo in the catalog of this Mac while Album is closed.
    func savedAsset(_ name: String) throws -> Asset {
        try XCTUnwrap(try Catalog.openReadOnly(path: config.catalogURL).allAssets().first { $0.originalName == name }, name)
    }
}
