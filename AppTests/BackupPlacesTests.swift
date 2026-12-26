import Foundation
@testable import Roll
import RollCore
import RollEngine
import XCTest

/// One place, external drives and other providers, in words. No text says "cloud" for a drive.
final class BackupPlacesTests: XCTestCase {
    private let server = DestinationSettings(id: "hot", kind: .sftp, host: "h", username: "u")
    private let drive = DestinationSettings(
        id: "cold", kind: .local, path: "Album Backup", volumeID: "A", volumeName: "Photos")

    private func status(_ health: Health, _ places: [DestinationSettings]) -> EngineStatus {
        EngineStatus(
            health: health, pendingUploads: 2, lastSnapshotAt: nil,
            destinations: places.map { DestinationStatus(id: $0.id, kind: $0.kind, reachable: true, verifiedBytes: 0) })
    }

    private func words(_ status: EngineStatus, _ progress: BackupProgress = .idle) -> BackupWords {
        BackupWords.make(status: status, progress: progress, importProgress: nil, libraryCount: 312)
    }

    // MARK: - One place

    func testOnePlaceIsCalm() {
        let one = words(status(.onePlace, [server]))
        XCTAssertEqual(one.state, .onePlace)
        XCTAssertEqual("\(one.title). \(one.detail ?? "")", "One backup place. Add a second one to clean cards.")
        XCTAssertEqual(one.fraction, 0.5, "half of the way, and no mark")
        XCTAssertNil(one.action)
        let setup = SetupState(hasKeys: true, destinations: [server])
        XCTAssertNil(BackupProblem.make(words: one, pause: nil, setup: setup), "no error")
        XCTAssertNil(BackupWords.pauseButton(status: status(.onePlace, [server]), copying: false))
        XCTAssertEqual(BackupTexts.onePlaceLine(setup), "One backup place. Add a second one to clean cards.")
        XCTAssertNil(BackupTexts.onePlaceLine(nil))
        XCTAssertNil(BackupTexts.onePlaceLine(SetupState(hasKeys: true, destinations: [server, drive])))
        // Never "safe" words.
        let bar = BackupBar.make(
            words: one, progress: .idle, importProgress: nil, library: .init(inBothClouds: 0, inOneCloud: 312, onlyOnThisMac: 0),
            libraryCount: 312)
        XCTAssertEqual(bar?.parts.map(\.words), ["in one backup"])
    }

    func testUploadsToOnePlaceDoNotCountToTwo() {
        var progress = BackupProgress.idle
        progress.filesTotal = 312
        progress.hot = StageProgress(done: 156, total: 312, bytesDone: 50, bytesTotal: 100, bytesPerSecond: 0)
        let running = words(status(.backingUp, [server]), progress)
        XCTAssertEqual(running.title, "Backing up", "not “0 of 312 backed up” for ever")
        XCTAssertEqual(running.fraction, 0.25)
    }

    @MainActor
    func testTheFirstRunEndsWithOnePlace() {
        XCTAssertEqual(FirstRunView.placesLine(0), "Save a backup place to continue.")
        XCTAssertEqual(FirstRunView.placesLine(1), "One backup place. Add a second one to clean cards.")
        XCTAssertEqual(FirstRunView.placesLine(2), "Both backup places are saved.")
        let one = SetupState(hasKeys: true, destinations: [drive])
        XCTAssertFalse(SetupCheck.needsFirstRun(setup: one, keysState: .confirmed))
        XCTAssertEqual(SetupCheck.placesSaved(one), 1)
        XCTAssertNil(SetupCheck.placesSaved(nil))
    }

    // MARK: - A drive

    func testAMissingDriveIsAQuietRequest() {
        let away = PauseReason.placeNotConnected(id: "cold", name: "Photos")
        var progress = BackupProgress.idle
        (progress.filesTotal, progress.filesSafe, progress.pause) = (4, 1, away)
        let waiting = words(status(.backingUp, [server, drive]), progress)
        XCTAssertEqual(waiting.detail, "Connect Photos")
        XCTAssertEqual(waiting.state, .uploading, "no mark on the circle")
        XCTAssertNil(BackupProblem.make(
            words: waiting, pause: away, setup: SetupState(hasKeys: true, destinations: [server, drive])))
        XCTAssertTrue(BackupTexts.pauses(away, .copy2))
        XCTAssertFalse(BackupTexts.pauses(away, .copy1))
    }

    /// The catalog says "verified", but nobody looked at the drive since it was connected, or since the last look failed.
    @MainActor
    func testADriveThatNobodyLookedAtIsNoBackup() async throws {
        let catalog = try Catalog.inMemory()
        let asset = try catalog.insertAsset(
            Asset(contentHash: "h", originalName: "P1.RW2", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "r"),
            subjects: [], collections: [])
        let id = try XCTUnwrap(asset.id)
        for place in ["hot", "cold"] {
            for role in [ObjectRole.original, .sidecar] {
                _ = try catalog.enqueue(UploadJob(
                    assetID: id, role: role, destinationID: place, remoteKey: "\(place)-\(role.rawValue)", localFile: "x",
                    byteCount: 1, sha256Hex: "", crc64: 0, status: .verified))
            }
        }
        var status = status(.backingUp, [server, drive])
        let details = try XCTUnwrap(try PhotoDetails.load(catalog: catalog, assetID: id))
        let wall = BackupWall(pause: .milliseconds(1))
        func state() async throws -> BackupPhoto.State? {
            let places = try XCTUnwrap(BackupWall.confirmed(status))
            let version = wall.version + wall.changes
            wall.read(catalog, places: places)
            for _ in 0..<100 where wall.version + wall.changes == version { try await Task.sleep(for: .milliseconds(5)) }
            return wall.photos.first?.state
        }
        XCTAssertNil(BackupWall.confirmed(nil), "before the first status nobody knows which places count: the wall waits")
        var shown = try await state()
        XCTAssertEqual(shown, .inBothClouds)
        XCTAssertEqual(details.backupLines(destinations: status.destinations).last?.state, .done)
        XCTAssertNil(BackupTexts.uncheckedLine(status.destinations[1]))
        // Before the first status nobody knows whether a drive was looked at. The info of the photo says no "checked" then.
        let early = details.backupLines(destinations: nil)
        XCTAssertEqual(early.map(\.state).suffix(2), [.pending, .pending])
        XCTAssertEqual(early.map(\.detail).suffix(2), ["checking", "checking"])

        status.destinations[1].isUnchecked = true
        XCTAssertEqual(BackupWall.confirmed(status), ["hot"])
        shown = try await state()
        XCTAssertEqual(shown, .inOneCloud)
        XCTAssertEqual(wall.counts, .init(inOneCloud: 1))
        // The page follows the uploads with the same places.
        wall.follow(catalog)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wall.photos.first?.state, .inOneCloud)
        var lines = details.backupLines(destinations: status.destinations)
        XCTAssertEqual(lines.map(\.state).suffix(2), [.done, .pending])
        XCTAssertEqual(lines.last?.detail, "checking")
        XCTAssertEqual(BackupTexts.uncheckedLine(status.destinations[1]), "Checking")

        status.destinations[1].missingDrive = "Photos"
        lines = details.backupLines(destinations: status.destinations)
        XCTAssertEqual(lines.last?.detail, "connect Photos")
        XCTAssertEqual(BackupTexts.uncheckedLine(status.destinations[1]), "Connect Photos")
    }

    /// Two partitions of one disk, set up before the app refused that.
    func testTwoPlacesOnOneDiskGetAWarning() {
        var status = status(.safe, [server, drive])
        XCTAssertNil(BackupTexts.oneDiskLine(status))
        XCTAssertNil(BackupTexts.oneDiskLine(nil))
        for index in 0..<2 { status.destinations[index].sharesDisk = true }
        XCTAssertEqual(
            BackupTexts.oneDiskLine(status),
            "Both backups are on one disk. If it breaks, both copies are gone. Use another drive for one of them.")
    }

    func testAPlaceOnABadDiskGetsAWarning() {
        var status = status(.safe, [server, drive])
        XCTAssertEqual(status.destinations.map(BackupTexts.riskyDiskLine), [nil, nil])
        let lines = [RiskyDisk.library, .mac, .diskImage].map { disk in
            status.destinations[1].riskyDisk = disk
            return BackupTexts.riskyDiskLine(status.destinations[1])
        }
        XCTAssertEqual(lines, [
            "Drive copy 2 is on the disk with your library. If it breaks, the backup breaks too. Use another disk for this copy.",
            "Drive copy 2 is on the disk of your Mac. If it breaks, the backup breaks too. Use another disk for this copy.",
            "Drive copy 2 is in a disk image. If the disk that holds it breaks, the backup breaks too. "
                + "Use another disk for this copy.",
        ])
    }

    func testADriveIsNeverCalledACloud() {
        let places = [server, drive]
        let setup = SetupState(hasKeys: true, destinations: places)
        XCTAssertEqual(BackupTexts.Stage.copy1.title(setup), "Cloud copy 1")
        XCTAssertEqual(BackupTexts.Stage.copy2.title(setup), "Drive copy 2")
        let clean = CardImportStatus(
            kept: 1, localVerified: 1, fullyBackedUp: 1, deletableNow: 1, olderBackedUp: 0, olderBackedUpSince: nil)
        XCTAssertEqual(CleanTexts.checkLines(places, status: clean, alsoOlder: false), ["On this Mac, checked", "Cloud copy 1, checked", "Drive copy 2, checked"])
        XCTAssertEqual(
            BackupProblem.make(
                words: words(status(.backingUp, places)), pause: .destinationError(id: "cold", message: "Photos is full."), setup: setup)?.text,
            "Drive copy 2: Photos is full.")
        XCTAssertEqual(
            RecentlyDeletedTexts.deleteNowMessage(places), "They go to the Trash of this Mac, and their backups are deleted.")
        for text in [
            CleanTexts.copies(1), CleanTexts.copies(2), BackupTexts.place(.inBothClouds), BackupTexts.place(.inOneCloud),
            BackupWords.reason(.destinationError(id: "cold", message: "x")) ?? "",
        ] { XCTAssertFalse(text.localizedCaseInsensitiveContains("cloud"), text) }
    }

    func testTextsOfADeleteLock() {
        let locked = DestinationSettings(id: "cold", kind: .s3), open = DestinationSettings(id: "cold", kind: .s3, deleteLock: false)
        XCTAssertEqual(RecentlyDeletedTexts.pastedKeyPlace([server, locked]), "Cloud copy 2")
        XCTAssertEqual(
            RecentlyDeletedTexts.deleteNowMessage([server, open]), "They go to the Trash of this Mac, and their backups are deleted.")
        XCTAssertEqual(
            RecentlyDeletedTexts.deleteNowMessage([locked]),
            "They go to the Trash of this Mac. Cloud copy 2 keeps them until its lock ends.")
        var both = [server, locked]
        both[0] = DestinationSettings(id: "hot", kind: .s3, deleteLock: true)
        XCTAssertEqual(
            RecentlyDeletedTexts.deleteNowMessage(both), "They go to the Trash of this Mac. The backups keep them until their lock ends.")
        XCTAssertEqual(RecentlyDeletedTexts.pastedKeyPlace(both), "your backups")
        // No lock, but the stored key may not delete: the same line asks for another key.
        XCTAssertEqual(RecentlyDeletedTexts.pastedKeyPlace([server, open], refusing: ["cold"]), "Cloud copy 2")
        XCTAssertEqual(RecentlyDeletedTexts.pastedKeyPlace([both[0], open], refusing: ["cold"]), "your backups")
    }
}

/// The form of a place: the kinds, the providers and what a test finds out.
@MainActor
final class BackupPlaceFormTests: XCTestCase {
    private func wait(_ form: DestinationForm) async throws {
        for _ in 0..<200 where form.phase == .working || form.phase == .idle { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// An old config: opening and saving its form sends what is saved, and nothing new.
    func testTheFormsOfTheLiveLibrarySendWhatIsSaved() {
        let hot = DestinationSettings(
            id: "hot", kind: .sftp, host: "u1.your-storagebox.de", port: 23, username: "u1", path: "roll")
        let cold = DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.us-east-va.io.cloud.ovh.us", region: "us-east-va", bucket: "b",
            accessKeyID: "k", storageClass: "STANDARD_IA")
        XCTAssertEqual(DestinationForm.hot(hot).settings, hot)
        XCTAssertEqual(DestinationForm.cold(cold).settings, cold)
        XCTAssertEqual(DestinationForm.hot(hot).summary, "Hetzner Storage Box")
        XCTAssertEqual(DestinationForm.cold(cold).summary, "OVHcloud")
        XCTAssertEqual(DestinationForm.cold(cold).provider, .ovh)
        XCTAssertTrue(DestinationForm.cold(cold).hasDeleteLock, "a saved second bucket counts as locked")
        XCTAssertFalse(DestinationForm.hot(hot).offersReadingBack)
    }

    func testProvidersFillTheForm() {
        let form = DestinationForm.cold()
        XCTAssertEqual(form.provider, .ovh)
        XCTAssertEqual([form.endpoint, form.region, form.storageClass], [
            DestinationForm.ovhEndpoint, DestinationForm.ovhRegion, "STANDARD_IA",
        ])
        form.bucket = "b"
        form.accessKeyID = "k"
        form.secret = "s"
        form.choose(DestinationForm.Provider.aws)
        form.region = "eu-central-1"
        XCTAssertEqual(form.settings.endpoint, "https://s3.eu-central-1.amazonaws.com")
        XCTAssertEqual(form.settings.storageClass, "STANDARD")
        XCTAssertNil(form.problem)
        XCTAssertEqual(DestinationForm.cold(form.settings).provider, .aws)

        form.choose(DestinationForm.Provider.other)
        XCTAssertEqual(form.settings.storageClass, "STANDARD")
        XCTAssertEqual(form.problem, "Type the endpoint.")
        form.endpoint = "https://minio.example.net"
        form.region = "home"
        XCTAssertNil(form.problem)
        XCTAssertEqual(DestinationForm.cold(form.settings).provider, .other)
        XCTAssertEqual(DestinationForm.cold(form.settings).summary, "minio.example.net")
    }

    func testAnotherKindNeedsItsOwnSecret() {
        let form = DestinationForm.hot(DestinationSettings(id: "hot", kind: .sftp, host: "h", port: 22, username: "u", path: "album"))
        XCTAssertTrue(form.hasSavedSecret)
        form.choose(DestinationKind.s3)
        XCTAssertFalse(form.hasSavedSecret, "the password of the server is not the key of the bucket")
        form.choose(DestinationKind.local)
        XCTAssertEqual(form.problem, "Choose a folder on the drive.")
        XCTAssertEqual(form.path, "", "the folder of the server is not a folder on a drive")
        XCTAssertEqual(form.placeName, "Drive copy 1")
        form.choose(DestinationKind.sftp)
        XCTAssertTrue(form.hasSavedSecret)
        XCTAssertEqual(form.path, "album")
    }

    func testAFolderThatIsOnNoDriveIsRefused() {
        let form = DestinationForm.hot()
        form.choose(DestinationKind.local)
        form.chooseDrive(folder: URL(filePath: "/dev/fd"))
        guard case .failed = form.phase else { return XCTFail("\(form.phase)") }
        XCTAssertNil(form.settings.volumeID)
        XCTAssertNotNil(form.problem)
    }

    func testATestFillsInWhatItFound() async throws {
        let engine = StubEngine()
        engine.state.withLock { $0.testResult = DestinationTestResult(ok: true, message: "Connected.", deleteLock: false) }
        let form = DestinationForm.cold()
        form.bucket = "b"
        form.accessKeyID = "k"
        form.secret = "s"
        XCTAssertTrue(form.hasDeleteLock)
        form.test(engine: engine)
        try await wait(form)
        XCTAssertFalse(form.hasDeleteLock)
        XCTAssertEqual(form.settings.deleteLock, false)
        // Another bucket: what was known does not count for it.
        form.bucket = "c"
        XCTAssertNil(form.settings.deleteLock)
        XCTAssertTrue(form.hasDeleteLock)
    }

    func testAServerWithoutCommandsOffersToReadFilesBack() async throws {
        let engine = StubEngine()
        engine.state.withLock {
            $0.testResult = DestinationTestResult(
                ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:abc", suggestsReading: true)
        }
        let form = DestinationForm.hot()
        form.host = "nas.local"
        form.username = "u"
        form.secret = "pw"
        XCTAssertFalse(form.offersReadingBack)
        XCTAssertEqual(form.settings.port, 22)
        form.test(engine: engine)
        try await wait(form)
        XCTAssertTrue(form.offersReadingBack)
        XCTAssertNil(form.settings.verifiesByReading, "only the user decides it")
        // A slow answer looks the same as none: the slow way to check is not the first advice.
        XCTAssertEqual(
            DestinationForm.readingHint,
            "This server gave no answer to a command, or was too slow. Test again. If you see this each time, "
                + "turn on “Read files back”.")
        form.readsFilesBack = true
        XCTAssertEqual(form.settings.verifiesByReading, true)
        XCTAssertTrue(form.offersReadingBack)
    }
}
