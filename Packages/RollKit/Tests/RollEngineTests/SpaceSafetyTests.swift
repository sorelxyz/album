import Darwin
import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// What can go wrong around a removal: an older Album that reads the settings, a recovery test that is too old, a disk that
/// refuses, places that need long, and a file that comes back at the wrong moment.
final class SpaceSafetyTests: XCTestCase {
    // MARK: - The settings, read by an older Album

    /// The fields that Album 2 reads for its own rule: with `evictionEnabled` it removes originals after `keepLocalDays`,
    /// and asks no place.
    private struct Album2Config: Decodable, Equatable {
        var evictionEnabled: Bool
        var keepLocalDays: Int
        var localCacheBytes: Int64
    }

    private func album2(_ library: SpaceLibrary) throws -> Album2Config {
        try JSONDecoder().decode(Album2Config.self, from: Data(contentsOf: library.mac.config.configURL))
    }

    func testAnOlderAlbumFindsItsOwnRuleOff() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(limit: nil)
        let before = try album2(library)
        for limit in [25_000_000_000, nil, 0, 10_000_000_000, 5, nil] as [Int64?] {
            try await engine.setOriginalsLimit(limit)
            let status = await engine.spaceStatus()
            XCTAssertEqual(status.limitBytes, limit)
            let saved = try album2(library)
            XCTAssertFalse(saved.evictionEnabled, "\(String(describing: limit))")
            XCTAssertEqual(saved, before, "the old numbers stay as they were")
        }
    }

    /// Somebody turned the old rule on by hand. That is no limit of this Album.
    func testAnOldRuleInTheFileIsNoLimit() async throws {
        let library = try await SpaceLibrary(self)
        let file = library.mac.config.configURL
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["evictionEnabled"] = true
        json["keepLocalDays"] = 3
        json["localCacheBytes"] = 0
        try JSONSerialization.data(withJSONObject: json).write(to: file)

        let engine = try await library.mac.open {
            $0.copies = library.maker
            $0.mayMakeCopies = { true }
        }
        let status = await engine.spaceStatus()
        XCTAssertNil(status.limitBytes)
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, .noNeed)
        try library.assertStays()
        // An older Album that starts next must not find it either.
        XCTAssertEqual(try album2(library), Album2Config(evictionEnabled: false, keepLocalDays: 3, localCacheBytes: 0))
    }

    /// Everything else that saves the settings keeps the limit, and leaves the old rule off.
    func testEveryOtherSettingKeepsTheLimit() async throws {
        let library = try await SpaceLibrary(self)
        let limit: Int64 = 25_000_000_000
        let engine = try await library.open(limit: limit, start: true)
        func check(_ what: String, _ mac: TestMac? = nil) throws {
            let mac = mac ?? library.mac
            XCTAssertEqual(try mac.savedConfig().originalsLimit, limit, what)
            let old = try JSONDecoder().decode(Album2Config.self, from: Data(contentsOf: mac.config.configURL))
            XCTAssertFalse(old.evictionEnabled, what)
        }
        try await engine.setUploadsPaused(true)
        try check("pause")
        try await engine.setUploadsPaused(false)
        var place = TestMac.place(library.clouds.cold)
        place.endpoint = "https://s3.other.test"
        try await engine.saveDestination(place, secret: nil)
        try check("a place")
        await engine.remember(PlaceFacts(deleteLock: true), of: place)
        try check("facts of a place")
        try await engine.changeConfig {
            $0.shareStorage = ShareStorageSettings(endpoint: "https://s3.a.test", region: "r", bucket: "b", accessKeyID: "k")
        }
        try check("sharing")
        try await library.mac.settle()
        await library.mac.quit()

        let other = try TestMac(self, clouds: library.clouds, name: "Other Mac", clock: library.mac.clock)
        other.config.originalsLimit = limit
        try await other.open()
        try await other.recover(.passphrase(SpaceLibrary.passphrase))
        try check("a recovery", other)
    }

    // MARK: - The recovery test

    private func block(_ library: SpaceLibrary) async throws -> String? {
        let reason = await library.mac.engine?.removeOriginal(assetID: try library.mac.id("A.JPG"))
        try library.assertStays()
        guard case .blocked(let block) = reason else { return nil }
        return block.message
    }

    /// The page of the keys gets the same reason as the space.
    private func assertReason(
        _ reason: RecoveryTestReason, _ library: SpaceLibrary, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let block = try await block(library)
        XCTAssertEqual(block, reason.message, file: file, line: line)
        let keys = await library.mac.engine?.keysStatus()
        XCTAssertEqual(keys?.testReason, reason, file: file, line: line)
        XCTAssertNotNil(keys?.lastTest, file: file, line: line)
    }

    func testARecoveryTestCountsForSixMonths() async throws {
        let library = try await SpaceLibrary(self)
        library.mac.clock.advance(days: 171)  // `SpaceLibrary` is 8 days old.
        try await library.open()
        let path = try library.path()
        let reason = await library.mac.engine?.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertNil(reason)
        try library.assertGone(from: path)
    }

    /// The paper key alone proves it too.
    func testARecoveryTestWithThePaperKeyCounts() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        let engine = try XCTUnwrap(library.mac.engine)
        try await engine.changePassphrase("five other quiet words here")
        try await assertReason(.passphraseChanged, library)
        await engine.changeLibraryState { state in
            // What `testRecovery` writes after a test in which only the paper key was typed.
            state.lastTest?.keyKind = .paperKey
            let number = state.lastTestSetup?.passphrase ?? 1
            state.lastTestSetup?.passphrase = number + 1
        }
        let keys = await engine.keysStatus()
        XCTAssertNil(keys.testReason)
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertNil(reason)
    }

    func testAnOldRecoveryTestDoesNotCount() async throws {
        let library = try await SpaceLibrary(self)
        library.mac.clock.advance(days: 173)
        try await library.open(start: true)
        try await library.mac.wait("a look at the space") { await library.mac.engine?.isSpaceWorkDone == true }
        try await assertReason(.tooOld, library)
        let status = await library.mac.engine?.spaceStatus()
        XCTAssertEqual(status?.blockedReason, RecoveryTestReason.tooOld.message)

        // The clock of the Mac was set back.
        library.mac.clock.advance(days: -120)
        try await library.open()
        try await assertReason(.tooOld, library)
    }

    /// The date of the test is in the future: nobody knows how old it is.
    func testARecoveryTestFromTheFutureDoesNotCount() async throws {
        let library = try await SpaceLibrary(self)
        library.mac.clock.advance(days: -60)
        try await library.open()
        try await assertReason(.tooOld, library)
    }

    func testANewPassphraseNeedsANewRecoveryTest() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        try await library.mac.engine?.changePassphrase("five other quiet words here")
        try await assertReason(.passphraseChanged, library)
    }

    func testANewPaperKeyNeedsANewRecoveryTest() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        let other = AgeIdentity.generate().recipient.bech32
        try await library.mac.engine?.changeConfig { $0.recipients[1] = other }
        try await assertReason(.paperKeyChanged, library)
    }

    /// The new place is good: it has every file. The test did not look at it.
    func testAReplacedPlaceNeedsANewRecoveryTest() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(start: true)
        // The same bucket under another address, for example.
        var place = TestMac.place(library.clouds.cold)
        place.endpoint = "https://s3.other.test"
        try await engine.setOriginalsLimit(nil)
        try await engine.saveDestination(place, secret: nil)
        try await library.mac.settle()
        try await engine.setOriginalsLimit(0)
        try await library.mac.wait("a look at the space") { await engine.isSpaceWorkDone }
        try await assertReason(.placeChanged, library)
    }

    // MARK: - The places

    /// Two places that read a long video back before they answer. One needs twice as long as the other, and the answer of
    /// the quick one is minutes old when the slow one is ready.
    func testTheAnswersCountLongerForALongVideo() async throws {
        let library = try await SpaceLibrary(self)
        // A video of 1 GB, with every time divided by 100.
        let engine = try await library.open(change: {
            $0.answersCount = { bytes in SpaceRule.confirmed(bytes: bytes == 0 ? 0 : 1_000_000_000) / 100 }
        })
        for (cloud, time) in [(library.clouds.hot, 0.7), (library.clouds.cold, 1.4)] {
            cloud.onVerify { key in
                if !key.hasSuffix(".json.age") { try? await Task.sleep(for: .seconds(time)) }
            }
        }
        let path = try library.path()
        for cloud in library.clouds.all { cloud.forgetLog() }
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertNil(reason)
        try library.assertGone(from: path)
        for cloud in library.clouds.all {
            XCTAssertEqual(cloud.verifies.filter { !$0.hasSuffix(".json.age") }.count, 1, "nobody reads it back twice")
        }
    }

    /// Two places that read a long video back so slowly that the first answer is too old before the second one comes. The
    /// original stays. A try costs a hash and reads the video back at both, so there is one a day.
    func testTwoSlowPlacesAreAskedOnceADay() async throws {
        let library = try await SpaceLibrary(self)
        // A video of 1 GB at 3.3 and 1.7 MB/s, with every time divided by 1000.
        let slow: (inout EngineTestHooks) -> Void = {
            $0.answersCount = { bytes in SpaceRule.confirmed(bytes: bytes == 0 ? 0 : 1_000_000_000) / 1000 }
        }
        for (cloud, time) in [(library.clouds.hot, 0.3), (library.clouds.cold, 0.6)] {
            cloud.onVerify { key in
                if !key.hasSuffix(".json.age") { try? await Task.sleep(for: .seconds(time)) }
            }
        }
        var engine = try await library.open(change: slow)
        let id = try library.mac.id("A.JPG"), path = try library.path()
        var reason = await engine.removeOriginal(assetID: id)
        XCTAssertEqual(reason, .answersTooOld)
        for cloud in library.clouds.all { cloud.forgetLog() }
        reason = await engine.removeOriginal(assetID: id)
        XCTAssertEqual(reason, .answersTooOld)
        XCTAssertEqual(library.clouds.all.flatMap(\.verifies), [], "nobody asks again")

        // Also after a restart, and the settings say it.
        engine = try await library.open(start: true, change: slow)
        try await library.mac.wait("a look at the space") { await engine.isSpaceWorkDone }
        XCTAssertEqual(library.clouds.all.flatMap(\.verifies), [], "nobody asks after a restart")
        let status = await engine.spaceStatus()
        XCTAssertEqual(status.blockedReason, "Both backup places need too long to confirm A.JPG, so Album tries again tomorrow.")
        try library.assertStays(at: path)

        // The next day, with a better network.
        for cloud in library.clouds.all { cloud.onVerify(nil) }
        library.mac.clock.advance(days: 1.1)
        engine = try await library.open()
        reason = await engine.removeOriginal(assetID: id)
        XCTAssertNil(reason)
        try library.assertGone(from: path)
    }

    /// One place is away while uploads to the other one change the catalog all the time. The original is read once, and not
    /// again before the place answers.
    func testAPlaceThatIsAwayIsAskedBeforeTheOriginalIsReadAgain() async throws {
        let library = try await SpaceLibrary(self)
        let reads = Mutex(0)
        let engine = try await library.open(limit: 0, change: {
            $0.removalStep = { if $0 == .fileChecked { reads.withLock { $0 += 1 } } }
        })
        library.clouds.hot.isDown = true
        for cloud in library.clouds.all { cloud.forgetLog() }
        await engine.start()
        for _ in 0..<35 {
            try library.change("UPDATE asset SET originalName = originalName")
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(reads.withLock { $0 }, 1)
        // The pause between two looks grows: 4 seconds after the first, and then 8.
        let asked = library.clouds.cold.verifies.filter { $0.hasSuffix(".json.age") }.count
        XCTAssertLessThanOrEqual(asked, 2)
        try library.assertStays()
        let status = await engine.spaceStatus()
        XCTAssertEqual(status.blockedReason, SpaceBlock.noAnswer(place: DestinationSettings.placeName(id: "hot", kind: nil)).message)

        library.clouds.hot.isDown = false
        try await library.mac.wait("the original to leave") {
            try library.change("UPDATE asset SET originalName = originalName")
            return try library.mac.asset("A.JPG").localPath == nil
        }
        XCTAssertEqual(reads.withLock { $0 }, 2)
    }

    /// The other Mac takes the library over while the places answer.
    func testAnotherMacTakesOverWhileThePlacesAnswer() async throws {
        let library = try await SpaceLibrary(self)
        let other = try TestMac(self, clouds: library.clouds, name: "Other Mac", clock: library.mac.clock)
        try await other.open()
        let engine = try await library.open(change: { $0.informationCounts = .zero })
        let isFirst = Mutex(true)
        library.clouds.hot.onVerify { _ in
            guard isFirst.withLock({ value in defer { value = false }; return value }) else { return }
            do {
                try await other.recover(.passphrase(SpaceLibrary.passphrase))
                try await other.settle()
            } catch {
                XCTFail("\(error)")
            }
        }
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertFalse(isFirst.withLock { $0 })
        XCTAssertEqual(reason, .blocked(.notActiveMac))
        try library.assertStays()
    }

    // MARK: - A disk that refuses

    /// A file that is locked in the Finder. Each try costs a hash and two answers, so there is one try a day.
    func testARefusedRemovalWaitsForADay() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        let engine = try await library.open(limit: nil)
        let paths = try (library.path(), library.path("B.JPG"))
        XCTAssertEqual(chflags(paths.0, UInt32(UF_IMMUTABLE)), 0)
        addTeardownBlock { chflags(paths.0, 0) }
        // The locked one comes first.
        try library.change("UPDATE asset SET lastUsedAt = datetime(importedAt, '+2 hours') WHERE originalName = 'B.JPG'")
        try await engine.setOriginalsLimit(0)
        await engine.start()
        try await library.mac.wait("the other photo") { try library.mac.asset("B.JPG").localPath == nil }
        try await library.mac.wait("a look at the space") { await engine.isSpaceWorkDone }
        try library.assertStays(at: paths.0)

        for cloud in library.clouds.all { cloud.forgetLog() }
        try await Task.sleep(for: .seconds(5))
        XCTAssertEqual(library.clouds.all.flatMap(\.verifies), [], "nobody asks again")
        let reason = "macOS does not let Album remove A.JPG now, so Album tries again tomorrow."
        var status = await engine.spaceStatus()
        XCTAssertEqual(status.blockedReason, reason)

        // Also after a restart.
        let next = try await library.open(limit: 0, start: true)
        try await library.mac.wait("a look at the space") { await next.isSpaceWorkDone }
        XCTAssertEqual(library.clouds.all.flatMap(\.verifies), [], "nobody asks after a restart")
        status = await next.spaceStatus()
        XCTAssertEqual(status.blockedReason, reason)

        // The next day, unlocked.
        chflags(paths.0, 0)
        library.mac.clock.advance(days: 1.1)
        _ = try await library.open(limit: 0, start: true)
        try await library.mac.wait("the locked photo") { try library.mac.asset("A.JPG").localPath == nil }
        try library.assertGone(from: paths.0)
    }

    // MARK: - A file that did not go

    /// A stop after the file got its leaving name, and then another file took the old name.
    func testAFileWithItsLeavingNameComesBack() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(change: {
            $0.removalStep = { if $0 == .renamed { throw SpaceRemovalTests.Stop() } }
        })
        let path = try library.path()
        _ = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        let mine = Data("the picture that somebody saved here".utf8)
        try mine.write(to: URL(fileURLWithPath: path))

        let next = try await library.open(limit: nil)
        await next.settleLeavingOriginals()
        XCTAssertEqual(FileManager.default.contents(atPath: path), mine)
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(names, ["A (2).JPG", "A.JPG"])
        try library.assertStays(at: folder.appendingPathComponent("A (2).JPG").path)
        XCTAssertEqual(try next.catalog.leavingOriginals().count, 0)
    }

    /// As long as the hidden file cannot get a name, it is not forgotten.
    func testAHiddenFileIsNotForgotten() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(change: {
            $0.removalStep = { if $0 == .renamed { throw SpaceRemovalTests.Stop() } }
        })
        let path = try library.path()
        _ = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }

        var next = try await library.open(limit: nil)
        await next.settleLeavingOriginals()
        XCTAssertEqual(try next.catalog.leavingOriginals().count, 1)

        // The disk of the library is not connected.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        let root = library.mac.library
        try FileManager.default.moveItem(at: root, to: root.appendingPathExtension("away"))
        await next.settleLeavingOriginals()
        XCTAssertEqual(try next.catalog.leavingOriginals().count, 1)
        try FileManager.default.moveItem(at: root.appendingPathExtension("away"), to: root)

        next = try await library.open(limit: nil)
        await next.settleLeavingOriginals()
        try library.assertStays(at: path)
        XCTAssertEqual(try next.catalog.leavingOriginals().count, 0)
    }

    /// The hidden file waits for its name, and the original came back from a cloud into another folder meanwhile. A second
    /// removal must not forget the first file.
    func testASecondRemovalWaitsForTheFirstHiddenFile() async throws {
        let library = try await SpaceLibrary(self)
        var engine = try await library.open(change: {
            $0.removalStep = { if $0 == .renamed { throw SpaceRemovalTests.Stop() } }
        })
        let path = try library.path(), id = try library.mac.id("A.JPG")
        _ = await engine.removeOriginal(assetID: id)
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try library.change("UPDATE asset SET captureDate = datetime(captureDate, '-3 months')")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        engine = try await library.open()
        await engine.settleLeavingOriginals()
        let second = try await engine.originalURL(assetID: id).path
        XCTAssertNotEqual(URL(fileURLWithPath: second).deletingLastPathComponent().path, folder)
        library.mac.clock.advance(days: 1)
        for cloud in library.clouds.all { cloud.forgetLog() }
        var reason = await engine.removeOriginal(assetID: id)
        XCTAssertEqual(reason, .notSettled)
        XCTAssertEqual(library.clouds.all.flatMap(\.verifies), [])
        try library.assertStays(at: second)
        XCTAssertEqual(try engine.catalog.leavingOriginals().map(\.path), [path])

        // The disk lets Album write again.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        await engine.settleLeavingOriginals()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), ["A.JPG"])
        XCTAssertEqual(FileManager.default.contents(atPath: path), library.bytes["A.JPG"])
        reason = await engine.removeOriginal(assetID: id)
        XCTAssertNil(reason)
        try library.assertGone(from: second)
    }

    // MARK: - A download at the wrong moment

    /// While an original comes back, a recovery puts another catalog in place: the number means another photo now.
    func testADownloadIsNotGivenToAnotherPhoto() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertNil(reason)
        let other = String(repeating: "ab", count: 32), database = engine.catalog.database
        for cloud in library.clouds.all {
            cloud.onDownload { _ in
                try? await database.write { try $0.execute(sql: "UPDATE asset SET contentHash = ?", arguments: [other]) }
            }
        }
        do {
            let url = try await engine.originalURL(assetID: try library.mac.id("A.JPG"))
            XCTFail("the other photo got \(url.lastPathComponent)")
        } catch {}
        XCTAssertNil(try library.mac.asset("A.JPG").localPath)
    }

    func testNothingIsDownloadedWhileALibraryIsLoaded() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let id = try library.mac.id("A.JPG")
        let reason = await engine.removeOriginal(assetID: id)
        XCTAssertNil(reason)
        await engine.setLoading(true)
        do {
            _ = try await engine.originalURL(assetID: id)
            XCTFail("downloaded during a recovery")
        } catch {
            XCTAssertEqual(error as? EngineError, .recoveryInProgress)
        }
        XCTAssertNil(try library.mac.asset("A.JPG").localPath)
        await engine.setLoading(false)
        _ = try await engine.originalURL(assetID: id)
        try library.assertStays()
    }

    /// The first thing is the note that somebody wants it, also when no place can give it now.
    func testARequestIsAUse() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let id = try library.mac.id("A.JPG")
        _ = await engine.removeOriginal(assetID: id)
        for cloud in library.clouds.all { cloud.isDown = true }
        let before = library.mac.clock.now()
        do {
            _ = try await engine.originalURL(assetID: id)
            XCTFail("no place can answer")
        } catch {}
        let used = try await engine.catalog.database.read {
            try Date.fetchOne($0, sql: "SELECT lastUsedAt FROM asset WHERE id = ?", arguments: [id])
        }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(used).timeIntervalSince(before), -1)
    }

    // MARK: - A card file whose original left

    /// A photo that names its camera: only such a file can leave a card.
    private func rawLibrary() async throws -> SpaceLibrary {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CardPhoto-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = folder.appendingPathComponent("P1000001.RW2")
        try FileManager.default.copyItem(at: Fixtures.require(Fixtures.rw2), to: photo)
        return try await SpaceLibrary(self, names: ["P1000001.RW2"], sources: [photo])
    }

    /// The photo is on the card, in both clouds, and not on this Mac.
    private func cardOfAnOriginalThatLeft(_ library: SpaceLibrary) async throws -> (engine: Engine, cardID: String, file: URL) {
        let card = library.mac.root.appendingPathComponent("Card", isDirectory: true)
        let file = card.appendingPathComponent("DCIM/100_PANA/P1000001.RW2")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = try XCTUnwrap(library.bytes["P1000001.RW2"])
        try bytes.write(to: file)
        let volume = MountedVolume(url: card, name: "LUMIX", volumeUUID: nil, isRemovable: true)
        let engine = try await library.open(limit: nil)
        await engine.handleMountedForTesting(volume)
        let cards = await engine.cards()
        let cardID = try XCTUnwrap(cards.first).id
        let items = try await engine.reviewItems(cardID: cardID)
        try await engine.startImport(cardID: cardID, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true, collections: []) })
        await engine.waitForImport()
        library.mac.clock.advance(days: 8)
        try await engine.setOriginalsLimit(0)
        let path = try library.path("P1000001.RW2")
        let reason = await engine.removeOriginal(assetID: try library.mac.id("P1000001.RW2"))
        XCTAssertNil(reason)
        try library.assertGone("P1000001.RW2", from: path)
        return (engine, cardID, file)
    }

    func testACardFileGoesWhenBothPlacesConfirmIt() async throws {
        let library = try await rawLibrary()
        let (engine, cardID, file) = try await cardOfAnOriginalThatLeft(library)
        for cloud in library.clouds.all { cloud.forgetLog() }
        let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)
        XCTAssertEqual(result, CleanResult(deleted: 1, refused: 0, skippedNotKept: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        for cloud in library.clouds.all { XCTAssertEqual(cloud.verifies.count, 2, "\(cloud.id) was not asked") }
        try library.assertInBothPlaces("P1000001.RW2")
    }

    /// The catalog says "verified" all the time. Only the answers of now count.
    func testACardFileStaysWithoutTwoAnswers() async throws {
        let library = try await rawLibrary()
        let (engine, cardID, file) = try await cardOfAnOriginalThatLeft(library)
        func assertRefused(_ what: String) async throws {
            let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)
            XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0), what)
            XCTAssertEqual(FileManager.default.contents(atPath: file.path), library.bytes["P1000001.RW2"], what)
        }
        for cloud in library.clouds.all {
            cloud.isDown = true
            try await assertRefused("\(cloud.id) is away")
            cloud.isDown = false
        }
        try await engine.setUploadsPaused(true)
        try await assertRefused("the uploads are paused")
        try await engine.setUploadsPaused(false)

        // One cloud lost it.
        let id = try library.mac.id("P1000001.RW2")
        let job = try XCTUnwrap(try engine.catalog.jobs(assetID: id).first { $0.destinationID == "hot" && $0.role == .original })
        try FileManager.default.removeItem(at: library.clouds.hot.file(job.remoteKey))
        try await assertRefused("hot lost it")
    }

    // MARK: - Recently Deleted

    /// Somebody saved an own version over the original. "Delete now" is about the photo, not about that file.
    func testAPurgeLeavesAnotherFileWhereItIs() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        let engine = try await library.open(limit: nil)
        let paths = try (library.path(), library.path("B.JPG"))
        let mine = Data("the edit that somebody saved here".utf8)
        try mine.write(to: URL(fileURLWithPath: paths.0))
        let ids = try [library.mac.id("A.JPG"), library.mac.id("B.JPG")]
        try await engine.deleteAssets(ids: ids)
        let result = try await engine.purgeDeleted(ids: ids)
        XCTAssertEqual(result.purged, 2)
        XCTAssertEqual(result.failed, 0, result.message ?? "")
        XCTAssertEqual(FileManager.default.contents(atPath: paths.0), mine)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.1))
        XCTAssertNil(try engine.catalog.asset(id: ids[0])?.localPath)
    }

    /// What `trashItem` got: the name and the content of each file. It can refuse.
    private final class Trash: Sendable {
        private let state = Mutex<(files: [String: Data], refuses: Bool)>(([:], false))
        var files: [String: Data] { state.withLock { $0.files } }
        func refuse(_ refuses: Bool) { state.withLock { $0.refuses = refuses } }
        func take(_ url: URL) throws {
            if state.withLock({ $0.refuses }) { throw CocoaError(.fileWriteNoPermission) }
            let data = try Data(contentsOf: url)
            state.withLock { $0.files[url.lastPathComponent] = data }
            try FileManager.default.removeItem(at: url)
        }
    }

    private func names(besides path: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: (path as NSString).deletingLastPathComponent).sorted()
    }

    /// The same in the last moment, after the original was read: an app that saves puts a new file at the path.
    func testAPurgeTakesOnlyTheFileThatItRead() async throws {
        let library = try await SpaceLibrary(self)
        let trash = Trash(), mine = Data("the edit that somebody saved here".utf8), place = Mutex("")
        let engine = try await library.open(limit: nil, change: {
            $0.trashItem = { try trash.take($0) }
            $0.beforeTrash = { try mine.write(to: URL(fileURLWithPath: place.withLock { $0 }), options: .atomic) }
        })
        let path = try library.path(), id = try library.mac.id("A.JPG")
        place.withLock { $0 = path }
        try await engine.deleteAssets(ids: [id])
        let result = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(result.purged, 1)
        XCTAssertEqual(trash.files, [:])
        XCTAssertEqual(FileManager.default.contents(atPath: path), mine)
        XCTAssertEqual(try names(besides: path), ["A.JPG"])
    }

    /// The Trash refuses: the original has its place again, and the next purge tries again.
    func testAPurgeWithoutATrashGivesTheOriginalBack() async throws {
        let library = try await SpaceLibrary(self)
        let trash = Trash()
        trash.refuse(true)
        let engine = try await library.open(limit: nil, change: { $0.trashItem = { try trash.take($0) } })
        let path = try library.path(), id = try library.mac.id("A.JPG")
        try await engine.deleteAssets(ids: [id])
        var result = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(FileManager.default.contents(atPath: path), library.bytes["A.JPG"])
        XCTAssertEqual(try names(besides: path), ["A.JPG"])
        XCTAssertEqual(try engine.catalog.asset(id: id)?.localPath, path)
        trash.refuse(false)
        result = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(result.failed, 0, result.message ?? "")
        XCTAssertEqual(trash.files, ["A.JPG": try XCTUnwrap(library.bytes["A.JPG"])])
        XCTAssertEqual(try names(besides: path), [])
    }

    /// Album stopped after the original left its place and before it was in the Trash. Somebody took the name meanwhile.
    func testAPurgeThatStoppedHalfWayIsFinished() async throws {
        for isTaken in [false, true] {
            let library = try await SpaceLibrary(self)
            let trash = Trash()
            let engine = try await library.open(limit: nil, change: { $0.trashItem = { try trash.take($0) } })
            let path = try library.path(), id = try library.mac.id("A.JPG"), mine = Data("a picture of the user".utf8)
            try await engine.deleteAssets(ids: [id])
            XCTAssertNotNil(try engine.catalog.claimPurge(assetID: id, deletions: [], now: library.mac.clock.now()))
            let hidden = (path as NSString).deletingLastPathComponent + "/.album-trash-\(id)"
            try FileManager.default.createDirectory(atPath: hidden, withIntermediateDirectories: false)
            try FileManager.default.moveItem(atPath: path, toPath: hidden + "/A.JPG")
            if isTaken { try mine.write(to: URL(fileURLWithPath: path)) }

            let result = try await engine.purgeDeleted(ids: nil)
            XCTAssertEqual(result.failed, 0, result.message ?? "")
            XCTAssertEqual(trash.files.values.map(\.self), [try XCTUnwrap(library.bytes["A.JPG"])])
            XCTAssertEqual(try names(besides: path), isTaken ? ["A.JPG"] : [])
            if isTaken { XCTAssertEqual(FileManager.default.contents(atPath: path), mine) }
            XCTAssertNil(try engine.catalog.asset(id: id)?.localPath)
        }
    }

    /// The disk of the library is away when the next purge runs. The original on it is not forgotten, whether it is in its
    /// place or in the hidden folder of a purge that stopped.
    func testAPurgeWaitsForTheDiskOfTheLibrary() async throws {
        for isHidden in [false, true] {
            let library = try await SpaceLibrary(self)
            let trash = Trash()
            let engine = try await library.open(limit: nil, change: { $0.trashItem = { try trash.take($0) } })
            let path = try library.path(), id = try library.mac.id("A.JPG"), root = library.mac.library
            let folder = (path as NSString).deletingLastPathComponent, hidden = folder + "/.album-trash-\(id)"
            try await engine.deleteAssets(ids: [id])
            XCTAssertNotNil(try engine.catalog.claimPurge(assetID: id, deletions: [], now: library.mac.clock.now()))
            if isHidden {
                try FileManager.default.createDirectory(atPath: hidden, withIntermediateDirectories: false)
                try FileManager.default.moveItem(atPath: path, toPath: hidden + "/A.JPG")
            }
            // The whole library, and then only this folder, which is a link to another disk.
            for (place, isLink) in [(root, false), (URL(fileURLWithPath: folder), true)] {
                let away = library.mac.root.appendingPathComponent("away")
                try FileManager.default.moveItem(at: place, to: away)
                if isLink { try FileManager.default.createSymbolicLink(at: place, withDestinationURL: root.appendingPathComponent("no disk")) }
                let result = try await engine.purgeDeleted(ids: nil)
                XCTAssertEqual(result.failed, 1)
                XCTAssertEqual(result.message, "A.JPG could not be moved to the Trash: The folder of the library is not there now.")
                XCTAssertEqual(try engine.catalog.asset(id: id)?.localPath, path)
                if isLink { try FileManager.default.removeItem(at: place) }
                try FileManager.default.moveItem(at: away, to: place)
            }

            let result = try await engine.purgeDeleted(ids: nil)
            XCTAssertEqual(result.failed, 0, result.message ?? "")
            XCTAssertEqual(trash.files, ["A.JPG": try XCTUnwrap(library.bytes["A.JPG"])])
            XCTAssertEqual(try names(besides: path), [])
            XCTAssertNil(try engine.catalog.asset(id: id)?.localPath)
        }
    }

    /// Somebody deleted the whole folder: there is nothing to wait for.
    func testAPurgeWithoutTheFolderIsDone() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(limit: nil)
        let path = try library.path(), id = try library.mac.id("A.JPG")
        try FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent)
        try await engine.deleteAssets(ids: [id])
        let result = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(result.failed, 0, result.message ?? "")
        XCTAssertNil(try engine.catalog.asset(id: id)?.localPath)
    }
}

extension Engine {
    func setLoading(_ isLoading: Bool) { recovery.isLoading = isLoading }
}
