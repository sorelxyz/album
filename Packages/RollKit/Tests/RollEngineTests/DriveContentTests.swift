import Foundation
import RollCore
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// What the catalog says about a drive counts only after the drive was looked at: its folder can be emptied while the
/// app does not see it.
extension DriveEngineTests {
    private struct BackedUpCard {
        var id: String
        var volume: MountedVolume
        var photo: URL
        /// The jobs of the drive.
        var rows: [UploadJob]
    }

    private func harnessWithKey() throws -> (EngineHarness, FakeDrives) {
        let (h, drives) = try harness()
        try Data("a wrapped key".utf8).write(to: h.config.wrappedKeyURL)
        return (h, drives)
    }

    /// A photo that is on both places, and its card, which can be cleaned.
    private func backedUp(_ h: EngineHarness, _ engine: Engine) async throws -> BackedUpCard {
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let id = try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
        let counts = await engine.importStatus(cardID: id)
        XCTAssertEqual(counts?.deletableNow, 1)
        return BackedUpCard(
            id: id, volume: card, photo: card.url.appendingPathComponent("DCIM/100_PANA/P1000001.RW2"), rows: try driveRows(engine))
    }

    private func driveRows(_ engine: Engine) throws -> [UploadJob] {
        try engine.catalog.allJobs().filter { $0.destinationID == "hot" }
    }

    /// The backup folder of the drive while it is taken out.
    private func folderInTheDrawer(_ h: EngineHarness) -> URL {
        h.root.appendingPathComponent("disk-A/Album Backup", isDirectory: true)
    }

    private func empty(_ folder: URL) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private func assertNotSafe(
        _ engine: Engine, _ card: BackedUpCard, _ message: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let health = await engine.status().health
        XCTAssertNotEqual(health, .safe, message, file: file, line: line)
        let counts = await engine.importStatus(cardID: card.id)
        XCTAssertEqual(counts?.deletableNow, 0, message, file: file, line: line)
        XCTAssertEqual(counts?.fullyBackedUp, 0, message, file: file, line: line)
        let cleaned = try await engine.cleanCard(cardID: card.id, includeOlderBackedUp: true)
        XCTAssertEqual(cleaned.deleted, 0, message, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: card.photo.path), message, file: file, line: line)
    }

    /// Waits for "safe". It must not be said while a file of the photo is missing on the drive.
    private func waitUntilFilledAgain(_ h: EngineHarness, _ engine: Engine, _ drives: FakeDrives) async throws {
        try await h.wait(timeout: 30, "the files to be on the drive again") {
            guard await engine.status().health == .safe else { return false }
            let files = Set(drives.files)
            let id = try XCTUnwrap(engine.catalog.search(SearchQuery()).first?.id)
            let rows = try engine.catalog.jobs(assetID: id).filter { $0.destinationID == "hot" && $0.status == .verified }
            XCTAssertEqual(rows.count, 2)
            for row in rows { XCTAssertTrue(files.contains("Photos/Album Backup/\(row.remoteKey)"), row.remoteKey) }
            XCTAssertTrue(files.contains { $0.hasPrefix("Photos/Album Backup/keys/") }, "the key goes there again too")
            return true
        }
    }

    // MARK: - At a save

    /// The backup folder is gone, and the user made a new one with the same name before they chose it.
    func testAnEmptyFolderThatTheUserMadeIsNoBackup() async throws {
        let (h, drives) = try harnessWithKey()
        let engine = try makeEngine(h, drives)
        let card = try await backedUp(h, engine)
        let folder = drives.folder.appendingPathComponent("Photos/Album Backup")
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try await engine.saveDestination(try choose(folder, drives), secret: nil)
        try await assertNotSafe(engine, card, "nothing is on the drive after the save")
        try await waitUntilFilledAgain(h, engine, drives)
        let cleaned = try await engine.cleanCard(cardID: card.id, includeOlderBackedUp: false)
        XCTAssertEqual(cleaned.deleted, 1)
    }

    // MARK: - When the drive comes back

    func testADriveThatComesBackEmptyIsFilledAgain() async throws {
        let (h, drives) = try harnessWithKey()
        let engine = try makeEngine(h, drives)
        let card = try await backedUp(h, engine)
        drives.pull("A")
        try empty(folderInTheDrawer(h))
        await engine.handleMounted(try drives.connect("A"))
        try await assertNotSafe(engine, card, "nobody looked yet, or nothing is there")
        try await waitUntilFilledAgain(h, engine, drives)
    }

    /// The same while the app was not open.
    func testADriveThatWasEmptiedBeforeTheStartIsFilledAgain() async throws {
        let (h, drives) = try harnessWithKey()
        let first = try makeEngine(h, drives)
        _ = try await backedUp(h, first)
        await first.stop()
        try empty(drives.folder.appendingPathComponent("Photos/Album Backup"))
        let engine = try makeEngine(h, drives)
        let health = await engine.status().health
        XCTAssertNotEqual(health, .safe)
        try await waitUntilFilledAgain(h, engine, drives)
    }

    /// One file is gone and one is cut off. Only these two are copied again.
    func testOnlyWhatIsMissingOrHasAnotherSizeGoesAgain() async throws {
        let (h, drives) = try harnessWithKey()
        let engine = try makeEngine(h, drives)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        try await engine.runCatalogBackup()
        try await h.drain(engine)
        let before = try driveRows(engine)
        let original = try XCTUnwrap(before.first { $0.role == .original })
        let sidecar = try XCTUnwrap(before.first { $0.role == .sidecar })
        drives.pull("A")
        let folder = folderInTheDrawer(h)
        try FileManager.default.removeItem(at: folder.appendingPathComponent(sidecar.remoteKey))
        let cut = try FileHandle(forWritingTo: folder.appendingPathComponent(original.remoteKey))
        try cut.truncate(atOffset: UInt64(original.byteCount - 1))
        try cut.close()
        await engine.handleMounted(try drives.connect("A"))
        try await waitUntilFilledAgain(h, engine, drives)
        let after = try driveRows(engine)
        for row in before where row.role == .key || row.role == .snapshot {
            XCTAssertEqual(after.first { $0.id == row.id }, row, "\(row.remoteKey) was there and stays as it is")
        }
        XCTAssertEqual(after.first { $0.id == original.id }?.status, .retired, "the damaged file is not written over")
        XCTAssertEqual(
            try engine.catalog.allJobs().filter { $0.destinationID == "cold" && $0.role == .original }.count, 1,
            "the other place gets nothing twice")
    }

    /// The user paused uploads: the look at the drive is no upload.
    func testAPausedAppStillLooksAtTheDrive() async throws {
        let (h, drives) = try harnessWithKey()
        let engine = try makeEngine(h, drives)
        let card = try await backedUp(h, engine)
        try await engine.setUploadsPaused(true)
        drives.pull("A")
        let original = try XCTUnwrap(card.rows.first { $0.role == .original })
        try FileManager.default.removeItem(at: folderInTheDrawer(h).appendingPathComponent(original.remoteKey))
        await engine.handleMounted(try drives.connect("A"))
        try await h.wait(timeout: 20, "the missing file to be found") {
            try self.driveRows(engine).contains { $0.role == .original && $0.status != .verified }
        }
        try await assertNotSafe(engine, card, "one file is missing")
    }

    /// A photo in Recently Deleted that is not on the drive any more is copied again only when it is restored.
    func testADeletedPhotoIsNotCopiedAgain() async throws {
        let (h, drives) = try harnessWithKey()
        let engine = try makeEngine(h, drives)
        _ = try await backedUp(h, engine)
        let id = try XCTUnwrap(engine.catalog.search(SearchQuery()).first?.id)
        try await engine.deleteAssets(ids: [id])
        drives.pull("A")
        try empty(folderInTheDrawer(h))
        await engine.handleMounted(try drives.connect("A"))
        try await h.wait(timeout: 20, "the key to be there again") { drives.files.contains { $0.contains("/keys/") } }
        try await h.drain(engine)
        XCTAssertFalse(drives.files.contains { $0.contains("/20") }, "\(drives.files)")
        try await engine.restoreAssets(ids: [id])
        try await waitUntilFilledAgain(h, engine, drives)
    }

    // MARK: - No answer

    /// A folder that cannot be read says nothing: no row changes, and nothing counts as safe until it was read.
    func testAListingThatFailsChangesNothingAndIsNotSafe() async throws {
        let (h, drives) = try harnessWithKey()
        let engine = try makeEngine(h, drives, blockedRetry: .milliseconds(300))
        let card = try await backedUp(h, engine)
        drives.pull("A")
        let key = try XCTUnwrap(card.rows.first { $0.role == .original }).remoteKey
        let month = (key as NSString).deletingLastPathComponent
        let connected = drives.folder.appendingPathComponent("Photos/Album Backup/\(month)")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0], ofItemAtPath: folderInTheDrawer(h).appendingPathComponent(month).path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: connected.path)
        }
        await engine.handleMounted(try drives.connect("A"))
        try await assertNotSafe(engine, card, "nobody could look")
        try await h.wait(timeout: 20, "the app to say what is wrong") {
            guard case .attention(let message) = await engine.status().health else { return false }
            XCTAssertTrue(message.hasPrefix("Album could not check the files on Photos"), message)
            return true
        }
        try await assertNotSafe(engine, card, "nobody could look")
        XCTAssertEqual(try driveRows(engine), card.rows, "no row changes")

        // It can be read again: nothing was missing, and nothing is copied twice.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: connected.path)
        try await h.wait(timeout: 20, "safe") { await engine.status().health == .safe }
        XCTAssertEqual(try driveRows(engine), card.rows)
    }

    /// The backup folder itself is gone from a connected drive: the app does not make it again by itself.
    func testADriveWithoutTheFolderIsNotSafe() async throws {
        let (h, drives) = try harnessWithKey()
        let engine = try makeEngine(h, drives)
        let card = try await backedUp(h, engine)
        drives.pull("A")
        try FileManager.default.removeItem(at: folderInTheDrawer(h))
        await engine.handleMounted(try drives.connect("A"))
        try await h.wait(timeout: 20, "the app to say what is wrong") {
            guard case .attention(let message) = await engine.status().health else { return false }
            XCTAssertTrue(message.contains("The folder “Album Backup” is not on Photos any more."), message)
            return true
        }
        try await assertNotSafe(engine, card, "the backup is gone")
        XCTAssertEqual(try driveRows(engine), card.rows, "a folder that is not there says nothing about its files")
        XCTAssertEqual(drives.files, [])
    }

    /// A new passphrase takes the old copy of the daily key away from the drive. The look must not bring it back.
    func testAReplacedKeyCopyIsNotMissing() async throws {
        let (h, drives) = try harnessWithKey()
        let engine = try makeEngine(h, drives)
        _ = try await backedUp(h, engine)
        let key = try XCTUnwrap(driveRows(engine).first { $0.role == .key })
        drives.pull("A")
        let drawer = folderInTheDrawer(h)
        let place = LocalFolderDestination(id: "hot", root: drawer)
        try FileManager.default.removeItem(at: drawer.appendingPathComponent(key.remoteKey))
        var missing = try await DriveContents.missing(at: place, catalog: engine.catalog) {}
        XCTAssertEqual(missing, [try XCTUnwrap(key.id)])
        try engine.catalog.addKeyRemoval(KeyRemoval(
            id: nil, destinationID: "hot", remoteKey: key.remoteKey, status: .done, eligibleAt: Date(), updatedAt: Date()))
        missing = try await DriveContents.missing(at: place, catalog: engine.catalog) {}
        XCTAssertEqual(missing, [])
    }

    // MARK: - After a restart

    private func savedState(_ h: EngineHarness) throws -> String {
        String(decoding: try Data(contentsOf: h.config.stateURL), as: UTF8.self)
    }

    /// Whether the card of the photo can be cleaned in a new engine, where nobody imported it.
    private func cleansCard(_ engine: Engine, _ card: BackedUpCard) async throws -> Bool {
        await engine.handleMountedForTesting(card.volume)
        let id = try await XCTUnwrapAsync(await engine.cards().first?.id)
        let status = await engine.importStatus(cardID: id)
        let cleaned = try await engine.cleanCard(cardID: id, includeOlderBackedUp: true)
        XCTAssertEqual(status?.olderBackedUp ?? 0, cleaned.deleted, "the page says what the clean-up does")
        XCTAssertEqual(FileManager.default.fileExists(atPath: card.photo.path), cleaned.deleted == 0)
        return cleaned.deleted > 0
    }

    /// The app found the backup folder gone. Then the user takes the drive out, and the app starts again.
    func testAFailedLookIsStillKnownAfterARestart() async throws {
        let (h, drives) = try harnessWithKey()
        let first = try makeEngine(h, drives)
        let card = try await backedUp(h, first)
        drives.pull("A")
        let aside = h.root.appendingPathComponent("aside", isDirectory: true)
        try FileManager.default.moveItem(at: folderInTheDrawer(h), to: aside)
        await first.handleMounted(try drives.connect("A"))
        try await h.wait(timeout: 20, "the app to say what is wrong") {
            guard case .attention = await first.status().health else { return false }
            return true
        }
        drives.pull("A")
        await first.stop()

        let engine = try makeEngine(h, drives)
        // Longer than the clean-up of the start, which counts as work.
        try await Task.sleep(for: .seconds(1))
        let status = await engine.status()
        XCTAssertNotEqual(status.health, .safe, "nobody saw the files since")
        XCTAssertEqual(status.destinations.first?.missingDrive, "Photos")
        await assertCalm(engine)
        let cleaned = try await cleansCard(engine, card)
        XCTAssertFalse(cleaned)

        // The user puts the folder back: nothing was missing, and the mark goes.
        try FileManager.default.moveItem(at: aside, to: folderInTheDrawer(h))
        await engine.handleMounted(try drives.connect("A"))
        try await h.wait(timeout: 20, "safe") { await engine.status().health == .safe }
        XCTAssertEqual(try driveRows(engine).filter { $0.status == .verified }, card.rows)
        try await h.wait(timeout: 5, "the mark to go") { try !self.savedState(h).contains("uncheckedDrives") }
        let later = try await cleansCard(engine, card)
        XCTAssertTrue(later)
    }

    /// The app ends in the middle of the look: what is on the disk then is all that the next start knows.
    func testACrashDuringTheLookLeavesTheDriveUnchecked() async throws {
        let (h, drives) = try harnessWithKey()
        let drive = refusingDrive(drives)
        let first = try makeEngine(h, drives, factory: { settings, secret in
            settings.id == "hot" ? drive : Engine.defaultDestination(settings, secret, volumes: drives)
        })
        let card = try await backedUp(h, first)
        drives.pull("A")
        let atTheLook = Mutex<Data?>(nil)
        let stateURL = h.config.stateURL
        drive.onList.withLock { $0 = {
            atTheLook.withLock { if $0 == nil { $0 = (try? Data(contentsOf: stateURL)) ?? Data() } }
        } }
        await first.handleMounted(try drives.connect("A"))
        try await h.wait(timeout: 20, "safe") { await first.status().health == .safe }
        drives.pull("A")
        await first.stop()
        try XCTUnwrap(atTheLook.withLock { $0 }).write(to: stateURL)

        let engine = try makeEngine(h, drives)
        try await Task.sleep(for: .seconds(1))
        let health = await engine.status().health
        XCTAssertNotEqual(health, .safe)
        let cleaned = try await cleansCard(engine, card)
        XCTAssertFalse(cleaned)
    }

    /// A drive that was looked at and then taken out is as it was left, also for the next start.
    func testACheckedDriveInTheDrawerStaysABackupAfterARestart() async throws {
        let (h, drives) = try harnessWithKey()
        let first = try makeEngine(h, drives)
        let card = try await backedUp(h, first)
        drives.pull("A")
        await first.handleMounted(try drives.connect("A"))
        try await h.wait(timeout: 20, "safe") { await first.status().health == .safe }
        drives.pull("A")
        let away = await first.status().health
        XCTAssertEqual(away, .safe)
        await first.stop()

        let engine = try makeEngine(h, drives)
        try await h.wait(timeout: 20, "safe") { await engine.status().health == .safe }
        let cleaned = try await cleansCard(engine, card)
        XCTAssertTrue(cleaned)
    }

    /// The disk of this Mac is full: the next start would not know that nobody looked at the drive. The app says so, and
    /// saves it as soon as that works.
    func testAMarkThatCannotBeSavedIsSaidAndSavedLater() async throws {
        let (h, drives) = try harnessWithKey()
        let first = try makeEngine(h, drives)
        let card = try await backedUp(h, first)
        drives.pull("A")
        let aside = h.root.appendingPathComponent("aside", isDirectory: true)
        try FileManager.default.moveItem(at: folderInTheDrawer(h), to: aside)
        // No file can take the place of a folder that is not empty.
        let stateURL = h.config.stateURL
        let kept = try Data(contentsOf: stateURL)
        try FileManager.default.removeItem(at: stateURL)
        try FileManager.default.createDirectory(at: stateURL.appendingPathComponent("x"), withIntermediateDirectories: true)
        await first.handleMounted(try drives.connect("A"))
        let message = Health.attention(Engine.notSavedMessage)
        try await h.wait(timeout: 10, "the app to say it") { await first.status().health == message }
        drives.pull("A")
        var health = await first.status().health
        XCTAssertEqual(health, message, "also when the drive is in the drawer")

        try FileManager.default.removeItem(at: stateURL)
        try kept.write(to: stateURL)
        try await h.wait(timeout: 10, "the mark to be saved") {
            guard await first.status().health != message else { return false }
            return try self.savedState(h).contains("uncheckedDrives")
        }
        await assertCalm(first)
        await first.stop()

        let engine = try makeEngine(h, drives)
        try await Task.sleep(for: .seconds(1))
        health = await engine.status().health
        XCTAssertNotEqual(health, .safe)
        let cleaned = try await cleansCard(engine, card)
        XCTAssertFalse(cleaned)
    }

    /// A try writes through to the disk. A status comes twice a second, so not each one tries.
    func testTheMarkIsNotSavedAgainWithEachStatus() async throws {
        let (h, drives) = try harnessWithKey()
        let disk = Mutex((works: true, tries: 0))
        let engine = try makeEngine(h, drives, saveRetry: .seconds(1), flushState: { file in
            let works = disk.withLock { disk in
                disk.tries += 1
                return disk.works
            }
            return works && EngineState.flush(file)
        })
        _ = try await backedUp(h, engine)
        drives.pull("A")
        let aside = h.root.appendingPathComponent("aside", isDirectory: true)
        try FileManager.default.moveItem(at: folderInTheDrawer(h), to: aside)
        disk.withLock { $0.works = false }
        await engine.handleMounted(try drives.connect("A"))
        let message = Health.attention(Engine.notSavedMessage)
        try await h.wait(timeout: 10, "the app to say it") { await engine.status().health == message }
        let before = disk.withLock { $0.tries }
        for _ in 0..<20 {
            let health = await engine.status().health
            XCTAssertEqual(health, message)
        }
        XCTAssertLessThanOrEqual(disk.withLock { $0.tries } - before, 1)

        disk.withLock { $0.works = true }
        try await h.wait(timeout: 10, "the mark to be saved") { await engine.status().health != message }
        XCTAssertTrue(try savedState(h).contains("uncheckedDrives"))
    }

    /// A state file that is damaged or gone says nothing about the drives, so none of them counts until a look.
    func testWithoutAReadableStateFileNoDriveCounts() async throws {
        for damage in [Data("{".utf8), nil] {
            let (h, drives) = try harnessWithKey()
            let first = try makeEngine(h, drives)
            let card = try await backedUp(h, first)
            drives.pull("A")
            await first.stop()
            try FileManager.default.removeItem(at: h.config.stateURL)
            try damage?.write(to: h.config.stateURL)

            let engine = try makeEngine(h, drives)
            try await Task.sleep(for: .seconds(1))
            let health = await engine.status().health
            XCTAssertNotEqual(health, .safe)
            let cleaned = try await cleansCard(engine, card)
            XCTAssertFalse(cleaned)
            XCTAssertTrue(try savedState(h).contains("uncheckedDrives"))
            await engine.handleMounted(try drives.connect("A"))
            try await h.wait(timeout: 20, "safe") { await engine.status().health == .safe }
        }
    }

    /// The mark must be on the disk itself when the look starts: the power can fail.
    func testTheMarkIsWrittenThroughToTheDisk() async throws {
        let (h, drives) = try harnessWithKey()
        let works = Mutex(true), flushes = Mutex(0)
        let first = try makeEngine(h, drives, flushState: { descriptor in
            flushes.withLock { $0 += 1 }
            return works.withLock { $0 } && EngineState.flush(descriptor)
        })
        _ = try await backedUp(h, first)
        drives.pull("A")
        works.withLock { $0 = false }
        let before = flushes.withLock { $0 }
        await first.handleMounted(try drives.connect("A"))
        try await h.wait(timeout: 10, "a flush") { flushes.withLock { $0 } > before }
        XCTAssertFalse(try savedState(h).contains("uncheckedDrives"), "a file that is not on the disk does not count")
        works.withLock { $0 = true }
        try await h.wait(timeout: 20, "safe") { await first.status().health == .safe }
        let folder = try FileManager.default.contentsOfDirectory(atPath: h.config.stateURL.deletingLastPathComponent().path)
        XCTAssertEqual(folder.filter { $0.hasPrefix("engine-state") }, ["engine-state.json"])
    }

    /// Two servers: the saved state has only what it had before, and an old one is read.
    func testWithoutADriveNothingNewIsSaved() async throws {
        let h = try EngineHarness(self)
        try Data(#"{"openSince":788918400,"snapshotFingerprint":"f"}"#.utf8).write(to: h.config.stateURL)
        let old = try XCTUnwrap(EngineState.load(from: h.config.stateURL))
        XCTAssertEqual(old.openSince, Date(timeIntervalSinceReferenceDate: 788_918_400))
        XCTAssertEqual(old.snapshotFingerprint, "f")
        let engine = try h.makeEngine()
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        try await engine.runCatalogBackup()
        try await h.drain(engine)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: h.config.stateURL)) as? [String: Any])
        XCTAssertNotNil(saved["lastSnapshotRun"])
        XCTAssertNil(saved["uncheckedDrives"])
    }
}
