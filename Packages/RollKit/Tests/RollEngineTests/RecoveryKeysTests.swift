import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// The keys in Settings: a new passphrase, the check of the paper key, and what the backup keeps of them.
final class RecoveryKeysTests: XCTestCase {
    private func passphraseCopy(_ old: OldLibrary, _ number: Int) throws -> String {
        KeyObjects.passphraseCopy(recipient: try old.daily.recipient.bech32, number: number)
    }

    /// A new passphrase makes a new object in both clouds, also when there was no network at that moment. The old one goes
    /// from cloud copy 1, and stays in cloud copy 2 until the user removes it with a key that may delete.
    func testANewPassphrase() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (first, second) = try (passphraseCopy(old, 1), passphraseCopy(old, 2))
        let photos = try old.clouds.all.map { try $0.objects().filter { $0.key != first } }
        let mac = old.mac
        for cloud in old.clouds.all { cloud.isDown = true }
        let engine = try await mac.open { hooks in
            hooks.removalDestination = { settings, _, _ in old.clouds[settings.id].connect() }
        }
        try await engine.changePassphrase("Ein neuer Satz für später")
        var status = await engine.keysStatus()
        XCTAssertNotNil(status.passphraseSetAt)
        // The object that worked until now is not touched before the new one is there.
        for cloud in old.clouds.all { cloud.holdUploads { $0 == second } }
        for cloud in old.clouds.all { cloud.isDown = false }
        try await Task.sleep(for: .seconds(1))
        await engine.tendLibrary()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        XCTAssertEqual(old.clouds.hot.names(first), [first])

        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        try await mac.wait("the new copy in both clouds") { old.clouds.all.allSatisfy { !$0.names(second).isEmpty } }
        try await mac.wait("the end of the old one in cloud copy 1") { old.clouds.hot.names(first).isEmpty }
        XCTAssertEqual(old.clouds.hot.deletes, [first])
        XCTAssertEqual(old.clouds.cold.deletes, [])
        XCTAssertEqual(old.clouds.cold.names(first), [first], "cloud copy 2 keeps it until the user removes it")

        // Cloud copy 2: with the key that the user pastes, together with purged photos.
        mac.clock.advance(days: 9)
        try await mac.settle()
        let waiting = await engine.ovhRemovalStatus()
        XCTAssertEqual(waiting.ready, 3, "the purged photo of the fixture and the old passphrase")
        let removal = try await engine.removeFromOVH(accessKeyID: "K", secret: "S")
        XCTAssertEqual(removal.removed, 3, "\(removal)")
        XCTAssertEqual(old.clouds.cold.names("keys/daily-identity-"), [second])
        // Nothing else about the photos changed.
        for (cloud, objects) in zip(old.clouds.all, photos) {
            let now = try cloud.objects()
            for (name, digest) in objects where !cloud.deletes.contains(name) { XCTAssertEqual(now[name], digest, name) }
        }
        XCTAssertEqual(old.clouds.cold.uploads.filter { $0.hasPrefix("20") }, [])

        // The new passphrase opens the backup on a new Mac, and the old one does not.
        await mac.quit()
        let new = try old.newMac(self)
        let newEngine = try await new.open()
        do {
            _ = try await newEngine.findLibrary(key: old.passphrase)
            XCTFail("the old passphrase is gone from both clouds")
        } catch { XCTAssertEqual(error as? EngineError, .passphraseDoesNotMatch) }
        try await new.recover(.passphrase("Ein neuer Satz für später"))
        try await new.settle()
        XCTAssertEqual(try new.names(), OldLibrary.names)
        // And a second change counts on from there.
        try await newEngine.changePassphrase("third one")
        try await new.wait("the third copy") { old.clouds.all.allSatisfy { cloud in (try? !cloud.names(self.passphraseCopy(old, 3)).isEmpty) == true } }
        try await new.wait("the third one is set") { await newEngine.keysStatus().passphraseSetAt != nil }
        status = await newEngine.keysStatus()
        XCTAssertNil(status.newPassphraseSince)
    }

    /// Album says that a new passphrase is set when a recovery can use it in every place that answers, and not when it was typed.
    func testANewPassphraseIsSetWhenItsCopyWasReadBack() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (first, second) = try (passphraseCopy(old, 1), passphraseCopy(old, 2))
        let engine = try await old.mac.open()
        try await old.mac.settle()
        let before = await engine.keysStatus().passphraseSetAt
        old.clouds.cold.holdUploads { $0 == second }
        old.mac.clock.advance(days: 1)
        let typedAt = old.mac.clock.now()
        try await engine.changePassphrase("second")
        // Checked by its upload too: a file that is wrong before that is one of somebody else, and Album makes the next number.
        try await old.mac.wait("the copy in cloud copy 1") {
            try engine.catalog.jobs(destinationID: "hot", role: .key).contains { $0.remoteKey == second && $0.status == .verified }
        }
        let good = try Data(contentsOf: old.clouds.hot.file(second))
        // Cloud copy 2 answers and does not have it. Then it has it, and the copy in cloud copy 1 does not open any more.
        try old.clouds.hot.damage(second)
        await engine.tendLibrary()
        old.clouds.cold.holdUploads(nil)
        old.mac.clock.advance(days: 0.1)
        try await old.mac.wait("the copy in cloud copy 2") { !old.clouds.cold.names(second).isEmpty }
        try await old.mac.settle()
        await engine.tendLibrary()
        var status = await engine.keysStatus()
        XCTAssertEqual(status.passphraseSetAt, before)
        let since = try XCTUnwrap(status.newPassphraseSince)
        XCTAssertEqual(since.timeIntervalSince(typedAt), 0, accuracy: 60)
        XCTAssertEqual(old.clouds.hot.names(first), [first], "the old copy stays until then")

        try good.write(to: old.clouds.hot.file(second))
        // A place that is away is not waited for.
        old.clouds.cold.isDown = true
        await engine.tendLibrary()
        status = await engine.keysStatus()
        XCTAssertEqual(status.passphraseSetAt, since)
        XCTAssertNil(status.newPassphraseSince)
    }

    /// Somebody put a file under the largest number. The next copy does not go on from there: its name would not be one of a key.
    func testTheLargestNumberIsNoReasonToGoOn() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let recipient = try old.daily.recipient.bech32
        let junk = [
            KeyObjects.passphraseCopy(recipient: recipient, number: KeyObjects.largestNumber),
            KeyObjects.paperCopy(recipient: recipient, number: KeyObjects.largestNumber),
        ]
        for name in junk { try Data(repeating: 7, count: 300).write(to: old.clouds.hot.file(name)) }
        let new = try old.newMac(self)
        var engine = try await new.open()
        try await new.recover(old.paperKey)
        try await new.settle()
        try await engine.changePassphrase("mine now")
        try await new.wait("the new passphrase is set") { await engine.keysStatus().newPassphraseSince == nil }
        // The paper key gets a new copy too, next to the largest number.
        for cloud in old.clouds.all {
            for name in cloud.names(KeyObjects.paperPrefix) where !junk.contains(name) { try cloud.remove(name) }
        }
        do {
            _ = try await engine.checkPaperKey(old.keys.recovery)
            XCTFail("no copy opens")
        } catch EngineError.paperKeyNotChecked {}
        try await new.wait("a copy for the paper key") {
            old.clouds.all.allSatisfy { cloud in cloud.names(KeyObjects.paperPrefix).contains { !junk.contains($0) } }
        }
        try await new.settle()
        engine = try await new.open()
        try await new.settle()
        let pause = await engine.backupProgress().pause
        XCTAssertNil(pause)
        for cloud in old.clouds.all {
            for name in cloud.names(KeyGuard.prefix) { XCTAssertFalse(KeyObjects.isForeign(name, recipient: recipient), name) }
        }
        let check = try await engine.checkPaperKey(old.keys.recovery)
        XCTAssertTrue(check.isRight)
        await new.quit()
        let third = try old.newMac(self, name: "Third Mac")
        try await third.open()
        try await third.recover(.passphrase("mine now"))
        XCTAssertEqual(try third.names(), OldLibrary.names)
    }

    /// Somebody put the file of the right passphrase under a very large number, next to the first one or in its place. A Mac that opens
    /// it does not go on from that number: the copy of the next passphrase would have a name that is none.
    func testAPassphraseCopyUnderAVeryLargeNumber() async throws {
        for (isMoved, restores) in [(true, false), (false, false), (true, true)] {
            let old = try OldLibrary(self)
            try await old.update()
            let recipient = try old.daily.recipient.bech32
            let first = try passphraseCopy(old, 1), large = try passphraseCopy(old, KeyObjects.largestNumber)
            for cloud in old.clouds.all {
                try FileManager.default.copyItem(at: cloud.file(first), to: cloud.file(large))
                if isMoved { try cloud.remove(first) }
            }
            let new = try old.newMac(self)
            var engine = try await new.open()
            if restores {
                try await engine.restoreKeys(passphrase: old.keys.passphrase, recoveryIdentity: old.keys.recovery)
            } else {
                try await new.recover(old.passphrase)
                try await new.settle()
            }
            // Its own copy gets a normal number, and goes to both places.
            let own = try XCTUnwrap(new.config.wrappedKeys().first?.number)
            XCTAssertLessThan(own, 10)
            try await new.wait("this Mac's copy in both places") {
                try old.clouds.all.allSatisfy { try !$0.names(self.passphraseCopy(old, own)).isEmpty }
            }
            try await engine.changePassphrase("mine now")
            let next = try passphraseCopy(old, own + 1)
            try await new.wait("the new passphrase in both places") { old.clouds.all.allSatisfy { !$0.names(next).isEmpty } }
            if !restores { try await new.wait("the new passphrase is set") { await engine.keysStatus().newPassphraseSince == nil } }
            engine = try await new.open()
            try await new.wait("the end of the uploads") { await engine.status().pendingUploads == 0 }
            let pause = await engine.backupProgress().pause
            XCTAssertNil(pause)
            for cloud in old.clouds.all {
                for name in cloud.names(KeyGuard.prefix) { XCTAssertFalse(KeyObjects.isForeign(name, recipient: recipient), name) }
            }
            await new.quit()
            let third = try old.newMac(self, name: "Third Mac")
            try await third.open()
            try await third.recover(.passphrase("mine now"))
            XCTAssertEqual(try third.names(), OldLibrary.names)
        }
    }

    func testTheNextNumber() {
        let largest = KeyObjects.largestNumber
        XCTAssertEqual(KeyObjects.nextNumber(after: []), 1)
        XCTAssertEqual(KeyObjects.nextNumber(after: [1], own: 1), 2)
        XCTAssertEqual(KeyObjects.nextNumber(after: [1, 4, 2], own: 2), 5)
        XCTAssertEqual(KeyObjects.nextNumber(after: [1, largest], own: 1), 2)
        XCTAssertEqual(KeyObjects.nextNumber(after: [1, largest / 2, largest / 2 + 1], own: 1), largest / 2 + 2)
        XCTAssertEqual(KeyObjects.nextNumber(after: [largest], own: largest / 2 + 7), largest / 2 + 8)
    }

    /// The old passphrase still opens a cloud that has its copy. Then nothing removes that copy: it may be the only
    /// passphrase that the user knows.
    func testTheOldPassphraseWorksWhereItsCopyIs() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await engine.changePassphrase("new one")
        let (first, second) = try (passphraseCopy(old, 1), passphraseCopy(old, 2))
        try await old.mac.wait("the new copy") {
            !old.clouds.cold.names(second).isEmpty && old.clouds.hot.names(first).isEmpty
        }
        await old.mac.quit()
        for key in [old.passphrase, .passphrase("new one"), old.paperKey] {
            let new = try old.newMac(self)
            let newEngine = try await new.open()
            try await new.recover(key)
            try await new.settle()
            XCTAssertEqual(try new.names(), OldLibrary.names)
            XCTAssertEqual(old.clouds.cold.names("keys/daily-identity-"), [first, second].sorted())
            XCTAssertEqual(old.clouds.hot.names("keys/daily-identity-"), [second])
            await newEngine.tendLibrary()
            let waiting = try newEngine.catalog.pendingKeyRemovals(destinationIDs: ["hot", "cold"]).map(\.remoteKey)
            // Only the newest passphrase says that the user does not need the old one.
            XCTAssertEqual(waiting, key == .passphrase("new one") ? [first] : [])
            await new.quit()
        }
    }

    /// Two changes, and a stop right after the second: the last one counts everywhere, also in a place that comes later.
    func testTheLastChangeCounts() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        for cloud in old.clouds.all { cloud.isDown = true }
        var engine = try await old.mac.open()
        try await engine.changePassphrase("second")
        try await engine.changePassphrase("third")
        XCTAssertEqual(old.mac.config.wrappedKeys().map(\.number), [3, 2, 1])
        var status = await engine.keysStatus()
        XCTAssertEqual(status.passphraseInBackup, false, "it does not open anything on a new Mac yet")
        // The second one never left this Mac: only the first one opens the backup, and its date is the one to show.
        let firstDate = Date(timeIntervalSince1970: 1_700_000_000)
        for (number, days) in [(1, 0.0), (2, 3), (3, 4)] {
            try FileManager.default.setAttributes(
                [.creationDate: firstDate.addingTimeInterval(days * 86_400)],
                ofItemAtPath: old.mac.config.wrappedKeyURL(number: number).path)
        }
        status = await engine.keysStatus()
        XCTAssertEqual(status.passphraseSetAt, firstDate)
        XCTAssertEqual(status.oldPassphraseInBackup, true)
        XCTAssertEqual(status.paperKeyInBackup, true)
        for cloud in old.clouds.all { cloud.isDown = false }
        engine = try await old.mac.open()
        let third = try passphraseCopy(old, 3)
        try await old.mac.wait("the third copy") { old.clouds.all.allSatisfy { $0.names(third).count == 1 } }
        try await old.mac.wait("the end of the old ones") { old.clouds.hot.names("keys/daily-identity-") == [third] }
        try await old.mac.wait("the third one is set") { await engine.keysStatus().newPassphraseSince == nil }
        status = await engine.keysStatus()
        XCTAssertEqual(status.passphraseInBackup, true)
        XCTAssertNil(status.oldPassphraseInBackup)
        XCTAssertNil(status.paperKeyInBackup)
        let wrapped = try Data(contentsOf: old.clouds.cold.file(third))
        let plain = try Age.decrypt(wrapped, passphrase: "third")
        XCTAssertEqual(KeyObjects.identity(in: plain)?.bech32, old.keys.daily)
        // The object says nothing that a reader of the cloud may know, except the public key's hash in its name.
        XCTAssertNil(wrapped.range(of: Data(old.keys.daily.utf8)))
        XCTAssertNil(wrapped.range(of: Data("third".utf8)))
        do {
            try await engine.changePassphrase("  ")
            XCTFail("an empty passphrase protects nothing")
        } catch { XCTAssertEqual(error as? EngineError, .emptyPassphrase) }
    }

    /// The first passphrase was changed before its copy arrived: no passphrase opens the backup then, and the paper key does as
    /// soon as its copy is there.
    func testNoPassphraseOpensTheBackupYet() async throws {
        let clouds = try TestClouds(self)
        let mac = try TestMac(self, clouds: clouds, name: "Mac")
        for cloud in clouds.all { cloud.holdUploads { $0.hasPrefix("keys/") } }
        let engine = try await mac.open()
        let kit = try await engine.setupKeys(passphrase: "first")
        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        try await engine.changePassphrase("second")
        var status = await engine.keysStatus()
        XCTAssertNotNil(status.newPassphraseSince)
        XCTAssertEqual(status.oldPassphraseInBackup, false)
        XCTAssertEqual(status.paperKeyInBackup, false)
        for cloud in clouds.all { cloud.holdUploads { $0.hasPrefix(KeyObjects.passphrasePrefix) } }
        try await mac.add(TestPictures.files(["A.JPG"], in: mac.root.appendingPathComponent("Dropped")))
        try await mac.wait("the copy for the paper key") { await engine.keysStatus().paperKeyInBackup == true }
        status = await engine.keysStatus()
        XCTAssertEqual(status.oldPassphraseInBackup, false)
    }

    /// After a recovery nobody knows when the passphrase was set. A copy that this Mac did not open is no proof that a passphrase
    /// works, and none that no passphrase does.
    func testWhatOpensTheBackupOfARecoveredLibrary() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        for (key, isKnown) in [(old.passphrase, true), (old.paperKey, nil)] as [(RecoveryKey, Bool?)] {
            let new = try old.newMac(self)
            let engine = try await new.open()
            try await new.recover(key)
            try await new.settle()
            for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("keys/") } }
            try await engine.changePassphrase("mine now")
            let status = await engine.keysStatus()
            XCTAssertEqual(status.oldPassphraseInBackup, isKnown)
            XCTAssertNil(status.passphraseSetAt)
            XCTAssertEqual(status.paperKeyInBackup, true)
            await new.quit()
            for cloud in old.clouds.all { cloud.holdUploads(nil) }
        }
    }

    /// A wrong text is refused on this Mac. The right one must also open the backup (`RecoveryTrustTests`).
    func testThePaperKeyIsComparedAndNeverSaved() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        for cloud in old.clouds.all { cloud.isDown = true }
        var engine = try await old.mac.open()
        var status = await engine.keysStatus()
        XCTAssertNil(status.paperKeyCheckedAt)
        for wrong in ["", "hello", old.keys.passphrase, old.keys.daily, String(old.keys.recovery.dropLast()), AgeIdentity.generate().bech32] {
            let check = try await engine.checkPaperKey(wrong)
            XCTAssertEqual(check, PaperKeyCheck(isRight: false))
        }
        status = await engine.keysStatus()
        XCTAssertNil(status.paperKeyCheckedAt)
        // As typed from paper: in small letters, with spaces and line breaks.
        let typed = old.keys.recovery.lowercased().enumerated().map { $0.offset % 6 == 5 ? "\($0.element) \n" : "\($0.element)" }.joined()
        for cloud in old.clouds.all { cloud.isDown = false }
        let check = try await engine.checkPaperKey(typed)
        XCTAssertTrue(check.isRight)
        engine = try await old.mac.open()
        status = await engine.keysStatus()
        XCTAssertNotNil(status.paperKeyCheckedAt, "after a restart too")
        // The keys are nowhere in the files of this Mac.
        for name in regularFiles(under: old.mac.appSupport) {
            let data = try Data(contentsOf: old.mac.appSupport.appendingPathComponent(name))
            for secret in [old.keys.recovery, old.keys.daily, old.keys.passphrase] {
                XCTAssertNil(data.range(of: Data(secret.utf8)), name)
            }
        }
    }

    /// "Back up now": it returns when the copy is in a cloud, and says why it could not.
    func testBackUpLibraryDataNow() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        let before = old.clouds.hot.names("catalog/")
        try await engine.backUpLibraryDataNow()
        let new = Set(old.clouds.hot.names("catalog/") + old.clouds.cold.names("catalog/")).subtracting(before)
        XCTAssertFalse(new.isEmpty)
        // The clock of this Mac was fast and was set right. The next copy is still the newest one, by its name too.
        old.mac.clock.advance(days: -0.5)
        try await engine.backUpLibraryDataNow()
        let last = try XCTUnwrap(engine.catalog.newestCatalogCopy())
        XCTAssertFalse(new.contains(last))
        XCTAssertGreaterThan(last, try XCTUnwrap(new.max()))
        try await engine.setUploadsPaused(true)
        do {
            try await engine.backUpLibraryDataNow()
            XCTFail("the uploads are paused")
        } catch EngineError.libraryDataNotUploaded(let reason) { XCTAssertFalse(reason.isEmpty) }
    }

    /// Copies the disk of the Mac right before the uploads of a catalog copy are saved, and stops there.
    private final class StopBeforeTheUploads: TransactionObserver, Sendable {
        struct Stopped: Error {}

        private let source: URL, image: URL
        private let isUpload = Atomic(false)
        private let isTaken = Atomic(false)

        init(source: URL, image: URL) { (self.source, self.image) = (source, image) }

        func observes(eventsOfKind kind: DatabaseEventKind) -> Bool {
            if case .insert(tableName: "uploadJob") = kind { true } else { false }
        }
        func databaseDidChange(with event: DatabaseEvent) { isUpload.store(true, ordering: .relaxed) }
        func databaseWillCommit() throws {
            guard isUpload.load(ordering: .relaxed) else { return }
            if !isTaken.exchange(true, ordering: .relaxed) { try FileManager.default.copyItem(at: source, to: image) }
            throw Stopped()
        }
        func databaseDidCommit(_ db: Database) {}
        func databaseDidRollback(_ db: Database) { isUpload.store(false, ordering: .relaxed) }
    }

    private static let copiesWithoutUpload = "SELECT COUNT(*) FROM catalogCopy WHERE remoteKey NOT IN (SELECT remoteKey FROM uploadJob)"

    /// Album is killed while it makes a catalog copy: the copy is there with its uploads, or there is no word of it. The clock was
    /// fast and is set right then, and "Back up now" makes a copy.
    func testAStopWhileACatalogCopyIsMade() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = old.mac, image = old.clouds.root.appendingPathComponent("image", isDirectory: true)
        var engine = try await mac.open()
        try await mac.settle()
        mac.clock.advance(days: 2)
        engine.catalog.database.add(transactionObserver: StopBeforeTheUploads(source: mac.root, image: image), extent: .databaseLifetime)
        do {
            try await engine.runCatalogBackup()
            XCTFail("it stops before the uploads are saved")
        } catch is StopBeforeTheUploads.Stopped {}
        await mac.quit()
        try FileManager.default.removeItem(at: mac.root)
        try FileManager.default.copyItem(at: image, to: mac.root)

        mac.clock.advance(days: -1)
        engine = try await mac.open(start: false)
        let lonely = try await engine.catalog.database.read { try Int.fetchOne($0, sql: Self.copiesWithoutUpload) }
        XCTAssertEqual(lonely, 0)
        await engine.start()
        try await engine.backUpLibraryDataNow()
        let newest = try XCTUnwrap(engine.catalog.newestCatalogCopy())
        XCTAssertTrue(old.clouds.all.contains { $0.names(newest) == [newest] })
    }

    /// The version before this one could leave such a name.
    func testANameOfACopyWithoutAnUploadIsNoCopy() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        let lonely = RemoteKeys.snapshot(at: old.mac.clock.now().addingTimeInterval(86_400), suffix: "aaaa")
        try await engine.catalog.database.write { db in
            try CatalogCopyNote(remoteKey: lonely, lastDeletionID: 0, takenAt: Date()).save(db)
            XCTAssertEqual(try Int.fetchOne(db, sql: Self.copiesWithoutUpload), 1)
        }
        XCTAssertNotEqual(try engine.catalog.newestCatalogCopy(), lonely)
        try await engine.backUpLibraryDataNow()
        let newest = try XCTUnwrap(engine.catalog.newestCatalogCopy())
        XCTAssertLessThan(newest, lonely)
        XCTAssertTrue(old.clouds.all.contains { $0.names(newest) == [newest] })
    }

    func testNamesOfKeyObjects() throws {
        let recipient = AgeIdentity.generate().recipient.bech32
        let first = RemoteKeys.dailyIdentity(recipient: recipient)
        XCTAssertEqual(KeyObjects.passphraseCopy(recipient: recipient, number: 1), first, "the name of the first one stays")
        for number in [1, 2, 10, 123] {
            XCTAssertEqual(KeyObjects.number(of: KeyObjects.passphraseCopy(recipient: recipient, number: number), recipient: recipient), number)
        }
        let stem = first.dropLast(4)
        for other in ["\(stem)-1.age", "\(stem)-02.age", "\(stem)-+2.age", "\(stem)-2.json", "\(stem)-2-3.age", KeyObjects.paperCopy(recipient: recipient),
                      RemoteKeys.dailyIdentity(recipient: AgeIdentity.generate().recipient.bech32)] {
            XCTAssertNil(KeyObjects.number(of: other, recipient: recipient), other)
        }
        XCTAssertFalse(KeyObjects.paperCopy(recipient: recipient).hasPrefix(KeyObjects.passphrasePrefix), "an older build calls those names foreign")
        let ten = (1...10).map { KeyObjects.passphraseCopy(recipient: recipient, number: $0) }
        XCTAssertEqual(KeyObjects.newestFirst(ten.shuffled()), ten.reversed())
    }
}
