import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import XCTest

/// Which copy of the library comes back, and what a backup with a problem says.
final class RecoveryFindTests: XCTestCase {
    /// Stores a catalog copy in both clouds that is made from `change` of `source` (the newest one), later than it.
    private func addCopy(
        _ old: OldLibrary, from source: String? = nil, minutesLater: Double, _ change: (DatabaseQueue) throws -> Void
    ) throws -> String {
        try old.addCopy(from: source, minutesLater: minutesLater, change)
    }

    private func expect(_ error: EngineError, _ body: () async throws -> some Any, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await body()
            XCTFail("expected \(error)", file: file, line: line)
        } catch let thrown {
            XCTAssertEqual(thrown as? EngineError, error, file: file, line: line)
        }
    }

    func testADamagedNewestCopyIsSkippedAndSaid() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let good = try XCTUnwrap(old.clouds.hot.names("catalog/").last)
        let bad = try addCopy(old, minutesLater: 60) { _ in }
        // One damaged in its encryption, one whose content is no good catalog any more.
        for cloud in old.clouds.all { try cloud.damage(bad) }
        let worse = try addCopy(old, from: good, minutesLater: 120) { _ in }
        for cloud in old.clouds.all {
            try Age.encrypt(Data(repeating: 7, count: 90_000), recipients: [old.daily.recipient]).write(to: cloud.file(worse))
        }

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let found = try await engine.findLibrary(key: old.passphrase)
        XCTAssertEqual(found.copies.first?.id, good)
        XCTAssertTrue(found.copies.first?.note?.contains("is damaged") == true, found.copies.first?.note ?? "no note")
        XCTAssertFalse(found.copies.contains { $0.id == bad || $0.id == worse })
        try await mac.recover(old.passphrase)
        XCTAssertEqual(try mac.names(), OldLibrary.names)
    }

    /// Damaged in one cloud only: the other one gives it.
    func testACopyThatIsDamagedInOneCloudComesFromTheOther() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let newest = try XCTUnwrap(old.clouds.hot.names("catalog/").last)
        try old.clouds.hot.damage(newest)
        let mac = try old.newMac(self)
        let found = try await mac.open().findLibrary(key: old.passphrase)
        XCTAssertEqual(found.copies.first?.id, newest)
        XCTAssertNil(found.copies.first?.note)
    }

    /// A second Mac with the keys only could save an empty catalog before this version.
    func testAnEmptyNewestCopyIsNotTheLibrary() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let good = try XCTUnwrap(old.clouds.hot.names("catalog/").last)
        let empty = try addCopy(old, minutesLater: 60) { queue in
            try queue.write { db in
                for table in ["remoteDeletion", "uploadJob", "cardFile", "assetPerson", "assetCollection", "assetSubject", "edit"] {
                    try db.execute(sql: "DELETE FROM \(table)")
                }
                try db.execute(sql: "UPDATE person SET coverFaceID = NULL")
                for table in ["face", "asset", "collection", "person"] { try db.execute(sql: "DELETE FROM \(table)") }
            }
        }
        let mac = try old.newMac(self)
        let found = try await mac.open().findLibrary(key: old.passphrase)
        XCTAssertEqual(found.copies.first?.id, good)
        XCTAssertFalse(found.copies.contains { $0.id == empty })
        XCTAssertTrue(found.copies.first?.note?.contains("has no photos. This is the one before it.") == true, found.copies.first?.note ?? "no note")
    }

    func testACopyFromANewerAlbumStops() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        _ = try addCopy(old, minutesLater: 60) { queue in
            try queue.write { try $0.execute(sql: "INSERT INTO grdb_migrations VALUES ('m9-something')") }
        }
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        await expect(.newerAlbumNeeded) { try await engine.findLibrary(key: old.passphrase) }
        XCTAssertFalse(try engine.catalog.hasAssets())
    }

    func testEarlierCopiesAreOfferedAndCanComeBack() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let first = try XCTUnwrap(old.clouds.hot.names("catalog/").last)
        // The newest copy lost most of its photos.
        _ = try addCopy(old, minutesLater: 600) { queue in
            try queue.write { try $0.execute(sql: "UPDATE asset SET deletedAt = importedAt WHERE deletedAt IS NULL AND id > 3") }
        }
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let found = try await engine.findLibrary(key: old.passphrase)
        XCTAssertEqual(found.copies.filter(\.isSuggested).count, 1)
        let suggested = try XCTUnwrap(found.copies.first)
        XCTAssertTrue(suggested.isSuggested)
        XCTAssertEqual(suggested.photos, 3)
        XCTAssertTrue(suggested.note?.contains("many more photos: ") == true, suggested.note ?? "no note")
        let earlier = try XCTUnwrap(found.copies.first { $0.id == first })
        XCTAssertEqual(earlier.photos + earlier.videos, 8)
        XCTAssertTrue(earlier.note?.contains("Photos that you deleted for good after this day can come back.") == true)
        XCTAssertNil(suggested.note?.range(of: "deleted for good"))

        try await engine.recoverLibrary(foundID: found.id, copyID: earlier.id)
        XCTAssertEqual(try mac.names(), OldLibrary.names)
    }

    /// The old Mac was offline when the library moved, and its last copy arrives later than those of the new Mac.
    func testACopyFromAMacThatIsNotActiveIsNotTheFirstChoice() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let ofOldMac = try XCTUnwrap(old.clouds.hot.names("catalog/").last)
        let active = try old.newMac(self)
        let engine = try await active.open()
        try await active.recover(old.passphrase)
        try await active.settle()
        try await engine.setFavourite(assetIDs: [active.id("P1012.JPG")], isFavourite: true)
        try await active.copyCatalog()
        await active.quit()
        let late = RemoteKeys.snapshot(at: active.clock.now().addingTimeInterval(3600), suffix: "zzzz")
        for cloud in old.clouds.all { try FileManager.default.copyItem(at: cloud.file(ofOldMac), to: cloud.file(late)) }

        let mac = try old.newMac(self, name: "Third Mac")
        let found = try await mac.open().findLibrary(key: old.passphrase)
        XCTAssertEqual(found.macName, "New Mac")
        let suggested = try XCTUnwrap(found.copies.first)
        XCTAssertTrue(suggested.isSuggested)
        XCTAssertEqual(suggested.macName, "New Mac")
        let other = try XCTUnwrap(found.copies.first { $0.id == late }, "it can still be chosen")
        XCTAssertFalse(other.isSuggested)
        XCTAssertEqual(other.macName, "Old Mac")
        try await mac.recover(old.passphrase)
        XCTAssertTrue(try mac.asset("P1012.JPG").isFavourite)
    }

    /// Everything is in the same second: a copy that was made just before the library moved is not from "after the move".
    func testTheLastCopyBeforeAMoveInTheSameSecond() async throws {
        let old = try OldLibrary(self, clock: LibraryClock(runs: false))
        try await old.update()
        let last = try XCTUnwrap(old.clouds.hot.names("catalog/").last)
        // A new Mac takes the library over and is lost before its first catalog copy is in a cloud.
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("catalog/") } }
        let lost = try old.newMac(self, name: "Lost Mac")
        try await lost.open()
        try await lost.recover(old.passphrase)
        try await lost.wait("its library information") { old.clouds.all.allSatisfy { $0.names("library/").count == 2 } }
        await lost.quit()
        for cloud in old.clouds.all { cloud.holdUploads(nil) }

        let mac = try old.newMac(self)
        let found = try await mac.open().findLibrary(key: old.passphrase)
        XCTAssertEqual(found.macName, "Lost Mac")
        XCTAssertEqual(found.copies.first?.id, last)
        XCTAssertNil(found.copies.first?.note)
        try await mac.recover(old.passphrase)
        XCTAssertEqual(try mac.names(), OldLibrary.names)
    }

    /// The clock of the second Mac is an hour fast, and the first one is the active one again, without a copy since then.
    func testTheOrderOfTheCopiesNeedsNoClock() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let fast = LibraryClock(old.mac.clock.now().addingTimeInterval(3600))
        let second = try TestMac(self, clouds: old.clouds, name: "Second Mac", clock: fast)
        let engine = try await second.open()
        try await second.recover(old.passphrase)
        try await second.settle()
        try await engine.setFavourite(assetIDs: [second.id("P1012.JPG")], isFavourite: true)
        try await second.copyCatalog()
        await second.quit()

        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("catalog/") } }
        let oldEngine = try await old.mac.open()
        await oldEngine.readLibraryInformation()
        try await oldEngine.takeOverLibrary()
        XCTAssertTrue(try old.mac.asset("P1012.JPG").isFavourite, "the old Mac got the newest state")
        try await old.mac.wait("its library information") { old.clouds.all.allSatisfy { $0.names("library/").count == 3 } }
        await old.mac.quit()
        for cloud in old.clouds.all { cloud.holdUploads(nil) }

        let mac = try old.newMac(self)
        let found = try await mac.open().findLibrary(key: old.passphrase)
        XCTAssertEqual(found.macName, "Old Mac")
        XCTAssertEqual(found.copies.first?.macName, "Second Mac")
        try await mac.recover(old.passphrase)
        XCTAssertTrue(try mac.asset("P1012.JPG").isFavourite)
    }

    /// The catalog copies are gone or unreadable, but the photos are there.
    func testThePhotosComeBackWithoutAnyCatalogCopy() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        for cloud in old.clouds.all { for name in cloud.names("catalog/") { try cloud.remove(name) } }
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let found = try await engine.findLibrary(key: old.paperKey)
        XCTAssertEqual(found.copies.count, 1)
        XCTAssertTrue(found.copies[0].isDetailsOnly)
        XCTAssertEqual(found.copies[0].photos + found.copies[0].videos, 0, "no copy says what it was")
        XCTAssertEqual(
            found.copies[0].note,
            "Album could not open a saved copy of your library, so it uses the details of each photo. Edits, people, favourites, "
                + "and albums that you made after the import do not come back. Photos that you deleted can.")
        XCTAssertEqual(found.copies[0].addedLater, 10, "P1013 and P1014 too: only the catalog knew that they were deleted")
        try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
        try await mac.settle()
        let counts = try engine.catalog.libraryCounts()
        XCTAssertEqual([counts.edits, counts.people], [0, 0])
        XCTAssertFalse(try engine.catalog.allAssets().contains { $0.isFavourite })
        // P1014 was purged: its copy in cloud copy 2 still waits for its removal, and nothing says so any more.
        XCTAssertEqual(try mac.names(), (OldLibrary.names + ["P1013.JPG", "P1014.JPG"]).sorted())
        XCTAssertEqual(try mac.asset("P1010 AI 1.jpg").aiSourceID, try mac.id("P1010.JPG"))
        XCTAssertEqual(try mac.asset("P1010 AI 1.jpg").aiPrompt, "make the sky pink")
    }

    func testForgedLibraryInformationIsIgnoredAndReported() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let name = try XCTUnwrap(old.clouds.hot.names("library/").first)
        let real = try LibraryInformation.open(Data(contentsOf: old.clouds.hot.file(name)), remoteKey: name, daily: old.daily)
        // Somebody with the cloud, who knows both public keys but no key, names their own Mac and their own paper key.
        var forged = real
        (forged.number, forged.suffix) = (9, "zzzz")
        forged.activeMac = .init(id: "their mac", name: "Their Mac")
        let stranger = AgeIdentity.generate()
        forged.recoveryRecipient = stranger.recipient.bech32
        // Sealed with a key of theirs, but encrypted so that ours opens it.
        let sealed = try forged.sealed(daily: stranger)
        let plain = try Age.decrypt(sealed, identities: [old.daily])
        XCTAssertFalse(plain.isEmpty)
        try sealed.write(to: old.clouds.hot.file(forged.remoteKey))
        // The real one again under a higher number.
        try FileManager.default.copyItem(at: old.clouds.hot.file(name), to: old.clouds.hot.file("library/000008-\(real.suffix).json.age"))

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let found = try await engine.findLibrary(key: old.passphrase)
        XCTAssertEqual(found.macName, "Old Mac")
        XCTAssertTrue(found.copies[0].note?.contains(InformationReading.invalidMessage) == true)
        try await mac.recover(old.passphrase)
        try await mac.settle()
        XCTAssertEqual(try mac.savedConfig().recipients[1], real.recoveryRecipient, "not the paper key of somebody else")
        let status = await engine.recoveryStatus()
        XCTAssertTrue(status.message?.contains(InformationReading.invalidMessage) == true, status.message ?? "no message")
        // The new information of this Mac counts, with the next number after the real one.
        XCTAssertNotNil(old.clouds.cold.names("library/").first { $0.hasPrefix("library/000002-") })

        // The old Mac does not believe it either.
        let before = try await old.mac.open()
        await before.tendLibrary()
        let active = await before.keysStatus().activeMac
        XCTAssertEqual(active.name, "New Mac")
    }

    /// Only cloud copy 1 has the newest copy, and it does not list its copies. Its photos are listed all the same, so nothing
    /// else says that a newer copy can be there.
    func testAnOlderCopyIsNotSuggestedWithoutAWord() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let newest = try XCTUnwrap(old.clouds.hot.names("catalog/").last)
        try old.clouds.cold.remove(newest)
        let engine = try await old.mac.open()
        try await old.mac.settle()
        old.clouds.hot.refuseLists { $0 == "catalog/" }
        let mac = try old.newMac(self)
        let found = try await mac.open().findLibrary(key: old.passphrase)
        XCTAssertNotEqual(found.copies.first?.id, newest)
        XCTAssertEqual(found.copies.first?.note, "Cloud copy 1 did not answer.")
        let result = try await engine.testRecovery(key: old.passphrase)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.problems.filter { $0 == "Cloud copy 1 did not answer." }.count, 1, "\(result.problems)")
    }

    /// An SFTP server lists a folder that is not there as an empty one.
    func testAFolderThatIsNotThereIsNoEmptyPlace() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        old.clouds.hot.folderIsMissing = true
        let mac = try old.newMac(self)
        let found = try await mac.open().findLibrary(key: old.passphrase)
        XCTAssertEqual(found.copies.first?.note, "The backup folder of Cloud copy 1 is not there.")
        let result = try await engine.testRecovery(key: old.passphrase)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.problems.filter { $0.contains("Cloud copy 1") }, ["The backup folder of Cloud copy 1 is not there."])
    }

    /// The names of the copies are times on two clocks: a damaged copy of the active Mac can have the earlier one.
    func testADamagedCopyWithAnEarlierNameIsSaid() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let ofOldMac = try XCTUnwrap(old.clouds.hot.names("catalog/").last)
        // The clock of the new Mac is an hour slow.
        let slow = LibraryClock(old.mac.clock.now().addingTimeInterval(-3600))
        let active = try TestMac(self, clouds: old.clouds, name: "Slow Mac", clock: slow)
        try await active.open()
        try await active.recover(old.passphrase)
        try await active.settle()
        await active.quit()
        let ofNewMac = Set(old.clouds.hot.names("catalog/")).filter { $0 != ofOldMac && old.clouds.hot.uploads.contains($0) }
        let damaged = try XCTUnwrap(ofNewMac.sorted().last)
        XCTAssertLessThan(damaged, ofOldMac)
        for cloud in old.clouds.all { for name in ofNewMac where !cloud.names(name).isEmpty { try cloud.damage(name) } }

        let mac = try old.newMac(self, name: "Third Mac")
        let found = try await mac.open().findLibrary(key: old.passphrase)
        XCTAssertEqual(found.copies.first?.id, ofOldMac)
        XCTAssertTrue(found.copies.first?.note?.contains("is damaged. It can be newer than this one.") == true, found.copies.first?.note ?? "no note")
    }

    /// A place that does not answer is never an empty one.
    func testNoAnswerIsNoEmptyBackup() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        for cloud in old.clouds.all { cloud.isDown = true }
        await expect(.backupCheckFailed("Cloud copy 1 and cloud copy 2")) { try await engine.findLibrary(key: old.passphrase) }
        for cloud in old.clouds.all { cloud.isDown = false }
        // The copies are listed but cannot be downloaded: that is no damaged copy, and no older one is suggested.
        for cloud in old.clouds.all { cloud.refuseDownloads { $0.hasPrefix("catalog/") } }
        do {
            _ = try await engine.findLibrary(key: old.passphrase)
            XCTFail("the newest copy could not be read")
        } catch {
            XCTAssertNotEqual(error as? EngineError, .nothingToRecover)
        }
        XCTAssertFalse(try engine.catalog.hasAssets())
    }

    func testUnreadLibraryInformationIsNoOldBackup() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        for cloud in old.clouds.all { cloud.refuseLists { $0.hasPrefix("library/") } }
        await expect(.backupCheckFailed("Cloud copy 1 and cloud copy 2")) { try await engine.findLibrary(key: old.passphrase) }
        // One place is enough to know which backup it is.
        old.clouds.cold.refuseLists(nil)
        let found = try await engine.findLibrary(key: old.passphrase)
        XCTAssertFalse(found.needsBothKeys)
        XCTAssertFalse(try engine.catalog.hasAssets())
    }

    func testAnEmptyPlaceHasNothingToRecover() async throws {
        let clouds = try TestClouds(self)
        let mac = try TestMac(self, clouds: clouds, name: "New Mac")
        let engine = try await mac.open()
        do {
            _ = try await engine.findLibrary(key: .passphrase("x"))
            XCTFail("nothing is there")
        } catch {}
        XCTAssertEqual(clouds.hot.uploads + clouds.cold.uploads, [])
    }

    /// Photos in Cold Archive take hours to read, so another place is needed.
    func testColdArchiveAloneIsNotEnough() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self, places: ["cold"])
        mac.config.destinations[0].storageClass = "DEEP_ARCHIVE"
        let engine = try await mac.open()
        await expect(.onlyColdArchive) { try await engine.findLibrary(key: old.passphrase) }

        // With cloud copy 1 it works, and no photo is read from the archive.
        old.clouds.cold.forgetLog()
        let both = try old.newMac(self, name: "Next Mac")
        both.config.destinations[1].storageClass = "DEEP_ARCHIVE"
        try await both.open()
        try await both.recover(old.passphrase)
        try await both.settle()
        XCTAssertEqual(try both.names(), OldLibrary.names)
        XCTAssertEqual(old.clouds.cold.downloads.filter { $0.hasPrefix("20") }, [])
    }

    /// A name in a cloud can be anything: in a details file and in a catalog copy. No file goes outside of its folder.
    func testANameFromACloudIsNoPath() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        _ = try addCopy(old, minutesLater: 60) { queue in
            try queue.write { try $0.execute(sql: "UPDATE asset SET originalName = '../../../P1012 out.JPG' WHERE originalName = 'P1012.JPG'") }
        }
        for (index, name) in ["../../../details out.JPG", "/private/tmp/roll leading.JPG", ".."].enumerated() {
            var asset = try old.asset("P1015.JPG")
            let picture = try TestPictures.jpeg(seed: 400 + index)
            var hasher = SHA256Hasher()
            hasher.update(picture)
            (asset.contentHash, asset.byteSize, asset.originalName, asset.remoteID) = (hasher.hex(), Int64(picture.count), name, RemoteID.make())
            let recipients = [try old.daily.recipient]
            let original = try Age.encrypt(picture, recipients: recipients)
            let details = try Age.encrypt(Sidecar(asset: asset, collections: [], subjects: [], aiSource: nil).encoded(), recipients: recipients)
            for cloud in old.clouds.all {
                try original.write(to: cloud.file(RemoteKeys.original(asset)))
                try details.write(to: cloud.file(RemoteKeys.sidecar(asset)))
            }
        }
        for gigabytes in [100, 19] as [Int64] {
            let mac = try old.newMac(self, name: "Mac with \(gigabytes)")
            // Below the floor an original comes when it is opened.
            let copies = StandInCopies()
            let engine = try await mac.open {
                $0.freeBytes = { _ in gigabytes * 1_000_000_000 }
                $0.copies = copies.maker
                $0.mayMakeCopies = { true }
            }
            try await mac.recover(old.passphrase)
            try await mac.settle()
            let photos = try engine.catalog.search(SearchQuery())
            XCTAssertEqual(photos.count, OldLibrary.names.count + 3)
            for photo in photos {
                let url = try await engine.originalURL(assetID: XCTUnwrap(photo.id)).standardizedFileURL
                let folder = mac.config.libraryRoot.appendingPathComponent(RemoteKeys.folder(for: photo.captureDate, offsetSeconds: nil))
                XCTAssertEqual(url.deletingLastPathComponent().path, folder.standardizedFileURL.path, photo.originalName)
                XCTAssertEqual(try sha256Hex(of: url), photo.contentHash)
            }
            let names = try Set(engine.catalog.allAssets().map(\.originalName))
            XCTAssertTrue(names.isSuperset(of: [".._.._.._details out.JPG", "_private_tmp_roll leading.JPG"]), "\(names)")
            await mac.quit()
        }
        let strays = regularFiles(under: old.clouds.root).filter { $0.hasSuffix("out.JPG") && !$0.contains("/Library/2025/06/") && !$0.contains("/restored/") }
        XCTAssertEqual(strays.filter { !$0.contains("Restored") }, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/private/tmp/roll leading.JPG"))
    }

    /// A place whose password the keychain refuses, or whose server nobody trusts yet, is not looked through. It can hold a newer
    /// copy, so Album says it.
    func testAPlaceThatIsLeftOutIsNamed() async throws {
        struct Refused: Error {}
        let old = try OldLibrary(self)
        try await old.update()
        for isTrusted in [true, false] {
            let mac = try old.newMac(self)
            if !isTrusted { mac.config.destinations[0].hostKey = nil }
            let left = mac.config.destinations[isTrusted ? 1 : 0]
            let engine = try await mac.open { hooks in
                hooks.readSecret = { account, _ in
                    if isTrusted, account == Engine.secretAccount("cold") { throw Refused() }
                    return "secret"
                }
            }
            let sentence = "Album did not look in \(left.placeName): "
                + (isTrusted ? "it cannot read the password in the keychain." : "its server is not trusted yet. Test the connection there.")
            let found = try await engine.findLibrary(key: old.passphrase)
            let note = try XCTUnwrap(found.copies.first?.note)
            XCTAssertTrue(note.contains(sentence), note)
            let result = try await engine.testRecovery(key: old.passphrase)
            XCTAssertFalse(result.ok)
            XCTAssertTrue(result.problems.contains(sentence), "\(result.problems)")
            await mac.quit()
        }
        // No place at all can be read.
        let mac = try old.newMac(self)
        let engine = try await mac.open { $0.readSecret = { _, _ in throw Refused() } }
        do {
            _ = try await engine.findLibrary(key: old.passphrase)
            XCTFail("nothing to look in")
        } catch {
            XCTAssertEqual(error.localizedDescription.components(separatedBy: "Album did not look in ").count, 3, error.localizedDescription)
        }
    }

    func testASearchIsValidForThirtyMinutes() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let first = try await engine.findLibrary(key: old.passphrase)
        let second = try await engine.findLibrary(key: old.passphrase)
        await expect(.findAgain) { try await engine.recoverLibrary(foundID: first.id, copyID: first.copies[0].id) }
        await expect(.findAgain) { try await engine.recoverLibrary(foundID: second.id, copyID: "catalog/other") }
        mac.clock.advance(days: 31.0 / (24 * 60))
        await expect(.findAgain) { try await engine.recoverLibrary(foundID: second.id, copyID: second.copies[0].id) }
        // Nothing of it stays on the disk.
        XCTAssertEqual(regularFiles(under: mac.appSupport.appendingPathComponent("recovery")), [])
        XCTAssertFalse(try engine.catalog.hasAssets())
    }

    func testOneFieldTakesBothKeys() {
        XCTAssertEqual(RecoveryKey.parse("correct horse"), .passphrase("correct horse"))
        XCTAssertEqual(RecoveryKey.parse(" age-secret-key-1abc\n def "), .paperKey("AGE-SECRET-KEY-1ABCDEF"))
        XCTAssertEqual(RecoveryKey.parse(" with spaces "), .passphrase(" with spaces "))
    }
}
