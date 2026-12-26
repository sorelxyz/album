import AppKit
import RollCrypto
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// A helper that gives no answer says nothing about this Mac. The app must not look like the app of a new Mac then, and nothing may
/// be on its way to the helper that it would do later: a place over a saved one, or new keys.
@MainActor
final class SilentHelperTests: XCTestCase {
    /// How a helper can be away: it holds the question, or the question ends with an error.
    private enum Silence: CaseIterable { case noAnswer, error }

    private let engine = StubEngine()
    private let server = DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.test", port: 22, username: "u", path: "album")
    private let bucket = DestinationSettings(
        id: "cold", kind: .s3, endpoint: "https://s3.example.test", region: "r", bucket: "b", accessKeyID: "a")
    private var live: SetupState { SetupState(hasKeys: true, destinations: [server, bucket]) }
    private let new = SetupState(hasKeys: false, destinations: [])
    private var app: AppEnvironment!
    private var suites: [String] = []

    override func setUp() async throws { app = makeApp() }

    override func tearDown() async throws {
        app.stop()
        answer(true)
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
    }

    private func makeApp() -> AppEnvironment {
        let app = AppEnvironment(engine: engine, mode: .helper)
        app.helperRecheckInterval = .milliseconds(20)
        return app
    }

    private func goAway(_ silence: Silence) {
        engine.state.withLock { $0.isSilent = silence == .noAnswer; $0.answers = silence == .noAnswer }
    }

    private func answer(_ answers: Bool, _ setup: SetupState? = nil) {
        engine.state.withLock { state in
            if let setup { state.setup = setup }
            (state.isSilent, state.answers) = (false, answers)
        }
    }

    /// The app looks at its answers many times in this time.
    private func pause() async throws { try await Task.sleep(for: .milliseconds(120)) }

    private func wait(_ what: String, line: UInt = #line, _ done: () -> Bool) async throws {
        for _ in 0..<1_000 where !done() { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(done(), what, line: line)
    }

    /// Every place in the app that looks like a new Mac now.
    private func newMac() -> Set<String> {
        var seen: Set<String> = []
        let facts = SettingsHealth.Facts(app)
        if SettingsHealth.make(facts).button != nil { seen.insert("sentence") }
        if SettingsPart.allCases.contains(where: { [.places, .keys].contains($0) && SettingsHealth.state(of: $0, facts)?.text == BackupTexts.notSetUp }) {
            seen.insert("rows")
        }
        if PlacesPage.free([.hot(), .cold()], in: app) != nil { seen.insert("cards") }
        if KeysPage(app) == .setup { seen.insert("tiles") }
        if BackupProblem.of(app)?.action != nil { seen.insert("backup page") }
        if app.opensFirstRun { seen.insert("first run") }
        return seen
    }

    // MARK: The five surfaces

    func testAHelperThatNeverAnswersIsNoNewMac() async throws {
        for silence in Silence.allCases {
            engine.state.withLock { $0.setup = live }
            goAway(silence)
            app = makeApp()
            app.start()
            // Also when somebody thinks that the helper answered already.
            for answered in [false, true] {
                app.helperAnswered = answered
                try await pause()
                XCTAssertEqual(newMac(), [], "\(silence)")
                XCTAssertNil(app.setup, "\(silence): nobody said it")
                XCTAssertEqual(SettingsHealth.make(.init(app)), SettingsHealth("Album is getting ready."), "\(silence)")
                XCTAssertEqual(app.setupWait, "Album is getting ready.", "\(silence)")
                XCTAssertEqual(app.backupWords.title, "Album is getting ready", "\(silence)")
                XCTAssertNil(BackupProblem.of(app), "\(silence)")
            }
            app.stop()
            answer(true)
        }
    }

    func testALateAnswerShowsWhatIsSetUp() async throws {
        goAway(.noAnswer)
        app.start()
        try await pause()
        XCTAssertEqual(newMac(), [])
        answer(true, live)
        try await wait("the setup") { app.setup == live }
        app.helperAnswered = true
        XCTAssertEqual(newMac().subtracting(["sentence"]), [])
        XCTAssertEqual(KeysPage(app), .keys)
        XCTAssertNil(app.setupWait)
        XCTAssertNotEqual(SettingsHealth.make(.init(app)).button?.action, .open(.places))
    }

    func testAnAnswerAfterAnErrorShowsWhatIsSetUp() async throws {
        goAway(.error)
        app.start()
        app.helperDidNotAnswer(HelperRepair.failureMessage)
        try await pause()
        XCTAssertEqual(newMac(), [])
        XCTAssertNil(app.setup)
        answer(true, live)
        try await wait("the end of the problem") { app.helperProblem == nil }
        XCTAssertEqual(app.setup, live)
        XCTAssertEqual(KeysPage(app), .keys)
        XCTAssertNil(app.setupWait)
        XCTAssertEqual(newMac().subtracting(["sentence"]), [])
    }

    /// A Mac that really is new gets every way to its setup, late or not.
    func testANewMacStillLooksLikeOne() async throws {
        goAway(.error)
        app.start()
        app.helperDidNotAnswer(HelperRepair.failureMessage)
        try await pause()
        answer(true, new)
        try await wait("the setup") { app.setup == new && app.helperProblem == nil }
        app.handleForTesting(.statusChanged(.init(
            health: .attention("Set up the encryption keys to start backups."), pendingUploads: 0, lastSnapshotAt: nil, destinations: [])))
        XCTAssertEqual(newMac(), ["sentence", "rows", "cards", "tiles", "backup page", "first run"])
        XCTAssertEqual(BackupProblem.of(app)?.action, .setUpKeys)
    }

    /// The last thing that the helper said stays. What changes it does not, because nobody would take it.
    func testTheLastSetupStaysWhileTheHelperIsAway() async throws {
        for silence in Silence.allCases {
            for known in [live, new] {
                answer(true, known)
                app = makeApp()
                app.start()
                try await wait("the setup") { app.setup == known }
                app.helperAnswered = true
                goAway(silence)
                // Another thing than what it said last: only a real answer may bring it.
                engine.state.withLock { $0.lastSetup = nil }
                app.refreshSetup()
                app.helperDidNotAnswer(HelperRepair.failureMessage)
                try await pause()
                XCTAssertEqual(app.setup, known, "\(silence)")
                XCTAssertEqual(newMac().subtracting(["rows"]), [], "\(silence)")
                XCTAssertEqual(KeysPage(app), known.hasKeys ? .keys : .waits, "\(silence)")
                XCTAssertNotNil(app.setupWait)
                app.stop()
                answer(true)
            }
        }
    }

    /// Login Items has the switch: the page says that, not that it takes a moment.
    func testTheApprovalIsWhatThePageWaitsFor() {
        app.helperNeedsApproval = true
        XCTAssertEqual(app.setupWait, "The backup has not started. Allow Album in Login Items first.")
        XCTAssertEqual(newMac(), [])
    }

    func testAnEngineThatDidNotStartIsNoNewMac() async throws {
        app = AppEnvironment(engine: UnavailableEngine(reason: "The disk is full."))
        app.start()
        try await wait("the reason") { app.status?.health == .attention("The disk is full.") }
        try await pause()
        XCTAssertNil(app.setup)
        XCTAssertEqual(newMac(), [])
        XCTAssertEqual(BackupProblem.of(app), BackupProblem(text: "The disk is full.", action: nil))
    }

    /// Something asks for the first run before the helper answered: its first page is about what is missing.
    func testTheWindowShowsNoFirstRunWithoutAnAnswer() async throws {
        goAway(.error)
        app.start()
        let controller = MainWindowController(environment: app)
        func pages() -> Int { controller.window?.contentView?.subviews.filter { $0 is StartHost }.count ?? 0 }
        app.showsFirstRun = true
        try await pause()
        XCTAssertEqual(pages(), 0)
        app.helperDidNotAnswer(HelperRepair.failureMessage)
        answer(true, new)
        try await wait("the first run") { pages() == 1 }
    }

    /// The library just came back, and the last answer of the engine is still the one from before.
    func testTheFirstRunStaysAwayAfterARecovery() async throws {
        answer(true, new)
        app.start()
        app.helperAnswered = true
        let controller = MainWindowController(environment: app)
        try await wait("the first run") { app.showsFirstRun }
        let keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
        app.recovery.take(RecoveryStatus(phase: .loading), keys: keys, hasKeys: false)
        app.recovery.take(RecoveryStatus(phase: .fillingIn(done: 1, total: 4)), keys: keys, hasKeys: true)
        app.recovery.endFlow()
        try await pause()
        XCTAssertFalse(app.showsFirstRun)
        XCTAssertTrue(app.opensFirstRun, "the old answer")
        withExtendedLifetime(controller) {}
    }

    // MARK: Nothing is sent

    private let noAnswer = "Album got no answer from its helper on this Mac. Try again in a moment."

    private func typed(readsOnly: Bool = false) -> DestinationForm {
        let form = DestinationForm.hot(readsOnly: readsOnly)
        (form.host, form.username, form.secret) = ("new.example.test", "u", "pw")
        return form
    }

    /// Every way of a form to the engine.
    private var ways: [(name: String, form: DestinationForm, go: @MainActor (DestinationForm) -> Void)] {
        let engine = engine
        let trusting = typed(), trustingReader = typed(readsOnly: true)
        for form in [trusting, trustingReader] {
            form.phase = .needsTrust(message: "", fingerprint: "SHA256:a", key: "ssh-ed25519 AAAA", tested: form.settings)
        }
        return [
            ("test", typed(), { $0.test(engine: engine) }),
            ("connect", typed(readsOnly: true), { $0.test(engine: engine) }),
            ("trust", trusting, { $0.trust(engine: engine) }),
            ("trust, reads only", trustingReader, { $0.trust(engine: engine) }),
            ("remove", .hot(server, readsOnly: true), { $0.remove(engine: engine) }),
        ]
    }

    /// The calls of the engine that change a place.
    private var sent: Int {
        engine.state.withLock { $0.savedAnyway.count + $0.recovery.connected.count + $0.recovery.removedPlaces.count }
    }

    func testNoPlaceIsSavedWithoutAnAnswer() async throws {
        for (name, form, go) in ways {
            goAway(.error)
            go(form)
            try await wait(name) { form.phase != .working }
            XCTAssertEqual(form.phase, .failed(noAnswer), name)
            XCTAssertEqual(sent, 0, name)
        }
        for (name, form, go) in ways {
            let before = sent
            goAway(.noAnswer)
            go(form)
            try await pause()
            XCTAssertEqual(form.phase, .working, name)
            XCTAssertEqual(sent, before, "\(name): the helper would do it later")
            answer(true, name == "remove" ? live : new)
            try await wait(name) { form.phase != .working }
            XCTAssertEqual(sent, before + 1, "\(name): the answer came late")
        }
    }

    /// "Change anyway" gives up originals: not on the word of nobody.
    func testChangeAnywayWaitsForAnAnswerToo() async throws {
        let form = DestinationForm.hot(server)
        engine.state.withLock { $0.setup = live; $0.saveFailure = EngineError.originalsOnlyThere(count: 12, place: "Cloud copy 1") }
        (form.host, form.secret) = ("new.example.test", "pw")
        form.test(engine: engine)
        try await wait("the question") { form.question != nil }
        goAway(.error)
        form.changeAnyway(engine: engine)
        try await wait("the end") { form.phase != .working }
        XCTAssertEqual(form.phase, .failed(noAnswer))
        XCTAssertEqual(engine.state.withLock { $0.savedAnyway }, [false])
    }

    /// The form is of a time before the app knew the place: it shows the place, and does not go over it.
    func testANewPlaceNeverGoesOverASavedOne() async throws {
        for readsOnly in [false, true] {
            engine.state.withLock { $0.setup = live }
            let form = typed(readsOnly: readsOnly)
            form.test(engine: engine)
            try await wait("the end") { form.phase != .working }
            XCTAssertEqual(sent, 0)
            XCTAssertEqual(form.phase, .failed("Cloud copy 1 is set up already. This is the saved place. Nothing changed."))
            XCTAssertTrue(form.isSaved)
            XCTAssertEqual(form.host, "nas.example.test")
            XCTAssertEqual(form.secret, "", "it was for another place")
            XCTAssertFalse(form.isChanged)
        }
    }

    private func keys() -> KeysSetupModel {
        let suite = "roll.tests.\(UUID().uuidString)"
        suites.append(suite)
        let model = KeysSetupModel(defaults: UserDefaults(suiteName: suite)!)
        model.showWords()
        return model
    }

    func testNoKeysAreMadeWithoutAnAnswer() async throws {
        engine.state.withLock {
            $0.kit = RecoveryKit(recoveryIdentityBech32: AgeIdentity.generate().bech32, dailyRecipient: "age1d", recoveryRecipient: "age1r")
        }
        let model = keys()
        let words = model.words
        goAway(.error)
        await model.createKeys(engine: engine)
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [])
        XCTAssertEqual(model.error, "The keys could not be created. \(noAnswer)")
        XCTAssertEqual(model.words, words)
        XCTAssertFalse(model.working)
        goAway(.noAnswer)
        model.create(engine: engine)
        try await pause()
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [])
        answer(true, SetupState(hasKeys: false, destinations: [server]))
        try await wait("the keys") { model.holdsUnconfirmedKey }
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [words.joined(separator: " ")])
    }

    /// The lost-key guard: a stand-in names no place, and that is not "no place has keys".
    func testTheGuardTakesNoStandIn() async {
        goAway(.error)
        let model = RestoreKeysModel()
        await model.check(engine: engine)
        XCTAssertEqual(model.state, .unreachable(noAnswer))
        XCTAssertFalse(model.allowsNewKeys)

        let flow = StartFlow(engine: engine, setup: SetupState(hasKeys: false, destinations: [bucket]), keys: keys())
        flow.go(to: .place)
        await flow.forward()
        await flow.forward()
        XCTAssertEqual(flow.step, .place)
        XCTAssertEqual(flow.problem, noAnswer)
        XCTAssertTrue(flow.canContinue, "the same button asks again")
        answer(true, SetupState(hasKeys: false, destinations: [bucket]))
        await flow.forward()
        XCTAssertEqual(flow.step, .passphrase)
    }
}
