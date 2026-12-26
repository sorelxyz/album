@testable import Roll
import RollCore
import RollEngine
import XCTest

/// "Cancel import" on the backup screen and the import of files dropped on the window.
@MainActor
final class ImportCancelAppTests: XCTestCase {
    private func progress(
        _ id: String = "card", copied: Int, total: Int, duplicates: Int = 0, unsupported: Int = 0,
        finished: Bool = false, cancelled: Bool = false
    ) -> ImportProgress {
        ImportProgress(
            cardID: id, copied: copied, total: total, bytesCopied: Int64(copied) * 10, bytesTotal: Int64(total) * 10,
            currentFile: finished ? nil : "P1000001.RW2", duplicates: duplicates, unsupported: unsupported,
            finished: finished, cancelled: cancelled)
    }

    private var cardSession: ImportSession {
        ImportSession(cardID: "card", cardName: "LUMIX", keptCount: 352, keptBytes: 3520, skippedCount: 0)
    }

    // MARK: - Texts

    func testCancelBodyCountsWhatStaysAndWhatIsLeftOut() {
        XCTAssertEqual(
            BackupTexts.cancelBody(inRoll: 12, left: 340, source: .card),
            "12 files are in the library and finish backing up. 340 files stay on the card and are not imported.")
        XCTAssertEqual(
            BackupTexts.cancelBody(inRoll: 1, left: 1, source: .card),
            "1 file is in the library and finishes backing up. 1 file stays on the card and is not imported.")
        XCTAssertEqual(
            BackupTexts.cancelBody(inRoll: 0, left: 1_200, source: .card),
            "No file is in the library yet. 1,200 files stay on the card and are not imported.")
        XCTAssertEqual(
            BackupTexts.cancelBody(inRoll: 3, left: 5, source: .files),
            "3 files are in the library and finish backing up. 5 files are not imported.")
        XCTAssertEqual(BackupTexts.cancelBody(inRoll: 2, left: 1, source: .files).hasSuffix("1 file is not imported."), true)
        XCTAssertEqual(BackupTexts.cancelTitle, "Cancel import?")
    }

    func testCountsComeFromTheProgress() {
        let running = progress(copied: 12, total: 352)
        XCTAssertEqual(BackupTexts.filesInRoll(running), 12)
        XCTAssertEqual(BackupTexts.filesLeft(running), 340)
        // Dropped files that were in Roll already are not counted as imported.
        let drop = progress("files-1", copied: 5, total: 9, duplicates: 2)
        XCTAssertEqual(BackupTexts.filesInRoll(drop), 3)
        XCTAssertEqual(BackupTexts.filesLeft(drop), 4)
    }

    func testCancelButtonShowsOnlyWhileFilesAreCopied() {
        let session = cardSession
        XCTAssertTrue(BackupTexts.isCopying(progress(copied: 3, total: 10), session: session))
        XCTAssertFalse(BackupTexts.isCopying(nil, session: session), "before the first progress")
        XCTAssertFalse(BackupTexts.isCopying(progress(copied: 10, total: 10, finished: true), session: session), "copy done")
        XCTAssertFalse(BackupTexts.isCopying(progress("other", copied: 3, total: 10), session: session), "another import")
        XCTAssertFalse(BackupTexts.isCopying(progress(copied: 3, total: 10), session: nil), "no import")
        var cleanOnly = session
        cleanOnly.cleanOnly = true
        XCTAssertFalse(BackupTexts.isCopying(progress(copied: 3, total: 10), session: cleanOnly))
        var cancelled = session
        cancelled.cancelOutcome = ImportSession.CancelOutcome(inRoll: 3, notImported: 7)
        XCTAssertFalse(BackupTexts.isCopying(progress(copied: 3, total: 10), session: cancelled))
    }

    func testSkippedLineOfADrop() {
        XCTAssertNil(BackupTexts.skippedLine(progress("files-1", copied: 1, total: 1)))
        XCTAssertEqual(
            BackupTexts.skippedLine(progress("files-1", copied: 4, total: 4, duplicates: 2, unsupported: 1)),
            "2 files were already in the library. 1 file is not a photo or video and was skipped.")
        XCTAssertEqual(
            BackupTexts.skippedLine(progress("files-1", copied: 4, total: 4, duplicates: 1, unsupported: 3)),
            "1 file was already in the library. 3 files are not photos or videos and were skipped.")
    }

    /// A photo that the user deleted is not in the library.
    func testSkippedLineOfDeletedPhotos() {
        func line(_ duplicates: Int, _ recently: Int, _ forGood: Int) -> String? {
            var drop = progress("files-1", copied: 9, total: 9, duplicates: duplicates)
            drop.inRecentlyDeleted = recently
            drop.deletedForGood = forGood
            return BackupTexts.skippedLine(drop)
        }
        XCTAssertEqual(line(1, 1, 0), "1 file is in Recently Deleted. Restore it there.")
        XCTAssertEqual(line(2, 2, 0), "2 files are in Recently Deleted. Restore them there.")
        XCTAssertEqual(line(1, 0, 1), "You deleted 1 file before. It was not imported. Keep the file if you still want it.")
        XCTAssertEqual(line(3, 0, 3), "You deleted 3 files before. They were not imported. Keep the files if you still want them.")
        XCTAssertEqual(
            line(6, 2, 3),
            "1 file was already in the library. 2 files are in Recently Deleted. Restore them there. "
                + "You deleted 3 files before. They were not imported. Keep the files if you still want them.")
    }

    func testCancelOutcomeAndLine() {
        let before = progress(copied: 12, total: 352)
        let final = progress(copied: 12, total: 12, finished: true, cancelled: true)
        let outcome = BackupTexts.cancelOutcome(final: final, before: before)
        XCTAssertEqual(outcome, ImportSession.CancelOutcome(inRoll: 12, notImported: 340))
        XCTAssertEqual(
            BackupTexts.cancelledLine(outcome, source: .card),
            "Import cancelled. 12 files are in the library and finish backing up. 340 files stay on the card and are not imported.")
        // Without the progress before, nothing is known about the files left out.
        XCTAssertEqual(BackupTexts.cancelOutcome(final: final, before: nil).notImported, 0)
    }

    func testSkippedLineNamesUnreadableItems() {
        var drop = progress("files-1", copied: 1, total: 1, unsupported: 1)
        drop.unreadable = 3
        XCTAssertEqual(
            BackupTexts.skippedLine(drop),
            "1 file is not a photo or video and was skipped. Album cannot read 3 of the dropped items. Allow Album in "
                + "System Settings → Privacy & Security → Files and Folders, or drag them from another folder.")
    }

    func testTheCardTabOpensTheReviewAfterACancel() {
        var session = cardSession
        XCTAssertTrue(BackupTexts.cardTabShowsBackup(session, cardID: "card", card: nil, copied: true))
        XCTAssertFalse(BackupTexts.cardTabShowsBackup(session, cardID: "other", card: nil, copied: true))
        session.cancelOutcome = ImportSession.CancelOutcome(inRoll: 12, notImported: 340)
        XCTAssertFalse(BackupTexts.cardTabShowsBackup(session, cardID: "card", card: nil, copied: true), "the rest of the card can be imported")
        session.cancelOutcome = nil
        session.clean = .closed
        XCTAssertFalse(BackupTexts.cardTabShowsBackup(session, cardID: "card", card: nil, copied: true))
    }

    /// A full disk, a card pulled out, or new photos on the card: the user must be able to import the rest.
    func testTheCardTabOpensTheReviewWhenPhotosAreLeft() {
        var session = cardSession
        session.skippedCount = 3
        func card(new: Int) -> CardSummary {
            CardSummary(
                id: "card", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: nil, newCount: new, newBytes: 0,
                alreadyBackedUpCount: 0)
        }
        func showsBackup(new: Int, copied: Bool = true) -> Bool {
            BackupTexts.cardTabShowsBackup(session, cardID: "card", card: card(new: new), copied: copied)
        }
        XCTAssertTrue(showsBackup(new: 3), "only the photos that the user skipped are left")
        XCTAssertFalse(showsBackup(new: 4), "one photo did not come in, or is new")
        XCTAssertTrue(showsBackup(new: 60, copied: false), "the copy still runs")
        session.cleanOnly = true
        XCTAssertTrue(showsBackup(new: 60), "the clean-card sheet is open")
    }

    func testTheReviewOpensAfterACopyThatFailed() {
        let app = AppEnvironment(engine: StubEngine())
        func card(new: Int) -> CardSummary {
            CardSummary(
                id: "card", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: nil, newCount: new, newBytes: 0,
                alreadyBackedUpCount: 0)
        }
        app.handleForTesting(.cardInserted(card(new: 352)))
        app.beginImport(cardSession)
        XCTAssertTrue(app.cardShowsBackup("card"), "the first progress did not come yet")
        app.handleForTesting(.importProgress(progress(copied: 12, total: 352)))
        XCTAssertTrue(app.cardShowsBackup("card"))
        app.handleForTesting(.cardInserted(card(new: 300)))
        app.handleForTesting(.importProgress(progress(copied: 52, total: 352, finished: true)))
        XCTAssertFalse(app.cardShowsBackup("card"))
        app.handleForTesting(.cardInserted(card(new: 0)))
        XCTAssertTrue(app.cardShowsBackup("card"))
    }

    /// The piles stay when the user leaves the review, until the import starts or the card leaves.
    func testALeftReviewIsKeptUntilTheImport() {
        let app = AppEnvironment(engine: StubEngine())
        let selection = ImportSelection(items: [])
        app.keepReview(selection, cardID: "card")
        app.beginImport(.cleanOnly(cardID: "card", card: nil))
        XCTAssertTrue(app.leftReview(cardID: "card") === selection, "cleaning the card decides nothing about new photos")
        app.beginImport(cardSession)
        XCTAssertNil(app.leftReview(cardID: "card"))
        app.keepReview(selection, cardID: "card")
        app.handleForTesting(.cardRemoved(id: "card"))
        XCTAssertNil(app.leftReview(cardID: "card"), "a formatted card can use the same names")
    }

    // MARK: - Environment

    func testACancelBeforeTheFirstFileEndsTheSession() throws {
        let engine = StubEngine()
        engine.state.withLock {
            $0.cards = [CardSummary(
                id: "card", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: nil, newCount: 352, newBytes: 0,
                alreadyBackedUpCount: 0)]
        }
        let app = AppEnvironment(engine: engine)
        app.handleForTesting(.cardInserted(engine.state.withLock { $0.cards[0] }))
        app.beginImport(cardSession)
        app.route = .backup
        app.handleForTesting(.importProgress(progress(copied: 0, total: 352)))
        app.handleForTesting(.importProgress(progress(copied: 0, total: 0, finished: true, cancelled: true)))

        let session = try XCTUnwrap(app.importSession)
        XCTAssertEqual(session.clean, .closed)
        XCTAssertFalse(session.isActive)
        XCTAssertFalse(BackupTexts.cardTabShowsBackup(session, cardID: "card", card: nil, copied: true))
        XCTAssertEqual(app.route, .importReview(cardID: "card"), "back to the review of the card")
    }

    func testAFinishedProgressOfAnEarlierCardImportIsNotKept() {
        let app = AppEnvironment(engine: StubEngine())
        app.beginImport(cardSession)
        app.handleForTesting(.importProgress(progress(copied: 5, total: 5, finished: true)))
        app.beginImport(cardSession)
        XCTAssertNil(app.importProgress, "the progress of the earlier import of this card is not this import's")
        app.handleForTesting(.importProgress(progress(copied: 1, total: 5)))
        app.beginImport(cardSession)
        XCTAssertNotNil(app.importProgress, "a progress that is still running is this import's")
    }

    func testADropIsRefusedOnlyWhileTheCardIsCopied() async {
        let engine = StubEngine()
        let app = AppEnvironment(engine: engine)
        app.beginImport(cardSession)
        // Copy to this Mac running: refused.
        app.handleForTesting(.importProgress(progress(copied: 3, total: 352)))
        let problem = await app.importDroppedFiles([URL(fileURLWithPath: "/tmp/a.jpg")])
        XCTAssertEqual(problem, "Finish or cancel the card import first.")
        XCTAssertEqual(engine.state.withLock { $0.dropped }, [])
        XCTAssertEqual(app.importSession?.cardID, "card")

        // Copy done, uploads running: the drop is taken, and the card's session waits for its card tab.
        app.handleForTesting(.importProgress(progress(copied: 352, total: 352, finished: true)))
        let after = await app.importDroppedFiles([URL(fileURLWithPath: "/tmp/a.jpg")])
        XCTAssertNil(after)
        XCTAssertEqual(app.importSession?.source, .files)
        XCTAssertEqual(app.parkedCardSession?.cardID, "card")

        // The card tab brings the card's backup and clean-card flow back.
        XCTAssertFalse(app.resumeCardSession(for: "other"))
        XCTAssertTrue(app.resumeCardSession(for: "card"))
        XCTAssertEqual(app.importSession?.cardID, "card")
        XCTAssertEqual(app.importSession?.clean, .waiting)
        XCTAssertNil(app.parkedCardSession)
    }

    func testTheParkedCardWaitsWhileTheDropIsCopied() async throws {
        let engine = StubEngine()
        engine.state.withLock { $0.droppedImportID = "files-2" }
        let app = AppEnvironment(engine: engine)
        app.beginImport(cardSession)
        app.handleForTesting(.importProgress(progress(copied: 352, total: 352, finished: true)))
        let problem = await app.importDroppedFiles([URL(fileURLWithPath: "/tmp/a.jpg")])
        XCTAssertNil(problem)
        app.handleForTesting(.importProgress(progress("files-2", copied: 1, total: 5)))

        // The drop is still copied: the card tab shows the drop's backup screen, and the card stays parked.
        XCTAssertTrue(app.resumeCardSession(for: "card"))
        XCTAssertEqual(app.importSession?.cardID, "files-2")
        XCTAssertEqual(app.importProgress?.cardID, "files-2")
        XCTAssertTrue(BackupTexts.isCopying(app.importProgress, session: app.importSession), "the drop can be cancelled")
        XCTAssertEqual(app.parkedCardSession?.cardID, "card")

        // The drop's copy ended: the card comes back.
        app.handleForTesting(.importProgress(progress("files-2", copied: 5, total: 5, finished: true)))
        XCTAssertTrue(app.resumeCardSession(for: "card"))
        XCTAssertEqual(app.importSession?.cardID, "card")
        XCTAssertNil(app.parkedCardSession)
    }

    func testALargeDropAsksFirst() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("RollLargeDrop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<3 { try Data("x".utf8).write(to: folder.appendingPathComponent("P\(index).JPG")) }
        let engine = StubEngine()
        let app = AppEnvironment(engine: engine)
        var asked: [Int] = []
        var lookingWhileAsked = true

        let declined = await app.importDroppedFiles([folder], askAbove: 2) { count in
            asked.append(count)
            lookingWhileAsked = app.lookingForDroppedFiles
            return false
        }
        XCTAssertNil(declined, "a declined drop is no failure")
        XCTAssertEqual(asked, [3])
        XCTAssertFalse(lookingWhileAsked, "the question replaces the looking state")
        XCTAssertEqual(engine.state.withLock { $0.dropped }, [])
        XCTAssertFalse(app.lookingForDroppedFiles)

        let accepted = await app.importDroppedFiles([folder], askAbove: 2) { _ in true }
        XCTAssertNil(accepted)
        XCTAssertEqual(engine.state.withLock { $0.dropped }.count, 1)
        XCTAssertFalse(app.lookingForDroppedFiles)

        // A small drop does not ask.
        let small = await app.importDroppedFiles([folder], askAbove: 1000) { _ in
            XCTFail("asked")
            return false
        }
        XCTAssertNil(small)
        XCTAssertEqual(BackupTexts.largeDropTitle(4_210), "Import 4,210 files?")
    }

    func testCancelFollowsTheEngineAndKeepsTheImportedCount() async throws {
        let engine = StubEngine()
        let app = AppEnvironment(engine: engine)
        app.beginImport(cardSession)
        app.handleForTesting(.importProgress(progress(copied: 12, total: 352)))
        XCTAssertTrue(BackupTexts.isCopying(app.importProgress, session: app.importSession))

        try await app.cancelImport()
        XCTAssertEqual(engine.state.withLock { $0.cancelled }, ["card"])

        app.handleForTesting(.importProgress(progress(copied: 12, total: 12, finished: true, cancelled: true)))
        let session = try XCTUnwrap(app.importSession)
        XCTAssertEqual(session.cancelOutcome, ImportSession.CancelOutcome(inRoll: 12, notImported: 340))
        XCTAssertEqual(session.keptCount, 12)
        XCTAssertEqual(session.keptBytes, 120)
        XCTAssertFalse(BackupTexts.isCopying(app.importProgress, session: app.importSession), "nothing left to cancel")
        XCTAssertTrue(session.isActive, "the backup of the imported files goes on")
    }

    func testDroppedFilesOpenTheBackupScreen() async {
        let engine = StubEngine()
        engine.state.withLock { $0.droppedImportID = "files-7" }
        let app = AppEnvironment(engine: engine)
        let urls = [URL(fileURLWithPath: "/Users/me/Desktop/Trip")]

        let problem = await app.importDroppedFiles(urls)

        XCTAssertNil(problem)
        XCTAssertEqual(engine.state.withLock { $0.dropped }, [urls])
        XCTAssertEqual(app.route, .backup)
        XCTAssertEqual(app.importSession?.cardID, "files-7")
        XCTAssertEqual(app.importSession?.source, .files)
        // The drop's file count comes from the engine's progress.
        app.handleForTesting(.importProgress(progress("files-7", copied: 0, total: 9, duplicates: 0, unsupported: 2)))
        XCTAssertEqual(app.importSession?.keptCount, 9)
        app.handleForTesting(.importProgress(progress("files-7", copied: 9, total: 9, duplicates: 3, unsupported: 2, finished: true)))
        XCTAssertEqual(app.importSession?.keptCount, 6)
        XCTAssertNil(app.importSession?.cancelOutcome)
        // No card: the clean-card sheet never asks.
        XCTAssertFalse(app.sessionCardIsMounted)
    }

    func testAFailedDropSaysWhy() async {
        let engine = StubEngine()
        engine.state.withLock { $0.dropFailure = EngineError.noSupportedFiles(2) }
        let app = AppEnvironment(engine: engine)
        let problem = await app.importDroppedFiles([URL(fileURLWithPath: "/tmp/a.txt")])
        XCTAssertEqual(problem, "None of the 2 dropped files is a photo or video that Album imports.")
        XCTAssertNil(app.importSession)
        XCTAssertEqual(app.route, .library(SearchQuery()))
    }

    func testDropsAreTakenOnTheBrowsingScreensOnly() {
        let app = AppEnvironment(engine: StubEngine())
        for route: Route in [.library(SearchQuery()), .collections, .collection("Trip"), .people, .person(1)] {
            app.route = route
            XCTAssertTrue(app.acceptsFileDrops, "\(route)")
        }
        for route: Route in [.backup, .settings, .importReview(cardID: "c"), .photo(1, context: SearchQuery()), .recentlyDeleted] {
            app.route = route
            XCTAssertFalse(app.acceptsFileDrops, "\(route)")
        }
        app.route = .library(SearchQuery())
        app.showsFirstRun = true
        XCTAssertFalse(app.acceptsFileDrops, "not under the first run")
    }
}
