import Foundation
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// The app rules from the final review of Milestone 1.
final class TwoCopiesStageTests: XCTestCase {
    private let safe = CardImportStatus(
        kept: 3, localVerified: 3, fullyBackedUp: 3, deletableNow: 3, olderBackedUp: 0, olderBackedUpSince: nil)

    func testAStageWithNoDestinationIsNeverDone() {
        let hotOnly = SetupState(hasKeys: true, destinations: [DestinationSettings(id: "hot", kind: .sftp)])
        XCTAssertTrue(BackupTexts.isSaved(.mac, setup: nil))
        XCTAssertTrue(BackupTexts.isSaved(.copy1, setup: hotOnly))
        XCTAssertFalse(BackupTexts.isSaved(.copy2, setup: hotOnly))
        XCTAssertFalse(BackupTexts.isSaved(.copy1, setup: nil), "unknown setup: not saved")

        let done = StageProgress(done: 3, total: 3, bytesDone: 300, bytesTotal: 300, bytesPerSecond: 0)
        // Even a status that says safe, or engine numbers that look finished, never make it done.
        let copy2 = BackupTexts.settled(.idle, status: safe, keptBytes: 300, destinationSaved: false)
        XCTAssertEqual(copy2, .idle)
        XCTAssertEqual(BackupTexts.settled(done, status: safe, keptBytes: 300, destinationSaved: false), .idle)
        XCTAssertEqual(BackupTexts.stageLine(done, destinationSaved: false), "Not set up")
        XCTAssertEqual(BackupTexts.stageLine(copy2, destinationSaved: false), "Not set up")
        // A saved destination behaves as before.
        let copy1 = BackupTexts.settled(.idle, status: safe, keptBytes: 300, destinationSaved: true)
        XCTAssertEqual(BackupTexts.stageLine(copy1), "Done and checked")
    }
}

/// "The card is clean" only when nothing is left on it (final review I4).
final class CleanCardTruthTests: XCTestCase {
    func testTheCardIsCleanOnlyWhenNothingIsLeft() {
        let clean = CleanResult(deleted: 3, refused: 0, skippedNotKept: 0, otherFiles: 0)
        XCTAssertEqual(CleanTexts.cleanedTitle(clean), "The card is clean")
        XCTAssertEqual(CleanTexts.cleanedText(clean), "Deleted 3 files from the card.")

        let others = CleanResult(deleted: 3, refused: 0, skippedNotKept: 0, otherFiles: 2)
        XCTAssertEqual(CleanTexts.cleanedTitle(others), "Some files stay on the card")
        XCTAssertEqual(
            CleanTexts.cleanedText(others), "Deleted 3 files from the card. 2 other files on the card were not imported.")
        XCTAssertEqual(
            CleanTexts.cleanedText(CleanResult(deleted: 1, refused: 0, skippedNotKept: 0, otherFiles: 1)),
            "Deleted 1 file from the card. 1 other file on the card was not imported.")
        XCTAssertEqual(
            CleanTexts.cleanedTitle(CleanResult(deleted: 3, refused: 0, skippedNotKept: 1, otherFiles: 0)),
            "Some files stay on the card")
        XCTAssertEqual(
            CleanTexts.cleanedTitle(CleanResult(deleted: 3, refused: 1, skippedNotKept: 0, otherFiles: 0)),
            "Some files stay on the card")
    }

    func testTheReviewShowsOtherFiles() {
        func card(_ others: Int) -> CardSummary {
            CardSummary(
                id: "c", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: nil, newCount: 1, newBytes: 1,
                alreadyBackedUpCount: 0, otherFileCount: others)
        }
        XCTAssertNil(CardTexts.otherFilesLine(card(0)))
        XCTAssertNil(CardTexts.otherFilesLine(nil))
        XCTAssertEqual(CardTexts.otherFilesLine(card(1)), "1 other file on the card is not imported")
        XCTAssertEqual(CardTexts.otherFilesLine(card(4)), "4 other files on the card are not imported")
    }
}

/// Quitting the in-process engine with open uploads asks first, and the texts say how the mode works
/// (final review I6).
final class QuitAndKeepOpenTests: XCTestCase {
    func testQuitAsksOnlyInProcessWithOpenUploads() {
        XCTAssertTrue(QuitRule.asksFirst(mode: .inProcess, pendingUploads: 3))
        XCTAssertTrue(QuitRule.asksFirst(mode: .inProcess, pendingUploads: nil), "unknown status: ask")
        XCTAssertFalse(QuitRule.asksFirst(mode: .inProcess, pendingUploads: 0))
        XCTAssertFalse(QuitRule.asksFirst(mode: .helper, pendingUploads: 3), "the helper keeps uploading")
        XCTAssertFalse(QuitRule.asksFirst(mode: .preview, pendingUploads: 3))
        XCTAssertFalse(QuitRule.asksFirst(mode: .unavailable, pendingUploads: 3))
        XCTAssertEqual(QuitRule.question, "Backups are not finished. Quit anyway?")
    }

    func testTheBackupLineFollowsTheMode() {
        XCTAssertTrue(BackupTexts.keepOpenLine(mode: .inProcess).hasPrefix("Keep \(AppName.full) open until everything is backed up."))
        XCTAssertFalse(BackupTexts.keepOpenLine(mode: .inProcess).contains("also after a restart"))
        XCTAssertTrue(BackupTexts.keepOpenLine(mode: .helper).contains("also after a restart"))
    }
}

/// A second engine on the same folder is refused, and the app says why (final review I10).
final class SecondEngineTests: XCTestCase {
    func testASecondEngineShowsWhyItDidNotStart() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "roll-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try EngineSelection.makeInProcessEngine(devAppSupport: folder)
        XCTAssertThrowsError(try EngineSelection.makeInProcessEngine(devAppSupport: folder)) { error in
            XCTAssertTrue(EngineSelection.failureReason(error).hasPrefix("Another copy of Album is running."))
        }
        _ = first
        XCTAssertTrue(
            EngineSelection.failureReason(CocoaError(.fileReadCorruptFile)).hasPrefix("Album could not start its backup engine"))
    }
}

/// No "locked" claim: Milestone 1 does not check S3 Object Lock (final review I7).
final class NoLockClaimTests: XCTestCase {
    func testTheDrawerSaysColdCopyNotLocked() {
        let now = Date()
        let asset = Asset(
            id: 7, contentHash: "ab", originalName: "P1000001.RW2", kind: .photo, captureDate: now,
            timeZoneOffsetSeconds: 0, byteSize: 10, remoteID: "0123456789abcdefghjkmnpqrs",
            localPath: "/tmp/x", localVerified: true, importedAt: now)
        let jobs = ["hot", "cold"].flatMap { destination in
            [ObjectRole.original, .sidecar].map { role in
                UploadJob(
                    assetID: 7, role: role, destinationID: destination, remoteKey: "2026/01/x.\(role.rawValue)",
                    localFile: "/tmp/x", byteCount: 10, sha256Hex: "00", crc64: 0, status: .verified, updatedAt: now)
            }
        }
        let details = PhotoDetails(
            asset: asset, subjects: [], people: [], collections: [], jobs: jobs, personCovers: [:], collectionCovers: [:])
        let lines = details.backupLines(destinations: [
            DestinationStatus(id: "hot", kind: .sftp, reachable: true, verifiedBytes: 0),
            DestinationStatus(id: "cold", kind: .s3, reachable: true, verifiedBytes: 0),
        ])
        XCTAssertEqual(lines.map(\.title), ["On this Mac", "Cloud copy 1", "Cloud copy 2"])
        XCTAssertTrue(lines[2].detail.hasPrefix("checked"), lines[2].detail)
        XCTAssertFalse(lines.contains { $0.detail.localizedCaseInsensitiveContains("lock") })
        let safe = CardImportStatus(
            kept: 1, localVerified: 1, fullyBackedUp: 1, deletableNow: 1, olderBackedUp: 0, olderBackedUpSince: nil)
        let checked = CleanTexts.checkLines([DestinationSettings(id: "cold", kind: .s3)], status: safe, alsoOlder: false)
        XCTAssertFalse(checked.joined().contains("lock"))
    }
}

/// "Clean card" in the review after a restart (final review I11).
final class CleanCardActionTests: XCTestCase {
    private func status(deletable: Int, older: Int) -> CardImportStatus {
        CardImportStatus(
            kept: 0, localVerified: 0, fullyBackedUp: 0, deletableNow: deletable, olderBackedUp: older,
            olderBackedUpSince: nil)
    }

    func testTheReviewOffersCleanWhenFilesPassTheGate() {
        XCTAssertFalse(CleanTexts.offersClean(nil))
        XCTAssertFalse(CleanTexts.offersClean(status(deletable: 0, older: 0)))
        XCTAssertTrue(CleanTexts.offersClean(status(deletable: 0, older: 4)), "older files after a restart")
        XCTAssertTrue(CleanTexts.offersClean(status(deletable: 2, older: 0)))
        XCTAssertEqual(
            CleanTexts.cleanOnlyHeadline(status(deletable: 1, older: 4)),
            "5 files on the card are in both backups. Each file was read back and its checksum compared.")
    }

    @MainActor
    func testCleanCardOpensTheSheetAtOnce() {
        let session = ImportSession.cleanOnly(cardID: "c", card: nil)
        XCTAssertEqual(session.clean, .asking)
        XCTAssertTrue(session.cleanOnly)
        XCTAssertTrue(session.isActive)
    }
}

/// While the engine is down, the settings never claim that keys exist (final review, Task 9a minor).
final class EngineDownSettingsTests: XCTestCase {
    func testAnEngineThatIsDownReportsNoKeys() async {
        let engine = UnavailableEngine(reason: "Album could not start its backup engine: broken.")
        let setup = await engine.setupState()
        XCTAssertFalse(setup.hasKeys)
        XCTAssertTrue(setup.destinations.isEmpty)
        XCTAssertNil(SettingsView.engineDownNote(nil))
        XCTAssertEqual(
            SettingsView.engineDownNote("Broken."),
            "The keys and backup places cannot be shown or changed while the backup engine is not running. Broken.")
    }
}
