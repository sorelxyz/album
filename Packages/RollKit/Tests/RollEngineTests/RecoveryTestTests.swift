import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import XCTest

/// "Test recovery": every step of a recovery, and not one change.
final class RecoveryTestTests: XCTestCase {
    /// Runs the test and checks that the clouds and this Mac are as they were.
    private func test(_ mac: TestMac, key: RecoveryKey, file: StaticString = #filePath, line: UInt = #line) async throws -> RecoveryTestResult {
        let engine = try XCTUnwrap(mac.engine)
        let clouds = try mac.clouds.all.map { try $0.objects() }
        let library = regularFiles(under: mac.library)
        let content = try LibraryContent.of(engine.catalog)
        let row = try engine.catalog.libraryRow()
        let jobs = try engine.catalog.allJobs()
        for cloud in mac.clouds.all { cloud.forgetLog() }
        let result = try await engine.testRecovery(key: key)
        for (cloud, before) in zip(mac.clouds.all, clouds) {
            XCTAssertEqual(cloud.uploads + cloud.deletes, [], file: file, line: line)
            XCTAssertEqual(try cloud.objects(), before, file: file, line: line)
        }
        XCTAssertEqual(regularFiles(under: mac.library), library, file: file, line: line)
        XCTAssertEqual(regularFiles(under: mac.appSupport.appendingPathComponent("recovery")), [], file: file, line: line)
        assertSame(try LibraryContent.of(engine.catalog), content, file: file, line: line)
        XCTAssertEqual(try engine.catalog.libraryRow(), row, "the active Mac is the same", file: file, line: line)
        XCTAssertEqual(try engine.catalog.allJobs(), jobs, file: file, line: line)
        return result
    }

    func testAGoodBackup() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        var engine = try await old.mac.open()
        try await old.mac.settle()
        var isCurrent = await engine.recoveryTestIsCurrent
        XCTAssertFalse(isCurrent)
        for (key, kind) in [(old.passphrase, RecoveryKeyKind.passphrase), (old.paperKey, .paperKey)] {
            let result = try await test(old.mac, key: key)
            XCTAssertTrue(result.ok, "\(result.problems)")
            XCTAssertEqual(result.problems, [])
            XCTAssertEqual(result.photosInCatalog, OldLibrary.names.count)
            XCTAssertEqual(result.photosFound, ["hot": OldLibrary.names.count, "cold": OldLibrary.names.count])
            XCTAssertEqual(result.filesChecked, 6, "three from each cloud")
            XCTAssertEqual(result.keyKind, kind)
            for cloud in old.clouds.all {
                XCTAssertEqual(cloud.downloads.filter { $0.hasPrefix("20") && !$0.hasSuffix(".json.age") }.count, 3)
            }
            let status = await engine.keysStatus()
            XCTAssertEqual(status.lastTest, result)
            XCTAssertEqual(status.paperKeyCheckedAt != nil, kind == .paperKey, "the paper key was typed and it works")
        }
        engine = try await old.mac.open()
        isCurrent = await engine.recoveryTestIsCurrent
        XCTAssertTrue(isCurrent, "after a restart too")
    }

    func testABackupWithProblems() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        // Gone from both clouds behind the back of this Mac.
        let gone = try old.mac.asset("P1015.JPG")
        for cloud in old.clouds.all { try cloud.remove(RemoteKeys.original(gone)) }
        var result = try await test(old.mac, key: old.passphrase)
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.problems.contains { $0.contains("1 photo is in no backup place any more") }, "\(result.problems)")
        XCTAssertEqual(result.photosFound, ["hot": OldLibrary.names.count - 1, "cold": OldLibrary.names.count - 1])
        XCTAssertFalse(result.hasDamagedFile, "it is lost, and the daily look finds that")
        var isCurrent = await engine.recoveryTestIsCurrent
        XCTAssertFalse(isCurrent)

        // Every original of one cloud is damaged: the three that are looked at are among them.
        for asset in try engine.catalog.allAssets() where asset.purgedAt == nil && asset.originalName != "P1015.JPG" {
            try old.clouds.cold.damage(RemoteKeys.original(asset))
        }
        result = try await test(old.mac, key: old.passphrase)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.filesChecked, 3)
        XCTAssertEqual(result.problems.filter { $0.contains("in Cloud copy 2 is damaged") }.count, 3, "\(result.problems)")
        XCTAssertTrue(result.hasDamagedFile)

        old.clouds.cold.isDown = true
        result = try await test(old.mac, key: old.passphrase)
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.problems.contains("Cloud copy 2 did not answer."), "\(result.problems)")
        isCurrent = await engine.recoveryTestIsCurrent
        XCTAssertFalse(isCurrent)
    }

    /// A file that was cut off is there by its name, and the random three originals often miss it.
    func testAnOriginalThatWasCutOffIsFoundBySize() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        try await old.mac.settle()
        let photo = try old.mac.asset("P1015.JPG")
        for cloud in old.clouds.all { try cloud.cut(RemoteKeys.original(photo)) }
        let result = try await test(old.mac, key: old.passphrase)
        XCTAssertFalse(result.ok)
        for place in ["Cloud copy 1", "Cloud copy 2"] {
            XCTAssertTrue(result.problems.contains("1 file in \(place) has the wrong size: P1015.JPG."), "\(result.problems)")
        }
        let good = OldLibrary.names.count - 1
        XCTAssertEqual(result.photosFound, ["hot": good, "cold": good])

        // A recovery does not try it either, and Album says that the photo is missing.
        await old.mac.quit()
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        XCTAssertFalse(old.clouds.all.contains { $0.downloads.contains(RemoteKeys.original(photo)) })
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status.waiting.map(\.name), ["P1015.JPG"])
        for cloud in old.clouds.all { XCTAssertEqual(try Data(contentsOf: cloud.file(RemoteKeys.original(photo))).count, 10, "it stays") }
    }

    /// Cloud copy 2 keeps the copy for the old passphrase until the user removes it. A test with that passphrase says that it is old.
    func testAnOlderPassphraseIsNamed() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        try await engine.changePassphrase("second")
        try await old.mac.wait("the new passphrase is set") { await engine.keysStatus().newPassphraseSince == nil }
        try await old.mac.settle()
        // A name that nobody gives is no newer passphrase.
        let junk = KeyObjects.passphraseCopy(recipient: try old.daily.recipient.bech32, number: KeyObjects.largestNumber)
        try Data(repeating: 7, count: 300).write(to: old.clouds.hot.file(junk))
        for (key, isOld) in [(old.passphrase, true), (.passphrase("second"), false), (old.paperKey, nil)] as [(RecoveryKey, Bool?)] {
            let result = try await test(old.mac, key: key)
            XCTAssertTrue(result.ok, "\(result.problems)")
            XCTAssertEqual(result.usedOldPassphrase, isOld)
        }
    }

    func testALongListOfFilesIsShort() {
        XCTAssertEqual(Engine.list(["A.JPG"]), "A.JPG")
        XCTAssertEqual(Engine.list(["B.JPG", "A.JPG", "B.JPG"]), "A.JPG and B.JPG")
        XCTAssertEqual(Engine.list(["C.JPG", "B.JPG", "A.JPG"]), "A.JPG, B.JPG and C.JPG")
        XCTAssertEqual(Engine.list((1...9).map { "\($0).JPG" }), "1.JPG, 2.JPG, 3.JPG and 6 more")
        let full: any Error = PhotoFiller.DiskFull(isForAll: true)
        XCTAssertEqual(UploadWorker.describe(full), EngineError.notEnoughSpace.errorDescription)
    }

    /// The result later permits that originals leave the Mac: each place must have every photo.
    func testAPlaceWithoutAPhotoIsAProblem() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        try await old.mac.settle()
        try old.clouds.cold.remove(RemoteKeys.original(old.mac.asset("P1015.JPG")))
        let result = try await test(old.mac, key: old.passphrase)
        XCTAssertFalse(result.ok)
        let all = OldLibrary.names.count
        XCTAssertEqual(result.problems, ["Cloud copy 2 has \(all - 1) of \(all) photos."])
    }

    // MARK: - Each place alone

    private func gap(_ parts: [PlaceGap.Part], _ state: PlaceGap.State, _ problem: String, in place: String = "cold") -> PlaceGap {
        PlaceGap(place: place, parts: parts, state: state, problem: problem)
    }

    /// The Mac and cloud copy 2 are lost, the library comes back with the paper key, and an empty cloud copy 2 is connected. This Mac
    /// has no passphrase copy to send there, so the passphrase opens cloud copy 1 only. After a new passphrase it opens both.
    func testAPlaceThatThePassphraseDoesNotOpen() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        for name in old.clouds.cold.names() { try old.clouds.cold.remove(name) }
        let mac = try old.newMac(self, places: ["hot"])
        let engine = try await mac.open()
        try await mac.recover(old.paperKey)
        try await mac.settle()
        try await engine.saveDestination(TestMac.place(old.clouds.cold), secret: nil)
        try await mac.settle()
        try await engine.runCatalogBackup()
        try await mac.settle()
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }

        let problem = "Your passphrase does not open your backup in Cloud copy 2."
        var result = try await test(mac, key: old.passphrase)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.problems, [problem])
        XCTAssertEqual(result.gaps, [gap([.passphraseCopy], .stays, problem)])
        XCTAssertTrue(result.hasOnlyGaps)
        XCTAssertFalse(result.isTooEarly)
        XCTAssertEqual(result.photosFound, ["hot": OldLibrary.names.count, "cold": OldLibrary.names.count])
        var keys = await engine.keysStatus()
        XCTAssertEqual(keys.testReason, .lastTestFailed)
        XCTAssertEqual(keys.placesWithoutPassphrase, ["Cloud copy 2"])
        XCTAssertEqual(keys.keysOpenEveryPlace, false)
        // It is true: this is what a third Mac finds there.
        let third = try await old.newMac(self, name: "Third Mac", places: ["cold"]).open()
        do {
            _ = try await third.findLibrary(key: old.passphrase)
            XCTFail("the passphrase does not open cloud copy 2")
        } catch { XCTAssertNotNil(error as? EngineError, "\(error)") }
        _ = try await third.findLibrary(key: old.paperKey)
        result = try await test(mac, key: old.paperKey)
        XCTAssertTrue(result.ok, "\(result.problems)")

        try await engine.changePassphrase("a new passphrase")
        try await mac.wait("the new passphrase is set") { await engine.keysStatus().newPassphraseSince == nil }
        try await mac.settle()
        result = try await test(mac, key: .passphrase("a new passphrase"))
        XCTAssertTrue(result.ok, "\(result.problems)")
        XCTAssertEqual(result.gaps, [])
        keys = await engine.keysStatus()
        XCTAssertNil(keys.placesWithoutPassphrase)
        XCTAssertEqual(keys.keysOpenEveryPlace, true)
        _ = try await third.findLibrary(key: .passphrase("a new passphrase"))
        await third.stop()
    }

    /// Everything that a new Mac reads first is gone from one place, and all photos are there. The good test from before counts no more.
    func testAPlaceThatLostWhatANewMacReadsFirst() async throws {
        let old = try OldLibrary(self), cold = old.clouds.cold
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        let good = try await test(old.mac, key: old.passphrase)
        XCTAssertTrue(good.ok, "\(good.problems)")
        var isCurrent = await engine.recoveryTestIsCurrent
        XCTAssertTrue(isCurrent)
        for name in cold.names("keys/") + cold.names("library/") + cold.names("catalog/") { try cold.remove(name) }

        let data = "Cloud copy 2 has no library information and no saved copy of your library."
        for (key, part, problem) in [
            (old.passphrase, PlaceGap.Part.passphraseCopy, "Your passphrase does not open your backup in Cloud copy 2."),
            (old.paperKey, .paperKeyCopy, "Your paper key does not open your backup in Cloud copy 2."),
        ] {
            let result = try await test(old.mac, key: key)
            XCTAssertFalse(result.ok)
            XCTAssertEqual(result.problems, [problem, data])
            XCTAssertEqual(result.gaps, [gap([part], .lost, problem), gap([.libraryInformation, .catalogCopy], .lost, data)])
            XCTAssertTrue(result.hasOnlyGaps)
            isCurrent = await engine.recoveryTestIsCurrent
            XCTAssertFalse(isCurrent)
        }
        let keys = await engine.keysStatus()
        XCTAssertEqual(keys.testReason, .lastTestFailed)
        XCTAssertEqual(keys.keysOpenEveryPlace, false)
        XCTAssertNil(keys.paperKeyCheckedAt, "it does not open every place")

        // The daily look sends them again.
        try await engine.lookForNewPhotos()
        try await old.mac.settle()
        for key in [old.passphrase, old.paperKey] {
            let result = try await test(old.mac, key: key)
            XCTAssertTrue(result.ok, "\(result.problems)")
        }
    }

    /// The names are there, and the files do not open: a list says nothing about that.
    func testAPlaceWithDamagedKeyFiles() async throws {
        let old = try OldLibrary(self), cold = old.clouds.cold
        try await old.update()
        try await old.mac.open()
        try await old.mac.settle()
        for name in cold.names("keys/") + cold.names("library/") { try cold.damage(name) }
        for name in cold.names("catalog/") { try cold.cut(name, to: 0) }
        let result = try await test(old.mac, key: .both(passphrase: old.keys.passphrase, paperKey: old.keys.recovery))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.gaps, [
            gap([.passphraseCopy], .stays, "Your passphrase does not open your backup in Cloud copy 2."),
            gap([.paperKeyCopy], .stays, "Your paper key does not open your backup in Cloud copy 2."),
            gap([.libraryInformation], .stays, "The library information in Cloud copy 2 is damaged."),
            gap([.catalogCopy], .lost, "Cloud copy 2 has no saved copy of your library."),
        ])
        XCTAssertEqual(result.problems, result.gaps?.map(\.problem))
    }

    /// Right after the update from Album 2 a place does not have the new files yet. That is no fault of the backup.
    func testAnUpdatedLibraryIsNotBroken() async throws {
        let old = try OldLibrary(self), cold = old.clouds.cold
        let isNew: @Sendable (String) -> Bool = { $0.hasPrefix("library/") || $0.hasPrefix(KeyObjects.paperPrefix) }
        // The library as it was before it had these files.
        try await old.update()
        for cloud in old.clouds.all { for name in cloud.names().filter(isNew) { try cloud.remove(name) } }
        let queue = try DatabaseQueue(path: old.mac.config.catalogURL.path)
        try await queue.write { db in
            try db.execute(sql: "DELETE FROM uploadJob WHERE role = 'library' OR remoteKey LIKE 'keys/recovery-daily-%'")
            try db.execute(sql: "UPDATE libraryInfo SET claimName = NULL, informationName = NULL")
        }
        try queue.close()
        old.mac.forgetTheNews()
        for cloud in old.clouds.all { cloud.holdUploads(isNew) }
        let engine = try await old.mac.open()
        try await old.mac.wait("the new files are on their way") {
            try engine.catalog.allJobs().filter { isNew($0.remoteKey) && $0.isOpen }.count == 4
        }
        let both = RecoveryKey.both(passphrase: old.keys.passphrase, paperKey: old.keys.recovery)
        func waits(_ place: String) -> String {
            "\(place) does not have the key file for your paper key and the library information yet. This Mac still has to send them."
        }
        var result = try await engine.testRecovery(key: both)
        XCTAssertFalse(result.ok, "originals stay on this Mac until each place has everything")
        XCTAssertEqual(result.gaps, [
            gap([.paperKeyCopy, .libraryInformation], .onItsWay, waits("Cloud copy 1"), in: "hot"),
            gap([.paperKeyCopy, .libraryInformation], .onItsWay, waits("Cloud copy 2")),
        ])
        XCTAssertEqual(result.problems, [waits("Cloud copy 1"), waits("Cloud copy 2")])
        XCTAssertTrue(result.isTooEarly)
        var keys = await engine.keysStatus()
        XCTAssertEqual(keys.testReason, .lastTestStopped)

        old.clouds.hot.holdUploads(nil)
        try await old.mac.wait("cloud copy 1 has them") { old.clouds.hot.names().filter(isNew).count == 2 }
        result = try await engine.testRecovery(key: old.passphrase)
        XCTAssertEqual(result.problems, ["Cloud copy 2 does not have the library information yet. This Mac still has to send it."])
        XCTAssertTrue(result.isTooEarly)

        cold.holdUploads(nil)
        try await old.mac.settle()
        try await old.mac.wait("cloud copy 2 has them") { cold.names().filter(isNew).count == 2 }
        try await old.mac.settle()
        result = try await test(old.mac, key: both)
        XCTAssertTrue(result.ok, "\(result.problems)")
        keys = await engine.keysStatus()
        XCTAssertNil(keys.testReason)
        XCTAssertEqual(keys.keysOpenEveryPlace, true)
    }

    /// A new passphrase that is still on its way to one place.
    func testANewPassphraseOnItsWay() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        old.clouds.cold.holdUploads { $0.hasPrefix("keys/") }
        try await engine.changePassphrase("second")
        try await old.mac.wait("the new copy in cloud copy 1") { old.clouds.hot.names(KeyObjects.passphrasePrefix).count == 2 }
        var result = try await engine.testRecovery(key: .passphrase("second"))
        XCTAssertEqual(
            result.problems, ["Cloud copy 2 does not have the key file for your passphrase yet. This Mac still has to send it."])
        XCTAssertTrue(result.isTooEarly)
        // The old one opens both.
        result = try await engine.testRecovery(key: old.passphrase)
        XCTAssertTrue(result.ok, "\(result.problems)")
        XCTAssertEqual(result.usedOldPassphrase, true)
    }

    /// Another Mac uses the library: this one sends nothing, so it does not say that something is on its way.
    func testAGapOnAMacThatOnlyShowsTheLibrary() async throws {
        let old = try OldLibrary(self), cold = old.clouds.cold
        try await old.update()
        let new = try old.newMac(self)
        try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        await new.quit()
        let engine = try await old.mac.open()
        try await old.mac.wait("the news") { await !engine.isActiveMac }
        for name in cold.names("library/") { try cold.remove(name) }
        let result = try await engine.testRecovery(key: old.passphrase)
        XCTAssertEqual(result.gaps, [gap([.libraryInformation], .lost, "Cloud copy 2 has no library information.")])
        let keys = await engine.keysStatus()
        XCTAssertNil(keys.placesWithoutPassphrase)
    }

    /// A photo of this Mac that is not in the backup yet makes the test fail: it would not come back.
    func testAPhotoThatIsNotSaved() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        try await old.mac.settle()
        for cloud in old.clouds.all { cloud.holdUploads { _ in true } }
        try await old.mac.add(TestPictures.files(["ONLY-HERE.JPG"], in: old.clouds.root.appendingPathComponent("drop")))
        let engine = try XCTUnwrap(old.mac.engine)
        for cloud in old.clouds.all { cloud.forgetLog() }
        let result = try await engine.testRecovery(key: old.passphrase)
        XCTAssertFalse(result.ok)
        XCTAssertTrue(result.problems.contains("1 photo is on this Mac and not in the backup yet."), "\(result.problems)")
        XCTAssertEqual(old.clouds.hot.uploads + old.clouds.cold.uploads, [])
    }

    /// An original that belongs to no photo and whose details file is gone: nobody can say what it is, so it is not kept quiet.
    func testAFileThatNobodyKnowsIsReported() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        try await old.mac.settle()
        let stranger = "2025/06/\(RemoteID.make()).age"
        let original = try RemoteKeys.original(old.mac.asset("P1015.JPG"))
        for cloud in old.clouds.all { try FileManager.default.copyItem(at: cloud.file(original), to: cloud.file(stranger)) }
        let text = "1 file in the backup has no readable details, so Album cannot bring it back."
        let result = try await test(old.mac, key: old.passphrase)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.problems, [text])

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        XCTAssertEqual(try mac.names(), OldLibrary.names)
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status.message, text)
        for cloud in old.clouds.all { XCTAssertEqual(cloud.names(stranger), [stranger], "it stays") }
    }

    /// The copy for the old passphrase still opens the backup, but not for long: such a test proves nothing, and originals
    /// may not leave this Mac because of it.
    func testAnOldPassphraseIsNoProof() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        // The new copy is not in the backup yet: the old passphrase is an old one already.
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("keys/") } }
        try await engine.changePassphrase("a new passphrase")
        var result = try await engine.testRecovery(key: old.passphrase)
        XCTAssertTrue(result.ok, "\(result.problems)")
        XCTAssertEqual(result.usedOldPassphrase, true)
        var status = await engine.keysStatus()
        XCTAssertNil(status.lastTest)
        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        try await old.mac.settle()
        // Cloud copy 2 keeps the old copy until its lock ends.
        try await old.mac.wait("the new copy in both clouds, and the old one only in the second") {
            old.clouds.hot.names("keys/daily-identity-").count == 1 && old.clouds.cold.names("keys/daily-identity-").count == 2
        }
        try await old.mac.settle()

        result = try await test(old.mac, key: old.passphrase)
        XCTAssertTrue(result.ok, "\(result.problems)")
        XCTAssertEqual(result.usedOldPassphrase, true)
        status = await engine.keysStatus()
        XCTAssertNil(status.lastTest)
        var isCurrent = await engine.recoveryTestIsCurrent
        XCTAssertFalse(isCurrent)

        let good = try await test(old.mac, key: .passphrase("a new passphrase"))
        XCTAssertEqual(good.usedOldPassphrase, false)
        _ = try await test(old.mac, key: old.passphrase)
        status = await engine.keysStatus()
        XCTAssertEqual(status.lastTest, good, "the good test still counts")
        isCurrent = await engine.recoveryTestIsCurrent
        XCTAssertTrue(isCurrent)
        let paper = try await test(old.mac, key: old.paperKey)
        XCTAssertNil(paper.usedOldPassphrase)
    }

    /// The key was right, and then the test could not go on: the page must not go on to show the good test of last week.
    func testATestThatStopsCountsAsFailed() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        let good = try await test(old.mac, key: old.passphrase)
        XCTAssertTrue(good.ok, "\(good.problems)")
        for cloud in old.clouds.all {
            for name in cloud.names("20") + cloud.names("catalog/") { try cloud.remove(name) }
        }
        do {
            _ = try await engine.testRecovery(key: old.passphrase)
            XCTFail("the backup is empty")
        } catch { XCTAssertEqual(error as? EngineError, .nothingToRecover) }
        let keys = await engine.keysStatus(), last = keys.lastTest
        XCTAssertEqual(keys.testReason, .lastTestFailed)
        XCTAssertEqual(last?.ok, false)
        XCTAssertEqual(last?.keyKind, .passphrase)
        XCTAssertEqual(last?.problems.count, 1)
        XCTAssertEqual(last?.ending, .nothingToRecover, "it did not stop: it found an empty backup")
        let isCurrent = await engine.recoveryTestIsCurrent
        XCTAssertFalse(isCurrent)
    }

    /// The key was right, and then no backup place answered: that says nothing about the library.
    func testATestWithoutAnAnswerIsStopped() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        let good = try await engine.testRecovery(key: old.passphrase)
        XCTAssertNil(good.ending)
        for cloud in old.clouds.all { cloud.refuseLists { $0.hasPrefix("catalog/") } }
        do {
            _ = try await engine.testRecovery(key: old.passphrase)
            XCTFail("no place answers")
        } catch {}
        let keys = await engine.keysStatus()
        var last = keys.lastTest
        XCTAssertEqual(keys.testReason, .lastTestStopped)
        XCTAssertEqual(last?.ending, .stopped)
        XCTAssertEqual(last?.problems, ["Cloud copy 1 and cloud copy 2 did not answer."])

        for cloud in old.clouds.all {
            cloud.refuseLists(nil)
            cloud.refuseDownloads { $0.hasPrefix("catalog/") }
        }
        do {
            _ = try await engine.testRecovery(key: old.passphrase)
            XCTFail("no copy can be read")
        } catch {}
        last = await engine.keysStatus().lastTest
        XCTAssertEqual(last?.ending, .stopped)
        XCTAssertEqual(last?.problems, [], "the page has its own words for it")
    }

    func testHowATestEnds() {
        typealias Ending = RecoveryTestResult.Ending
        for error in [
            EngineError.backupCheckFailed("Cloud copy 1"), DestinationError.unreachable("x"), DestinationError.notConnected(name: "Photos"),
            WatchdogError.timedOut(.seconds(30)), URLError(.networkConnectionLost),
        ] as [any Error] { XCTAssertEqual(Ending(error), .stopped, "\(error)") }
        XCTAssertEqual(Ending(EngineError.nothingToRecover), .nothingToRecover)
        XCTAssertEqual(Ending.nothingToRecover.reason, .lastTestFailed)
        for ending in [Ending.stopped, .newerAlbum, .diskFull, .failed] { XCTAssertEqual(ending.reason, .lastTestStopped, "\(ending)") }
        XCTAssertEqual(Ending(EngineError.newerAlbumNeeded), .newerAlbum)
        XCTAssertEqual(Ending(CocoaError(.fileWriteOutOfSpace)), .diskFull)
        XCTAssertEqual(Ending(DestinationError.authenticationFailed), .failed)
        XCTAssertEqual(Ending(CocoaError(.fileReadCorruptFile)), .failed)
    }

    func testAWrongKeyIsNoResult() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        do {
            _ = try await engine.testRecovery(key: .passphrase("no"))
            XCTFail("the passphrase is wrong")
        } catch { XCTAssertEqual(error as? EngineError, .passphraseDoesNotMatch) }
        let status = await engine.keysStatus()
        XCTAssertNil(status.lastTest)
        XCTAssertEqual(regularFiles(under: old.mac.appSupport.appendingPathComponent("recovery")), [])
    }
}
