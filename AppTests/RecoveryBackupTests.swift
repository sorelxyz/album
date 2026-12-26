import Foundation
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// A library that comes back, on the backup page and next to the circle.
@MainActor
final class RecoveryBackupTests: XCTestCase {
    private let places = [
        DestinationStatus(id: "hot", kind: .sftp, reachable: true, verifiedBytes: 0),
        DestinationStatus(id: "cold", kind: .s3, reachable: true, verifiedBytes: 0),
    ]
    private let setup = SetupState(hasKeys: true, destinations: [
        DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.net"), DestinationSettings(id: "cold", kind: .s3, bucket: "album"),
    ])

    private func status(_ health: Health, pending: Int = 0) -> EngineStatus {
        EngineStatus(health: health, pendingUploads: pending, lastSnapshotAt: nil, destinations: places)
    }

    private func words(_ health: Health, _ recovery: RecoveryStatus, progress: BackupProgress = .idle) -> BackupWords {
        BackupWords.make(status: status(health), progress: progress, importProgress: nil, libraryCount: 410, recovery: recovery)
    }

    private let photo = WaitingPhoto(assetID: 7, name: "P1055415.RW2", date: Date(timeIntervalSince1970: 1_798_000_000), reason: .missing)

    func testTheHeadlineSaysHowManyAreBack() {
        let words = self.words(.backingUp, RecoveryStatus(phase: .fillingIn(done: 124, total: 410)))
        XCTAssertEqual(words.state, .bringingBack)
        XCTAssertEqual(words.title, "Bringing back 124 of 410")
        XCTAssertEqual(words.line, "You can use Album now.")
        XCTAssertEqual(words.fraction, 124.0 / 410, accuracy: 0.001)
        XCTAssertEqual(words.action, .pause)
    }

    /// Why the photos do not come now is more important than what the user can do meanwhile.
    func testTheReasonOfAWaitIsShown() {
        let waits = RecoveryStatus(phase: .fillingIn(done: 124, total: 410), message: "Your photos come back later: no internet connection.")
        XCTAssertEqual(words(.backingUp, waits).line, "Your photos come back later: no internet connection.")
    }

    /// Every file is here, and the backup places are still looked through: nothing says yet that it is complete.
    func testTheLastCheckIsNotTheEnd() {
        let words = self.words(.backingUp, RecoveryStatus(phase: .fillingIn(done: 410, total: 410)))
        XCTAssertEqual(words.state, .bringingBack)
        XCTAssertEqual(words.title, "All 410 are back")
        XCTAssertEqual(words.line, "Album checks them against your backup.")
    }

    func testBeforeTheLibraryIsHere() {
        XCTAssertEqual(words(.backingUp, RecoveryStatus(phase: .loading)).title, "Bringing your library back")
    }

    /// A problem is still a problem, and the number stays.
    func testAProblemComesFirst() {
        let words = self.words(.attention("Cloud copy 1 refused the password."), RecoveryStatus(phase: .fillingIn(done: 124, total: 410)))
        XCTAssertEqual(words.state, .attention)
        XCTAssertEqual(words.title, "Bringing back 124 of 410")
        XCTAssertEqual(words.detail, "Cloud copy 1 refused the password.")
    }

    func testAfterItThePageIsAsBefore() {
        XCTAssertEqual(words(.safe, .idle).state, .safe)
        XCTAssertEqual(words(.safe, .idle).title, "All 410 backed up")
    }

    /// A photo without a file is never part of "all".
    func testAPhotoWithoutAFileIsNotBackedUp() {
        let waits = RecoveryStatus(phase: .idle, waiting: [photo])
        let words = self.words(.safe, waits)
        XCTAssertEqual(words.title, "409 of 410 backed up")
        XCTAssertLessThan(words.fraction, 1)
        let bar = BackupBar.make(
            words: words, progress: .idle, importProgress: nil, library: .init(), libraryCount: 410, recovery: waits)
        XCTAssertEqual(bar?.parts.map(\.count), [409, 1])
    }

    /// The catalog knows no backup of it, and it is not on this Mac either.
    func testAMissingPhotoIsNotOnlyOnThisMac() {
        let missing = RecoveryStatus(phase: .idle, waiting: [photo])
        let words = self.words(.attention("1 photo is missing in your backup. Import it again."), missing)
        func bar(_ library: BackupBar.Counts) -> BackupBar? {
            BackupBar.make(
                words: words, progress: .idle, importProgress: nil, library: library, libraryCount: 410, recovery: missing)
        }
        XCTAssertEqual(bar(.init(inBothClouds: 409, inOneCloud: 0, onlyOnThisMac: 1))?.parts.map(\.words), ["in both backups", "without a file"])
        XCTAssertEqual(bar(.init(inBothClouds: 406, inOneCloud: 2, onlyOnThisMac: 2))?.parts.map(\.count), [406, 2, 1, 1])
        XCTAssertEqual(bar(.init(inBothClouds: 409, inOneCloud: 1, onlyOnThisMac: 0))?.total, 410)
    }

    func testTheBarOfPhotosThatComeBack() {
        let recovery = RecoveryStatus(phase: .fillingIn(done: 124, total: 410))
        let bar = BackupBar.make(
            words: words(.backingUp, recovery), progress: .idle, importProgress: nil, library: .init(), libraryCount: 410, recovery: recovery)
        XCTAssertEqual(bar?.parts.map(\.count), [124, 286])
        XCTAssertEqual(bar?.parts.map(\.words), ["on this Mac", "to come back"])
    }

    /// The engine stops the photos that come back too.
    func testAPauseStopsThePhotosThatComeBack() {
        let recovery = RecoveryStatus(
            phase: .fillingIn(done: 124, total: 410), message: "Paused. New photos are not backed up either.")
        var paused = status(.backingUp)
        paused.uploadsPaused = true
        let words = BackupWords.make(status: paused, progress: .idle, importProgress: nil, libraryCount: 410, recovery: recovery)
        XCTAssertEqual(words.state, .paused)
        XCTAssertEqual(words.title, "Bringing back 124 of 410")
        XCTAssertEqual(words.line, "Paused. New photos are not backed up either.")
        XCTAssertEqual(words.action, .goOn)
        XCTAssertEqual(BackupWords.pauseButton(status: paused, copying: false, recovery: recovery)?.pauses, false)
        let bar = BackupBar.make(
            words: words, progress: .idle, importProgress: nil, library: .init(), libraryCount: 410, recovery: recovery)
        XCTAssertEqual(bar?.parts.map(\.count), [124, 286])
    }

    /// Before the library is here there is nothing to pause.
    func testNothingPausesWhileTheLibraryIsMade() {
        let loading = RecoveryStatus(phase: .loading)
        XCTAssertNil(BackupWords.pauseButton(status: status(.backingUp), copying: false, recovery: loading))
        XCTAssertNil(self.words(.backingUp, loading).action)
        XCTAssertNotNil(BackupWords.pauseButton(status: status(.backingUp), copying: false))
        let fills = RecoveryStatus(phase: .fillingIn(done: 124, total: 410))
        XCTAssertEqual(BackupWords.pauseButton(status: status(.safe), copying: false, recovery: fills)?.pauses, true)
    }

    // MARK: What the user can do

    /// "Try again" does not bring a missing file back: the page shows which ones they are.
    func testMissingPhotosShowTheirList() {
        let missing = RecoveryStatus(phase: .idle, waiting: [photo])
        let text = "1 photo is missing in your backup. Album keeps its place: import its file again if you have it."
        let problem = BackupProblem.make(
            words: words(.attention(text), missing), pause: nil, setup: setup, recovery: missing, keys: nil)
        XCTAssertEqual(problem?.action, .showWaiting)
        XCTAssertEqual(problem?.text, text)
        let other = BackupProblem.make(
            words: words(.attention("Cloud copy 1 refused the password."), missing), pause: nil, setup: setup, recovery: missing, keys: nil)
        XCTAssertEqual(other?.action, .tryAgain)
    }

    func testACopiedDiskAsksForAKey() {
        let keys = KeysStatus(activeMac: .init(isThisMac: false, name: "MacBook Pro"), movedFromAnotherMac: true)
        let problem = BackupProblem.make(
            words: words(.attention("This library came from another Mac. Type your passphrase or your paper key to use it on this Mac."), .idle),
            pause: nil, setup: setup, recovery: .idle, keys: keys)
        XCTAssertEqual(problem?.action, .typeKey)
    }

    // MARK: Back up now

    func testWhenTheLibraryDataWasBackedUp() {
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14))!
        XCTAssertEqual(
            BackupTexts.libraryDataLine(now.addingTimeInterval(-3_600), now: now),
            "Your albums, edits and people were backed up today, 13:00.")
        XCTAssertEqual(BackupTexts.libraryDataLine(nil, now: now), "Your albums, edits and people are not in your backup yet.")
    }

    // MARK: Waiting photos

    func testReasons() {
        XCTAssertEqual(RecoveryTexts.reason(.missing, places: 2), "Missing in both backup places. Import the file again if you have it.")
        XCTAssertEqual(RecoveryTexts.reason(.missing, places: 1), "Missing in your backup. Import the file again if you have it.")
        for reason in [WaitingPhoto.Reason.neverUploaded, .missing, .otherCopy, .archived] {
            XCTAssertLessThanOrEqual(RecoveryTexts.shortReason(reason).split(separator: " ").count, 2, "it is on a small tile")
        }
    }
}

/// The app follows what the engine says about the keys and the active Mac.
@MainActor
final class RecoveryCenterTests: XCTestCase {
    private func app(_ engine: StubEngine) -> AppEnvironment { AppEnvironment(engine: engine, mode: .inProcess) }

    private func settle(_ done: () -> Bool) async throws {
        for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(2)) }
    }

    /// Until the engine answered, nobody says that this Mac only shows the library.
    func testTheBarWaitsForAnAnswer() async throws {
        let engine = StubEngine()
        engine.state.withLock { $0.recovery.keys = KeysStatus(activeMac: .init(isThisMac: false, name: "New MacBook")) }
        let app = app(engine)
        XCTAssertFalse(app.recovery.isInactive)
        app.handleForTesting(.recoveryChanged)
        try await settle { app.recovery.isInactive }
        XCTAssertTrue(app.recovery.isInactive)
    }

    /// The protecting rule: the button asks first, and says why when it cannot be.
    func testUseThisMacAgainAsksFirst() async {
        let engine = StubEngine()
        let app = app(engine)
        app.recovery.take(.idle, keys: KeysStatus(activeMac: .init(isThisMac: false, name: "New MacBook")), hasKeys: true)
        app.recovery.useThisMac()
        XCTAssertNotNil(app.recovery.takeOver)
        XCTAssertEqual(engine.state.withLock { $0.recovery.changes }, [])
        app.recovery.closeTakeOver()
        await app.recovery.confirmTakeOver()
        XCTAssertEqual(engine.state.withLock { $0.recovery.changes }, [], "a closed question has no answer")
        engine.state.withLock { state in
            state.recovery.takeOverFailure = EngineError.uploadsNotFinished
            state.recovery.keys = KeysStatus(activeMac: .init(isThisMac: false, name: "New MacBook"))
        }
        app.recovery.useThisMac()
        await app.recovery.confirmTakeOver()
        XCTAssertEqual(
            app.recovery.takeOver?.problem, "Some photos of this Mac are not in the backup yet. Wait until their backup is finished.")
        engine.state.withLock { $0.recovery.takeOverFailure = nil }
        await app.recovery.confirmTakeOver()
        XCTAssertNil(app.recovery.takeOver)
        XCTAssertEqual(engine.state.withLock { $0.recovery.changes }, ["take over", "take over"])
    }

    /// The helper stops answering: what it said last still counts, and nobody says "never tested" or takes the bar away.
    func testNoAnswerKeepsTheLastOne() async throws {
        let engine = StubEngine()
        let keys = KeysStatus(passphraseSetAt: Date(), activeMac: .init(isThisMac: false, name: "New MacBook"))
        engine.state.withLock { $0.recovery.keys = keys }
        let app = app(engine)
        app.recovery.refresh()
        try await settle { app.recovery.isInactive }
        engine.state.withLock { $0.answers = false }
        app.recovery.refresh()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(app.recovery.isInactive)
        XCTAssertEqual(app.recovery.keys, keys)
    }

    /// The connection ended when the take-over was done already.
    func testATakeOverThatWorkedIsNoFailure() async {
        let engine = StubEngine()
        let app = app(engine)
        app.recovery.take(.idle, keys: KeysStatus(activeMac: .init(isThisMac: false, name: "New MacBook")), hasKeys: true)
        engine.state.withLock { state in
            state.recovery.takeOverFailure = StubEngine.Unused()
            state.recovery.keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
        }
        app.recovery.useThisMac()
        await app.recovery.confirmTakeOver()
        XCTAssertNil(app.recovery.takeOver)
        XCTAssertEqual(app.toasts.current?.text, "You use the library on this Mac again")
    }

    private let newerWork = "“MacBook Pro” saved newer work, so this Mac only shows the library now."
    private let gaveUp = KeysStatus(activeMac: .init(isThisMac: false, name: "MacBook Pro"), otherMacHasNewerWork: true)

    /// The protecting rule: nobody says "You use the library on this Mac again" when this Mac gave it up at once.
    func testATakeOverThatWasGivenUpIsNoSuccess() async {
        let engine = StubEngine()
        let app = app(engine)
        app.recovery.take(.idle, keys: KeysStatus(activeMac: .init(isThisMac: false, name: "MacBook Pro")), hasKeys: true)
        engine.state.withLock { $0.recovery.keys = gaveUp }
        app.recovery.useThisMac()
        await app.recovery.confirmTakeOver()
        XCTAssertNil(app.recovery.takeOver)
        XCTAssertEqual(app.toasts.current?.text, newerWork)
    }

    /// The protecting rule: an older library comes back only after a yes to the question that says what is not in it.
    func testNewerWorkThatIsOutOfReachIsASecondQuestion() async {
        let engine = StubEngine()
        let app = app(engine)
        app.recovery.take(.idle, keys: gaveUp, hasKeys: true)
        engine.state.withLock { state in
            state.recovery.keys = gaveUp
            state.recovery.takeOverFailure = EngineError.newerWorkOutOfReach(mac: "MacBook Pro", places: "Cloud copy 2")
        }
        func changes() -> [String] { engine.state.withLock { $0.recovery.changes } }
        app.recovery.useThisMac()
        await app.recovery.confirmTakeOver(withoutNewerWork: true)
        XCTAssertEqual(changes(), [], "nobody asked that yet")
        await app.recovery.confirmTakeOver()
        let question = RecoveryCenter.TakeOver(missing: .init(mac: "MacBook Pro", places: "Cloud copy 2"))
        XCTAssertEqual(app.recovery.takeOver, question)
        XCTAssertNil(app.toasts.current)
        // "Try again": the place is still silent.
        await app.recovery.confirmTakeOver()
        XCTAssertEqual(app.recovery.takeOver, question)
        // Another problem does not take the question away.
        engine.state.withLock { $0.recovery.takeOverFailure = EngineError.backupCheckFailed("Cloud copy 1") }
        await app.recovery.confirmTakeOver(withoutNewerWork: true)
        XCTAssertEqual(app.recovery.takeOver?.missing, question.missing)
        XCTAssertEqual(app.recovery.takeOver?.problem, "Album could not reach Cloud copy 1. Check the connection, then try again.")
        XCTAssertEqual(changes(), ["take over", "take over", "take over without newer work"])

        engine.state.withLock { state in
            state.recovery.takeOverFailure = nil
            state.recovery.keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
        }
        await app.recovery.confirmTakeOver(withoutNewerWork: true)
        XCTAssertNil(app.recovery.takeOver)
        XCTAssertEqual(app.toasts.current?.text, "You use the library on this Mac again")
    }

    /// "It is in your backup, and works on a new Mac now" was true for the passphrase from before.
    func testAChangedPassphraseIsNotShownWithTheStateFromBefore() async {
        let engine = StubEngine()
        let app = app(engine)
        let recovery = RecoveryCenter(environment: app, owner: StubOwner(.success(true)))
        let before = KeysStatus(passphraseSetAt: Date(), activeMac: .init(isThisMac: true, name: nil), passphraseInBackup: true)
        var after = before
        (after.passphraseInBackup, after.newPassphraseSince, after.oldPassphraseInBackup) = (false, Date(), true)
        for answers in [true, false] {
            recovery.take(.idle, keys: before, hasKeys: true)
            engine.state.withLock { ($0.recovery.keys, $0.answers) = (after, answers) }
            await recovery.settings.open(.passphrase)
            (recovery.settings.passphrase, recovery.settings.again) = ("a new passphrase", "a new passphrase")
            await recovery.settings.changePassphrase()
            XCTAssertTrue(recovery.settings.passphraseChanged)
            XCTAssertEqual(recovery.settings.knowsTheChange, answers)
            XCTAssertEqual(recovery.keys, answers ? after : before)
        }
    }

    /// The backup places answer seconds or days after the take-over: the words of the moment do not stay.
    func testNewerWorkThatIsFoundLaterIsSaid() async {
        let engine = StubEngine()
        let app = app(engine)
        app.recovery.take(.idle, keys: KeysStatus(activeMac: .init(isThisMac: false, name: "MacBook Pro")), hasKeys: true)
        engine.state.withLock { $0.recovery.keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil)) }
        app.recovery.useThisMac()
        await app.recovery.confirmTakeOver()
        XCTAssertEqual(app.toasts.current?.text, "You use the library on this Mac again")
        app.recovery.take(.idle, keys: KeysStatus(activeMac: .init(isThisMac: true, name: nil)), hasKeys: true)
        app.recovery.take(.idle, keys: gaveUp, hasKeys: true)
        XCTAssertEqual(app.toasts.current?.text, newerWork)
        app.toasts.dismiss()
        app.recovery.take(RecoveryStatus(phase: .idle, message: newerWork), keys: gaveUp, hasKeys: true)
        XCTAssertNil(app.toasts.current, "once")
        XCTAssertNil(app.recovery.news, "the bar says it already")
        let saved = newerWork + " Your changes on this Mac are saved in catalog-before-move.sqlite."
        app.recovery.take(RecoveryStatus(phase: .idle, message: saved), keys: gaveUp, hasKeys: true)
        XCTAssertEqual(app.recovery.news, saved, "the file is new")
    }

    /// "Wait" alone does not help when the backup itself waits for the user.
    func testPhotosThatAreNotUploadedSayWhatHoldsThemUp() {
        let start = "Some photos of this Mac are not in the backup yet."
        var status = EngineStatus(health: .backingUp, pendingUploads: 4, lastSnapshotAt: nil, destinations: [
            DestinationStatus(id: "hot", kind: .sftp, reachable: true, verifiedBytes: 0),
            DestinationStatus(id: "cold", kind: .local, reachable: true, verifiedBytes: 0),
        ])
        XCTAssertEqual(RecoveryTexts.uploadsNotFinished(nil), "\(start) Wait until their backup is finished.")
        XCTAssertEqual(RecoveryTexts.uploadsNotFinished(status), "\(start) Wait until their backup is finished.")
        status.destinations[0].reachable = false
        XCTAssertEqual(
            RecoveryTexts.uploadsNotFinished(status), "\(start) Cloud copy 1 does not answer. Check the connection, then wait until it is finished.")
        status.destinations[1].missingDrive = "Photos"
        XCTAssertEqual(RecoveryTexts.uploadsNotFinished(status), "\(start) Connect Photos, then wait until it is finished.")
        status.uploadsPaused = true
        XCTAssertEqual(
            RecoveryTexts.uploadsNotFinished(status),
            "\(start) You paused the backup. Press “Go on” on the Backup page, then wait until it is finished.")
    }

    func testAnActiveMacHasNothingToTakeOver() {
        let app = app(StubEngine())
        app.recovery.take(.idle, keys: KeysStatus(activeMac: .init(isThisMac: true, name: "This Mac")), hasKeys: true)
        app.recovery.useThisMac()
        XCTAssertNil(app.recovery.takeOver)
        XCTAssertNil(app.recovery.flow)
    }

    func testACopiedDiskGoesToTheKeyPage() {
        let app = app(StubEngine())
        app.recovery.take(
            .idle, keys: KeysStatus(activeMac: .init(isThisMac: false, name: nil), movedFromAnotherMac: true), hasKeys: true)
        app.recovery.useThisMac()
        XCTAssertNil(app.recovery.takeOver)
        XCTAssertEqual(app.recovery.flow?.purpose, .copiedDisk)
        XCTAssertEqual(app.recovery.flow?.page, .unlock)
    }

    /// A backup place that was away during the recovery answers days later: the pages are closed then, and the backup page says it.
    /// The preview engine keeps what is hidden apart from the real app.
    func testNewsAfterTheRecoveryIsShownUntilTheUserHidesIt() {
        let engine = PreviewEngine()
        let app = AppEnvironment(engine: engine, mode: .inProcess)
        let keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
        func take(_ message: String?, _ phase: RecoveryStatus.Phase = .idle) {
            app.recovery.take(RecoveryStatus(phase: phase, message: message), keys: keys, hasKeys: true)
        }
        take(nil)
        XCTAssertNil(app.recovery.news)
        take("Old Mac saved newer work.", .fillingIn(done: 1, total: 410))
        XCTAssertNil(app.recovery.news, "the headline says it")
        take("Old Mac saved newer work.")
        XCTAssertEqual(app.recovery.news, "Old Mac saved newer work.")
        app.recovery.hideNews()
        XCTAssertNil(app.recovery.news)
        take("Another Mac saved newer work.")
        XCTAssertEqual(app.recovery.news, "Another Mac saved newer work.", "other words show again")
    }

    /// The app was closed while the helper puts the library together.
    func testTheAppFollowsARecoveryThatRuns() {
        let app = app(StubEngine())
        let keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
        app.recovery.take(RecoveryStatus(phase: .loading), keys: keys, hasKeys: false)
        XCTAssertEqual(app.recovery.flow?.page, .loading)
        app.recovery.endFlow()
        XCTAssertNotNil(app.recovery.flow, "it cannot be left")
        app.showsFirstRun = true
        app.recovery.take(RecoveryStatus(phase: .fillingIn(done: 1, total: 410)), keys: keys, hasKeys: true)
        XCTAssertEqual(app.recovery.flow?.page, .done)
        XCTAssertFalse(app.showsFirstRun)
        app.recovery.endFlow()
        XCTAssertNil(app.recovery.flow)
    }

    func testBackUpNowSaysWhatHappened() async {
        let engine = StubEngine()
        let app = app(engine)
        await app.recovery.backUpNow()
        XCTAssertEqual(app.toasts.current?.text, "Your library is backed up")
        engine.state.withLock { $0.recovery.backUpFailure = EngineError.libraryDataNotUploaded("the internet is away.") }
        await app.recovery.backUpNow()
        XCTAssertEqual(app.recovery.backUpProblem, "Album could not finish the backup of your library data: the internet is away.")
        XCTAssertFalse(app.recovery.isBackingUp)
    }

    // MARK: First run

    func testTheFirstRunAsksWhetherThereIsALibrary() {
        let keys = KeysSetupModel(defaults: UserDefaults(suiteName: "roll.tests.\(UUID().uuidString)")!)
        XCTAssertTrue(FirstRunView.welcomes(setup: SetupState(hasKeys: false, destinations: []), keys: keys))
        let place = DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.net")
        XCTAssertTrue(FirstRunView.welcomes(setup: SetupState(hasKeys: false, destinations: [place]), keys: keys), "after a crash too")
        XCTAssertFalse(FirstRunView.welcomes(setup: SetupState(hasKeys: true, destinations: []), keys: keys))
        XCTAssertFalse(FirstRunView.welcomes(setup: nil, keys: keys))
    }

    /// What the app knows about the paper key after a library came back: the key that was typed proves it.
    func testThePaperKeyIsConfirmedByItsUse() {
        let keys = KeysSetupModel(defaults: UserDefaults(suiteName: "roll.tests.\(UUID().uuidString)")!)
        keys.keysWork(withPaperKey: true)
        XCTAssertEqual(keys.keysState, .confirmed)
        keys.keysWork(withPaperKey: false)
        XCTAssertEqual(keys.keysState, .none)
    }
}
