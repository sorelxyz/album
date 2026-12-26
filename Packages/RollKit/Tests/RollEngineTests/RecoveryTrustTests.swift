import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import XCTest

/// What is in a cloud can be damaged, or made by somebody who only knows the public keys. It must not hide what is good, and
/// Album must not pass it on.
final class RecoveryTrustTests: XCTestCase {
    private func passphraseCopy(_ old: OldLibrary, _ number: Int) throws -> String {
        KeyObjects.passphraseCopy(recipient: try old.daily.recipient.bech32, number: number)
    }

    private func passphraseCopies(_ cloud: TestCloud) -> [String] { cloud.names(KeyObjects.passphrasePrefix).sorted() }

    // MARK: - Library information

    /// The first information of a new Mac is damaged before the Mac sees it in a cloud. It makes no catalog copy before that.
    func testADamagedClaimDoesNotStopTheNewMac() async throws {
        for isDamagedEverywhere in [false, true] {
            let old = try OldLibrary(self)
            try await old.update()
            let before = Set(old.clouds.hot.names("library/"))
            for cloud in old.clouds.all { cloud.refuseDownloads { $0.hasPrefix("library/") && !before.contains($0) } }
            let new = try old.newMac(self)
            let engine = try await new.open()
            try await new.recover(old.passphrase)
            try await new.wait("the claim in both clouds") { old.clouds.all.allSatisfy { $0.names("library/").count > before.count } }
            let claim = try XCTUnwrap(old.clouds.hot.names("library/").last)
            // A file that is damaged while its upload is still checked is another case: that upload fails.
            try await new.wait("the end of both uploads") {
                try engine.catalog.allJobs().filter { $0.remoteKey == claim && $0.status == .verified }.count == old.clouds.all.count
            }
            for cloud in isDamagedEverywhere ? old.clouds.all : [old.clouds.hot] { try cloud.damage(claim) }
            for cloud in old.clouds.all { cloud.refuseDownloads(nil) }
            for _ in 0..<3 { await engine.tendLibrary() }
            try await new.settle()
            let row = try XCTUnwrap(engine.catalog.libraryRow())
            XCTAssertNil(row.claimName)
            await new.quit()
            let third = try old.newMac(self, name: "Third Mac")
            let found = try await third.open().findLibrary(key: old.passphrase)
            XCTAssertEqual(found.macName, "New Mac", "damaged everywhere: \(isDamagedEverywhere)")
            XCTAssertEqual(old.clouds.hot.deletes + old.clouds.cold.deletes, [])
        }
    }

    /// The information of a new Mac is damaged in cloud copy 1 while it still waits for cloud copy 2. The next one goes to both,
    /// and nothing is left of the first one that could not be uploaded.
    func testADamagedClaimLeavesNoUploadBehind() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let before = Set(old.clouds.hot.names("library/"))
        old.clouds.hot.refuseDownloads { $0.hasPrefix("library/") && !before.contains($0) }
        old.clouds.cold.holdUploads { $0.hasPrefix("library/") }
        let new = try old.newMac(self)
        let engine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.wait("the claim in cloud copy 1") { old.clouds.hot.names("library/").count > before.count }
        let claim = try XCTUnwrap(old.clouds.hot.names("library/").last)
        try old.clouds.hot.damage(claim)
        old.clouds.hot.refuseDownloads(nil)
        try await new.wait("the next information") {
            await engine.tendLibrary()
            return old.clouds.hot.names("library/").count > before.count + 1
        }
        old.clouds.cold.holdUploads(nil)
        new.clock.advance(days: 0.1)
        try await new.settle()
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
        XCTAssertEqual(old.clouds.cold.names(claim), [])
        XCTAssertEqual(old.clouds.cold.names("library/").count, before.count + 1)
    }

    /// Library information is small. Something large under such a name is not even read.
    func testALargeObjectIsNoLibraryInformation() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let name = "library/000900-aaaa.json.age"
        for cloud in old.clouds.all {
            try FileManager.default.createDirectory(at: cloud.file("library"), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 300_000).write(to: cloud.file(name))
        }
        let engine = try await old.mac.open()
        try await old.mac.settle()
        let reading = await engine.readLibraryInformation()
        XCTAssertEqual(reading?.invalid, [name])
        XCTAssertEqual(reading?.current?.activeMac.name, "Old Mac")
        XCTAssertFalse((old.clouds.hot.downloads + old.clouds.cold.downloads).contains(name))
    }

    // MARK: - Passphrase copies

    /// Somebody put a file under the next names of the passphrase copy. The owner recovers with the paper key: nobody can say
    /// what the file is, so it goes nowhere else, and the copy that works stays.
    func testAPassphraseCopyThatDidNotOpenIsNotPassedOn() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (real, junk) = try (passphraseCopy(old, 1), passphraseCopy(old, 9))
        try Age.encrypt(KeyObjects.identityFile(AgeIdentity.generate(), openedWith: "passphrase"), passphrase: "theirs", workFactor: 10)
            .write(to: old.clouds.hot.file(junk))
        let new = try old.newMac(self)
        let engine = try await new.open { hooks in
            hooks.removalDestination = { settings, _, _ in old.clouds[settings.id].connect() }
        }
        try await new.recover(old.paperKey)
        try await new.settle()
        await engine.tendLibrary()
        new.clock.advance(days: 9)
        _ = try await engine.removeFromOVH(accessKeyID: "K", secret: "S")
        XCTAssertEqual(passphraseCopies(old.clouds.hot), [real, junk].sorted())
        XCTAssertEqual(passphraseCopies(old.clouds.cold), [real])
        XCTAssertEqual((old.clouds.hot.deletes + old.clouds.cold.deletes).filter { $0.hasPrefix("keys/") }, [])
        XCTAssertEqual(try engine.catalog.keyRemovals(), [])
        XCTAssertEqual(new.config.wrappedKeys().count, 0)

        // A new passphrase of this Mac gets a number that nobody used. Now this Mac knows which copy is the newest.
        try await engine.changePassphrase("mine now")
        let mine = try passphraseCopy(old, 10)
        try await new.wait("the new copy") { old.clouds.all.allSatisfy { !$0.names(mine).isEmpty } }
        try await new.wait("the end of the others in cloud copy 1") { self.passphraseCopies(old.clouds.hot) == [mine] }
        await new.quit()
        let third = try old.newMac(self, name: "Third Mac")
        try await third.open()
        try await third.recover(.passphrase("mine now"))
        try await third.settle()
        XCTAssertEqual(try third.names(), OldLibrary.names)
    }

    /// The old Mac had a new passphrase and wanted to remove the old copy: that is in its catalog copy. The owner only knows the
    /// old passphrase, and recovers with it.
    func testTheRemovalOfAnotherMacDoesNotTakeTheKnownPassphrase() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (first, second) = try (passphraseCopy(old, 1), passphraseCopy(old, 2))
        let oldEngine = try await old.mac.open()
        old.clouds.hot.refuseDeletes(true)
        try await oldEngine.changePassphrase("forgotten")
        try await old.mac.wait("the new copy and the removals of the old one") {
            try old.clouds.all.allSatisfy { !$0.names(second).isEmpty }
                && oldEngine.catalog.pendingKeyRemovals(destinationIDs: ["hot", "cold"]).count == 2
        }
        try await old.copyCatalog()
        await old.mac.quit()
        old.clouds.hot.refuseDeletes(false)

        let new = try old.newMac(self)
        let engine = try await new.open { hooks in
            hooks.removalDestination = { settings, _, _ in old.clouds[settings.id].connect() }
        }
        try await new.recover(old.passphrase)
        try await new.settle()
        for _ in 0..<2 { await engine.tendLibrary() }
        new.clock.advance(days: 9)
        _ = try await engine.removeFromOVH(accessKeyID: "K", secret: "S")
        for cloud in old.clouds.all {
            XCTAssertEqual(cloud.deletes.filter { $0.hasPrefix("keys/") }, [], cloud.id)
            XCTAssertEqual(passphraseCopies(cloud), [first, second].sorted(), cloud.id)
        }
        XCTAssertEqual(try engine.catalog.keyRemovals(), [])
        // The next passphrase does not take the number of the one that nobody opened here.
        try await engine.changePassphrase("known again")
        let third = try passphraseCopy(old, 3)
        try await new.wait("the third copy") { old.clouds.all.allSatisfy { !$0.names(third).isEmpty } }
        try await new.wait("the end of the others in cloud copy 1") { self.passphraseCopies(old.clouds.hot) == [third] }
    }

    /// Right before a delete: the newest copy must be this Mac's own, and it must really be there.
    func testAnOldPassphraseStaysUntilTheNewOneIsCertain() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (first, second, third) = try (passphraseCopy(old, 1), passphraseCopy(old, 2), passphraseCopy(old, 3))
        let engine = try await old.mac.open()
        old.clouds.hot.refuseDeletes(true)
        try await engine.changePassphrase("second")
        try await old.mac.wait("the new copy and the removal of the old one") {
            try !old.clouds.hot.names(second).isEmpty && !engine.catalog.pendingKeyRemovals(destinationIDs: ["hot"]).isEmpty
        }
        // The engine's own round ends first: else it can have asked before the damage, and delete after it, which is right.
        try await old.mac.wait("the round of the engine to end") { await engine.recovery.tendTask == nil }
        let good = try Data(contentsOf: old.clouds.hot.file(second))
        // 1. The new copy was damaged later.
        try old.clouds.hot.damage(second)
        old.clouds.hot.refuseDeletes(false)
        await engine.tendLibrary()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        // 2. Another Mac made a newer one that this Mac never opened.
        try good.write(to: old.clouds.hot.file(third))
        try good.write(to: old.clouds.hot.file(second))
        await engine.tendLibrary()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        // 3. The place does not say what it has.
        old.clouds.hot.refuseLists { $0 == KeyGuard.prefix }
        try old.clouds.hot.remove(third)
        await engine.tendLibrary()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        old.clouds.hot.refuseLists(nil)
        await engine.tendLibrary()
        XCTAssertEqual(old.clouds.hot.deletes, [first])
    }

    /// Another Mac without a network made copy number 2 too. A place that has it does not take the one of this Mac, so that one
    /// gets the next number, and the other one stays where it is.
    func testATakenNumberGetsTheNextOne() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (first, second, third) = try (passphraseCopy(old, 1), passphraseCopy(old, 2), passphraseCopy(old, 3))
        let engine = try await old.mac.open()
        try await old.mac.settle()
        let theirs = try Age.encrypt(KeyObjects.identityFile(old.daily, openedWith: "passphrase"), passphrase: "theirs", workFactor: 10)
        try theirs.write(to: old.clouds.cold.file(second))
        try await engine.changePassphrase("mine")
        try await old.mac.wait("copy 3 in both clouds") { old.clouds.all.allSatisfy { !$0.names(third).isEmpty } }
        try await old.mac.settle()
        try await old.mac.wait("the end of the others in cloud copy 1") { self.passphraseCopies(old.clouds.hot) == [third] }
        XCTAssertEqual(passphraseCopies(old.clouds.cold), [first, second, third].sorted())
        XCTAssertEqual(try Data(contentsOf: old.clouds.cold.file(second)), theirs)
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
        await old.mac.quit()
        let new = try old.newMac(self)
        try await new.open()
        try await new.recover(.passphrase("mine"))
        XCTAssertEqual(try new.names(), OldLibrary.names)
    }

    /// Cloud copy 1 moves to another folder before the copy with the old passphrase went. The new folder never gets that one.
    func testAnOldPassphraseDoesNotGoToANewPlace() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (first, second) = try (passphraseCopy(old, 1), passphraseCopy(old, 2))
        let engine = try await old.mac.open()
        old.clouds.hot.refuseDeletes(true)
        try await engine.changePassphrase("second")
        try await old.mac.wait("the new copy and the removal of the old one") {
            try !old.clouds.hot.names(second).isEmpty && !engine.catalog.pendingKeyRemovals(destinationIDs: ["hot"]).isEmpty
        }
        try await old.mac.settle()
        for name in [first, second] { try old.clouds.hot.remove(name) }
        old.clouds.hot.forgetLog()
        let moved = DestinationSettings(id: "hot", kind: .local, path: old.clouds.hot.folder.path + "/.")
        try await engine.saveDestination(moved, secret: nil)
        try await old.mac.wait("the new copy in the new place") { !old.clouds.hot.names(second).isEmpty }
        try await old.mac.settle()
        XCTAssertFalse(old.clouds.hot.uploads.contains(first))
        XCTAssertEqual(passphraseCopies(old.clouds.hot), [second])
    }

    /// Two Macs each made copy number 2, and the user knows the one of the other Mac.
    func testTheCopyThatOpenedReplacesTheFileOfThisMac() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let second = try passphraseCopy(old, 2)
        let new = try old.newMac(self)
        let engine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        try await engine.changePassphrase("of the new Mac")
        try await new.wait("copy 2 in both clouds") { old.clouds.all.allSatisfy { !$0.names(second).isEmpty } }
        try await new.settle()
        await new.quit()

        for cloud in old.clouds.all { cloud.isDown = true }
        let oldEngine = try await old.mac.open()
        try await oldEngine.changePassphrase("of the old Mac")
        for cloud in old.clouds.all { cloud.isDown = false }
        await oldEngine.readLibraryInformation()
        let isActive = await oldEngine.isActiveMac
        XCTAssertFalse(isActive)
        let found = try await oldEngine.findLibrary(key: .passphrase("of the new Mac"))
        try await oldEngine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
        try await old.mac.settle()
        XCTAssertEqual(old.mac.config.wrappedKeys().map(\.number), [2])
        XCTAssertEqual(try Data(contentsOf: old.mac.config.wrappedKeyURL(number: 2)), try Data(contentsOf: old.clouds.hot.file(second)))
        let status = await oldEngine.status()
        XCTAssertEqual(status.health, .safe)
    }

    // MARK: - Copies for the paper key

    private func paperCopy(_ old: OldLibrary, for daily: AgeIdentity) throws -> Data {
        try Age.encrypt(
            KeyObjects.identityFile(daily, openedWith: "paper key"), recipients: [AgeIdentity(bech32: old.keys.recovery).recipient])
    }

    private func opens(_ name: String, in cloud: TestCloud, _ old: OldLibrary) throws -> Bool {
        guard let plain = try? Age.decrypt(Data(contentsOf: cloud.file(name)), identities: [AgeIdentity(bech32: old.keys.recovery)])
        else { return false }
        return KeyObjects.identity(in: plain)?.bech32 == old.keys.daily
    }

    /// Before the update, somebody who knows the public paper key put a file under the name of its copy. The paper key opens
    /// it, and the key in it is not the one of this backup.
    func testAFalseCopyForThePaperKeyIsNotPassedOn() async throws {
        let old = try OldLibrary(self)
        let first = "keys/recovery-daily-a7e90003.age", second = "keys/recovery-daily-a7e90003-2.age"
        let theirs = try paperCopy(old, for: AgeIdentity.generate())
        try theirs.write(to: old.clouds.hot.file(first))
        try await old.update()
        try await old.mac.open()
        try await old.mac.settle()
        await old.mac.quit()
        XCTAssertEqual(old.clouds.hot.names(KeyObjects.paperPrefix).sorted(), [first, second].sorted())
        XCTAssertEqual(old.clouds.cold.names(KeyObjects.paperPrefix), [first])
        XCTAssertEqual(try Data(contentsOf: old.clouds.hot.file(first)), theirs, "nothing is overwritten")
        XCTAssertTrue(try opens(second, in: old.clouds.hot, old))
        XCTAssertTrue(try opens(first, in: old.clouds.cold, old))

        // One more false file with a higher number. The paper key finds the good one.
        try theirs.write(to: old.clouds.cold.file("keys/recovery-daily-a7e90003-7.age"))
        let new = try old.newMac(self)
        let engine = try await new.open()
        try await new.recover(old.paperKey)
        try await new.settle()
        await engine.tendLibrary()
        try await new.settle()
        XCTAssertEqual(try new.names(), OldLibrary.names)
        XCTAssertEqual(old.clouds.hot.names(KeyObjects.paperPrefix).count, 2, "what opened is this Mac's own copy now")
        XCTAssertEqual(old.clouds.cold.names(KeyObjects.paperPrefix).count, 2)
        let check = try await engine.checkPaperKey(old.keys.recovery)
        XCTAssertTrue(check.isRight)
    }

    /// The check says yes only when the paper key opens a copy in every place, and names the place where it did not.
    func testTheCheckOfThePaperKeyLooksInEveryPlace() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let name = try XCTUnwrap(old.clouds.hot.names(KeyObjects.paperPrefix).first)
        let engine = try await old.mac.open()
        try await old.mac.settle()
        func expect(_ reason: String) async throws {
            do {
                _ = try await engine.checkPaperKey(old.keys.recovery)
                XCTFail(reason)
            } catch { XCTAssertEqual(error as? EngineError, .paperKeyNotChecked(reason)) }
            let status = await engine.keysStatus()
            XCTAssertNil(status.paperKeyCheckedAt)
        }
        old.clouds.cold.isDown = true
        try await expect("Cloud copy 2 did not answer.")
        old.clouds.cold.isDown = false
        try paperCopy(old, for: AgeIdentity.generate()).write(to: old.clouds.hot.file(name))
        try await expect("It opens no key file in Cloud copy 1.")
        // Album puts a good one next to it.
        try await old.mac.wait("a new copy in cloud copy 1") { old.clouds.hot.names(KeyObjects.paperPrefix).count == 2 }
        try await old.mac.settle()
        let check = try await engine.checkPaperKey(old.keys.recovery)
        XCTAssertEqual(check, PaperKeyCheck(isRight: true, places: ["Cloud copy 1", "Cloud copy 2"]))
        let status = await engine.keysStatus()
        XCTAssertNotNil(status.paperKeyCheckedAt)
    }

    /// Without a backup place the key is only compared, and the answer says that nothing was asked.
    func testTheCheckOfThePaperKeyWithoutAPlace() async throws {
        let clouds = try TestClouds(self)
        let mac = try TestMac(self, clouds: clouds, name: "Mac", places: [])
        let engine = try await mac.open()
        let kit = try await engine.setupKeys(passphrase: "a passphrase")
        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        let check = try await engine.checkPaperKey(kit.recoveryIdentityBech32)
        XCTAssertEqual(check, PaperKeyCheck(isRight: true, places: []))
    }

    // MARK: - New keys

    /// A place that has only library information, or only a copy for the paper key, belongs to a backup.
    func testNoNewKeysForABackup() async throws {
        for name in ["library/000001-aaaa.json.age", "keys/recovery-daily-a7e90003.age", "keys/daily-identity-a7e90003.age"] {
            let clouds = try TestClouds(self)
            try FileManager.default.createDirectory(at: clouds.cold.file(name).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 200).write(to: clouds.cold.file(name))
            let mac = try TestMac(self, clouds: clouds, name: "New Mac")
            let engine = try await mac.open()
            let existing = await engine.existingBackupKeys()
            XCTAssertEqual(existing.found.map(\.key), [name])
            do {
                try await engine.refuseNewKeysIfBackupExists()
                XCTFail(name)
            } catch { XCTAssertEqual(error as? EngineError, .existingBackupFound, name) }
        }
    }

    func testAKeyIsNotInADescription() {
        let secret = "AGE-SECRET-KEY-1ABC"
        for key in [RecoveryKey.passphrase(secret), .paperKey(secret), .both(passphrase: secret, paperKey: secret)] {
            var dumped = ""
            dump(key, to: &dumped)
            for text in ["\(key)", String(reflecting: key), String(describing: [key]), dumped] {
                XCTAssertFalse(text.contains(secret), text)
            }
        }
    }
}
