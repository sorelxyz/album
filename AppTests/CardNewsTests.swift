import RollCore
import RollEngine
import XCTest
@testable import Roll

/// "You can take the card out": only when every kept file is copied to this Mac and checked.
@MainActor
final class CardNewsTests: XCTestCase {
    private func session(kept: Int = 64) -> ImportSession {
        ImportSession(cardID: "card", cardName: "LUMIX", keptCount: kept, keptBytes: 640, skippedCount: 0)
    }

    private func progress(_ copied: Int, of total: Int = 64, finished: Bool = true, cancelled: Bool = false) -> ImportProgress {
        ImportProgress(
            cardID: "card", copied: copied, total: total, bytesCopied: 0, bytesTotal: 0, currentFile: nil, finished: finished,
            cancelled: cancelled)
    }

    private func status(kept: Int = 64, local: Int = 64, safe: Int = 0) -> CardImportStatus {
        CardImportStatus(
            kept: kept, localVerified: local, fullyBackedUp: safe, deletableNow: 0, olderBackedUp: 0, olderBackedUpSince: nil)
    }

    func testTheCardCanGoOnlyWhenEveryFileIsChecked() {
        func news(_ progress: ImportProgress?, _ status: CardImportStatus?, _ session: ImportSession? = nil) -> String? {
            BackupTexts.cardNews(session: session ?? self.session(), progress: progress, status: status)
        }
        XCTAssertEqual(news(progress(64), status()), "64 photos are in. You can take the card out.")
        XCTAssertEqual(
            news(progress(1, of: 1), status(kept: 1, local: 1), session(kept: 1)), "1 photo is in. You can take the card out.")
        XCTAssertNil(news(progress(64, finished: false), status()), "still copying")
        XCTAssertNil(news(progress(64), status(local: 63)), "one file is not checked")
        XCTAssertNil(news(progress(64), nil), "the engine did not answer")
        XCTAssertNil(news(nil, status()))
        XCTAssertNil(news(progress(64, cancelled: true), status()))
        // The checked files of the card never hide a file that failed.
        XCTAssertEqual(news(progress(62), status()), "2 photos were not copied. They are still on the card.")
        XCTAssertEqual(news(progress(63), status(local: 63)), "1 photo was not copied. It is still on the card.")
        var drop = session()
        drop.source = .files
        XCTAssertNil(news(progress(64), status(), drop), "a drop has no card")
    }

    func testItIsSaidOnceAfterTheEnginesAnswer() async throws {
        let engine = StubEngine()
        engine.state.withLock { $0.importStatus["card"] = status(local: 10) }
        let app = AppEnvironment(engine: engine)
        func settle() async { try? await Task.sleep(for: .milliseconds(60)) }
        app.beginImport(session())
        app.handleForTesting(.importProgress(progress(10, finished: false)))
        await settle()
        XCTAssertNil(app.toasts.current)

        app.handleForTesting(.importProgress(progress(64)))
        await settle()
        XCTAssertNil(app.toasts.current, "copied, but not checked")

        engine.state.withLock { $0.importStatus["card"] = status() }
        app.handleForTesting(.backupProgress(.idle))
        await settle()
        XCTAssertEqual(app.toasts.current?.text, "64 photos are in. You can take the card out.")

        app.toasts.dismiss()
        app.handleForTesting(.backupProgress(.idle))
        await settle()
        XCTAssertNil(app.toasts.current, "once")

        // The next import of the card has its own message.
        app.beginImport(session())
        app.handleForTesting(.importProgress(progress(60)))
        await settle()
        XCTAssertEqual(app.toasts.current?.text, "4 photos were not copied. They are still on the card.")
    }
}

/// What needs the user on the backup page.
final class BackupProblemTests: XCTestCase {
    private let ready = SetupState(
        hasKeys: true, destinations: [DestinationSettings(id: "hot", kind: .sftp), DestinationSettings(id: "cold", kind: .s3)])

    private func words(_ health: Health, paused: Bool = false) -> BackupWords {
        BackupWords.make(
            status: EngineStatus(health: health, pendingUploads: 3, lastSnapshotAt: nil, destinations: [], uploadsPaused: paused),
            progress: .idle, importProgress: nil, libraryCount: 10)
    }

    func testWaitingIsNoProblem() {
        for pause: PauseReason in [
            .noNetwork, .lowBattery, .expensiveNetwork, .userPaused, .placeNotConnected(id: "hot", name: "Photos"),
        ] {
            XCTAssertNil(BackupProblem.make(words: words(.backingUp), pause: pause, setup: ready))
        }
        XCTAssertNil(BackupProblem.make(words: words(.safe), pause: nil, setup: ready))
    }

    func testEveryProblemHasItsWayOut() {
        let keys = SetupState(hasKeys: false, destinations: [])
        XCTAssertEqual(
            BackupProblem.make(words: words(.attention("Set up the encryption keys to start backups.")), pause: .missingKeys, setup: keys),
            BackupProblem(text: "Set up the encryption keys to start backups.", action: .setUpKeys))
        XCTAssertEqual(BackupProblem.make(words: words(.backingUp), pause: .missingKeys, setup: keys)?.action, .setUpKeys)
        // The engine did not say what is set up: a text, and no button that could be the wrong one.
        XCTAssertNil(BackupProblem.make(words: words(.backingUp), pause: .missingKeys, setup: nil))
        XCTAssertEqual(
            BackupProblem.make(words: words(.attention("The helper does not answer.")), pause: nil, setup: nil),
            BackupProblem(text: "The helper does not answer.", action: nil))

        let none = SetupState(hasKeys: true, destinations: [])
        XCTAssertEqual(
            BackupProblem.make(words: words(.attention("Set up a backup place.")), pause: nil, setup: none)?.action, .openSettings)

        // Also while the user paused: the headline has "Go on", the problem its own button.
        let keychain = Engine.secretReadMessage(destinationID: "hot")
        XCTAssertEqual(
            BackupProblem.make(words: words(.attention(keychain), paused: true), pause: .userPaused, setup: ready)?.action, .tryAgain)

        XCTAssertEqual(
            BackupProblem.make(words: words(.backingUp), pause: .destinationError(id: "cold", message: "No such bucket."), setup: ready),
            BackupProblem(text: "Cloud copy 2: No such bucket.", action: .tryAgain))

        // The backup cannot help files that did not come from the card.
        XCTAssertEqual(
            BackupProblem.make(words: words(.attention("2 files were not imported.")), pause: nil, setup: ready, copyFailed: true),
            BackupProblem(text: "2 files were not imported.", action: nil))
    }
}
