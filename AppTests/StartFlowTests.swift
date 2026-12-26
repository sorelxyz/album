import RollCrypto
import RollEngine
import XCTest
@testable import Roll

/// The way through the first run: which page follows, what holds it, and that nothing goes past an unconfirmed paper key.
@MainActor
final class StartFlowTests: XCTestCase {
    private typealias Step = StartFlow.Step

    private let engine = StubEngine()
    private let paper = AgeIdentity.generate()
    private var defaults: UserDefaults!
    private var suiteName = ""
    private let server = DestinationSettings(
        id: "hot", kind: .sftp, host: "nas.example.net", port: 22, username: "photos", path: "album",
        hostKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")

    override func setUp() async throws {
        suiteName = "roll.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        engine.state.withLock { [paper] in
            $0.setup = SetupState(hasKeys: false, destinations: [])
            $0.testResult.hostKeyFingerprint = "SHA256:a"
            $0.kit = RecoveryKit(
                recoveryIdentityBech32: paper.bech32, dailyRecipient: "age1daily", recoveryRecipient: paper.recipient.bech32)
        }
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suiteName) }

    private func flow(saved: DestinationSettings? = nil, hasKeys: Bool = false) -> StartFlow {
        engine.state.withLock { $0.setup = SetupState(hasKeys: hasKeys, destinations: saved.map { [$0] } ?? []) }
        return StartFlow(engine: engine, setup: SetupState(hasKeys: hasKeys, destinations: saved.map { [$0] } ?? []), keys: KeysSetupModel(defaults: defaults))
    }

    /// At the form of a saved place, as after "Test connection".
    private func atTheForm(_ saved: DestinationSettings? = nil) async -> StartFlow {
        let flow = flow(saved: saved ?? server)
        flow.go(to: .place)
        await flow.forward()
        XCTAssertNotNil(flow.choice)
        return flow
    }

    private func atThePassphrase() async -> StartFlow {
        let flow = await atTheForm()
        await flow.forward()
        XCTAssertEqual(flow.step, .passphrase)
        return flow
    }

    private func atThePaperKey() async -> StartFlow {
        let flow = await atThePassphrase()
        await flow.forward()
        XCTAssertEqual(flow.step, .paper)
        return flow
    }

    private func type(_ form: DestinationForm) {
        (form.host, form.username, form.secret) = ("nas.example.net", "photos", "pw")
    }

    private func wait(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<1_000 where !done() { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(done(), what)
    }

    // MARK: The way through

    func testFivePagesAboutTheAppThenThreeOfTheSetup() async {
        let flow = flow()
        XCTAssertEqual(flow.steps, [.library, .card, .search, .edit, .backup, .place, .passphrase, .paper])
        XCTAssertEqual(flow.steps.filter(\.isTour).count, 5)
        XCTAssertFalse(flow.canGoBack, "the first page has “I already have a library” there")
        for step in [Step.card, .search, .edit, .backup, .place] {
            XCTAssertTrue(flow.canContinue)
            await flow.forward()
            XCTAssertEqual(flow.step, step)
        }
        for step in [Step.backup, .edit, .search, .card, .library] {
            XCTAssertTrue(flow.canGoBack)
            flow.back()
            XCTAssertEqual(flow.step, step)
        }
        flow.back()
        XCTAssertEqual(flow.step, .library)
    }

    func testTheWholeWay() async throws {
        let flow = flow()
        flow.go(to: .place)
        XCTAssertFalse(flow.canContinue, "no card is chosen")
        flow.picked = .server
        await flow.forward()
        XCTAssertEqual(flow.choice, .server)
        XCTAssertEqual(flow.form.kind, .sftp)
        XCTAssertFalse(flow.canContinue, "no place is saved")
        type(flow.form)
        XCTAssertFalse(flow.canContinue)
        flow.form.test(engine: engine)
        try await wait("saved") { flow.canContinue }

        await flow.forward()
        XCTAssertEqual(flow.step, .passphrase)
        let words = flow.keys.words
        XCTAssertEqual(words.count, 6)
        await flow.forward()
        XCTAssertEqual(flow.step, .paper)
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [words.joined(separator: " ")])
        await flow.forward()
        XCTAssertTrue(flow.keys.asksForTheEnd)
        XCTAssertFalse(flow.canContinue)
        flow.keys.typedSuffix = String(paper.bech32.suffix(6))
        XCTAssertTrue(flow.canContinue)
        let outcome = await flow.forward()
        XCTAssertEqual(outcome, .finished)
        XCTAssertEqual(engine.state.withLock { $0.confirmed }, [paper.recipient.bech32])
    }

    /// The tiles, then Back and forward again: the words on the screen are still the ones that count.
    func testBackAndForwardKeepsTheWords() async {
        let flow = await atThePassphrase()
        flow.keys.replaceWord(at: 3)
        let words = flow.keys.words
        flow.back()
        XCTAssertEqual(flow.step, .place)
        XCTAssertNotNil(flow.choice, "the form of the place, not the cards")
        await flow.forward()
        XCTAssertEqual(flow.step, .passphrase)
        XCTAssertEqual(flow.keys.words, words)
        await flow.forward()
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [words.joined(separator: " ")])
    }

    func testAnOwnPassphraseThatIsTooShortHoldsThePage() async {
        let flow = await atThePassphrase()
        flow.keys.useOwn()
        flow.keys.own = "too short"
        XCTAssertFalse(flow.canContinue)
        await flow.forward()
        XCTAssertEqual(flow.step, .passphrase)
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [])
    }

    /// Return on the page before can come once too often. It must not make keys with words that nobody read.
    func testReturnDoesNotGoPastTheTiles() async {
        let flow = flow(saved: server)
        XCTAssertTrue(flow.takesReturn)
        flow.go(to: .place)
        XCTAssertTrue(flow.takesReturn)
        await flow.forward()
        XCTAssertTrue(flow.takesReturn)
        await flow.forward()
        XCTAssertEqual(flow.step, .passphrase)
        XCTAssertFalse(flow.takesReturn)
        XCTAssertTrue(flow.canContinue, "a click goes on")
        flow.keys.useOwn()
        XCTAssertTrue(flow.takesReturn, "the person typed it")
        flow.keys.useWords()
        await flow.forward()
        XCTAssertEqual(flow.step, .paper)
        XCTAssertTrue(flow.takesReturn)
    }

    func testAnOwnPassphraseIsForgottenWhenTheFirstRunCloses() async {
        let flow = await atThePassphrase()
        flow.keys.useOwn()
        flow.keys.own = "my old one, 2019"
        flow.leave()
        XCTAssertEqual(flow.keys.own, "")
    }

    /// With keys, only the place is missing: no pages about the app, and the end after the place.
    func testAMacWithKeysOnlyNeedsAPlace() async {
        let flow = flow(hasKeys: true)
        XCTAssertEqual(flow.steps, [.place])
        XCTAssertEqual(flow.step, .place)
        XCTAssertFalse(flow.canGoBack)
        let saved = StartFlow(
            engine: engine, setup: SetupState(hasKeys: true, destinations: [server]), keys: KeysSetupModel(defaults: defaults))
        await saved.forward()
        let outcome = await saved.forward()
        XCTAssertEqual(outcome, .finished)
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [], "the keys that are there stay")
        XCTAssertNil(defaults.object(forKey: SetupCheck.wordsShownKey))
    }

    // MARK: The place

    func testTheCardOpensTheFormOfItsKind() async {
        for (choice, kind) in [(PlaceChoice.drive, DestinationKind.local), (.storage, .s3), (.server, .sftp)] {
            let flow = flow()
            flow.go(to: .place)
            flow.picked = choice
            await flow.forward()
            XCTAssertEqual(flow.choice, choice)
            XCTAssertEqual(flow.form.kind, kind)
            flow.back()
            XCTAssertNil(flow.choice)
            XCTAssertEqual(flow.step, .place, "back to the cards first")
            XCTAssertEqual(flow.picked, choice)
        }
    }

    /// The place that is saved already is the chosen card, also when it is the second one.
    func testASavedPlaceIsChosen() {
        XCTAssertEqual(flow(saved: server).picked, .server)
        let bucket = DestinationSettings(id: "cold", kind: .s3, endpoint: "https://s3.example.net", region: "eu", bucket: "album", accessKeyID: "key")
        let second = flow(saved: bucket)
        XCTAssertEqual(second.picked, .storage)
        XCTAssertEqual(second.form.id, "cold")
        XCTAssertNil(flow().picked)
    }

    func testOnlyASavedPlaceThatWorksGoesOn() async throws {
        let flow = await atTheForm()
        XCTAssertTrue(flow.canContinue)
        flow.form.host = "other.example.net"
        XCTAssertFalse(flow.canContinue, "the form shows another place than the saved one")
        flow.form.host = "nas.example.net"
        XCTAssertTrue(flow.canContinue)
        flow.form.phase = .failed("There is no folder with this name.")
        XCTAssertFalse(flow.canContinue)
        flow.form.phase = .needsTrust(message: "", fingerprint: "SHA256:a", key: "ssh-ed25519 A", tested: server)
        XCTAssertFalse(flow.canContinue)
        flow.form.phase = .working
        XCTAssertFalse(flow.canContinue)
        await flow.forward()
        XCTAssertEqual(flow.step, .place)
    }

    /// No keys are made for a place that has the keys of a library: that library comes back.
    func testAPlaceWithALibraryBringsItBack() async {
        let flow = await atTheForm()
        engine.state.withLock {
            $0.existing = ExistingKeys(found: [KeyFileRef(destinationID: "hot", key: "keys/daily-identity-aaaaaaaa.age")], unreachable: [])
        }
        let outcome = await flow.forward()
        XCTAssertEqual(outcome, .bringBack)
        XCTAssertEqual(flow.step, .place)
        XCTAssertEqual(flow.keys.words, [], "no passphrase was shown")
    }

    /// Nobody knows what is in a place that does not answer, so no keys are made. But there is a way on: another place, the same
    /// one again, or later.
    func testAPlaceThatDoesNotAnswerIsNoDeadEnd() async throws {
        let flow = await atTheForm()
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: ["hot"]) }
        await flow.forward()
        XCTAssertEqual(flow.step, .place)
        XCTAssertEqual(flow.problem, "Album could not reach Cloud copy 1. Check the connection, then try again.")
        XCTAssertFalse(flow.isLooking)
        XCTAssertTrue(flow.canGoBack && flow.canSetUpLater && flow.canContinue)
        flow.back()
        XCTAssertNil(flow.problem)
        flow.picked = .storage
        await flow.forward()
        XCTAssertEqual(flow.form.kind, .s3)
        (flow.form.bucket, flow.form.accessKeyID, flow.form.secret) = ("album", "key", "secret")
        flow.form.test(engine: engine)
        try await wait("saved") { flow.canContinue }
        XCTAssertEqual(engine.state.withLock { $0.saved.last?.0.kind }, .s3, "it takes the place of the one that did not answer")
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: []) }
        await flow.forward()
        XCTAssertEqual(flow.step, .passphrase)
    }

    /// Two places are saved and the other one does not answer: its form opens, because only that one can be repaired.
    func testTheFormOfThePlaceThatDoesNotAnswerOpens() async throws {
        let bucket = DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.example.net", region: "r", bucket: "album", accessKeyID: "a")
        let setup = SetupState(hasKeys: false, destinations: [server, bucket])
        engine.state.withLock {
            $0.setup = setup
            $0.existing = ExistingKeys(found: [], unreachable: ["cold"])
        }
        let flow = StartFlow(engine: engine, setup: setup, keys: KeysSetupModel(defaults: defaults))
        flow.go(to: .place)
        await flow.forward()
        XCTAssertEqual(flow.form.id, "hot")
        await flow.forward()
        XCTAssertEqual(flow.problem, "Album could not reach Cloud copy 2. Check the connection, then try again.")
        XCTAssertEqual(flow.form.id, "cold")
        XCTAssertEqual(flow.choice, .storage)
        XCTAssertEqual(flow.form.bucket, "album")
        XCTAssertTrue(flow.canContinue)

        // It does not answer again: the page stays, with what is typed there.
        let form = flow.form
        await flow.forward()
        XCTAssertIdentical(flow.form, form)

        // Repaired, and now the first one does not answer.
        flow.form.bucket = "album-2"
        XCTAssertFalse(flow.canContinue)
        flow.form.test(engine: engine)
        try await wait("saved") { flow.canContinue }
        XCTAssertEqual(engine.state.withLock { $0.saved.map(\.0.id) }, ["cold"])
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: ["hot"]) }
        await flow.forward()
        XCTAssertEqual(flow.form.id, "hot")
        XCTAssertEqual(flow.choice, .server)
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: []) }
        await flow.forward()
        XCTAssertEqual(flow.step, .passphrase)
    }

    /// Each way to the passphrase looks in the place again: it can be another one now.
    func testThePlaceIsAskedEachTime() async {
        let flow = await atThePassphrase()
        flow.back()
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: ["hot"]) }
        await flow.forward()
        XCTAssertEqual(flow.step, .place)
        XCTAssertNotNil(flow.problem)
        flow.go(to: .passphrase)
        XCTAssertEqual(flow.step, .place, "a dot is no way around the question")
    }

    // MARK: The paper key

    /// The only copy is on the screen: no way out but its check.
    func testNothingLeavesAnUnconfirmedPaperKey() async {
        let flow = await atThePaperKey()
        XCTAssertFalse(flow.canGoBack)
        XCTAssertFalse(flow.canSetUpLater)
        for step in Step.allCases { flow.go(to: step) }
        flow.back()
        XCTAssertEqual(flow.step, .paper)
        XCTAssertTrue(flow.keys.holdsUnconfirmedKey)

        await flow.forward()
        XCTAssertTrue(flow.keys.asksForTheEnd)
        XCTAssertFalse(flow.canSetUpLater)
        flow.keys.typedSuffix = "WRONG1"
        XCTAssertFalse(flow.canContinue)
        let outcome = await flow.forward()
        XCTAssertEqual(outcome, .stays)
        XCTAssertEqual(engine.state.withLock { $0.confirmed }, [])
        flow.back()
        XCTAssertFalse(flow.keys.asksForTheEnd, "Escape shows the end of the key again")
        XCTAssertEqual(flow.step, .paper)
        XCTAssertTrue(flow.keys.holdsUnconfirmedKey)
    }

    func testAFailedConfirmationKeepsThePaperKey() async {
        let flow = await atThePaperKey()
        await flow.forward()
        engine.state.withLock { $0.confirmFailure = StubEngine.Unused() }
        flow.keys.typedSuffix = String(paper.bech32.suffix(6))
        let outcome = await flow.forward()
        XCTAssertEqual(outcome, .stays)
        XCTAssertEqual(flow.step, .paper)
        XCTAssertNotNil(flow.keys.error)
        XCTAssertTrue(flow.keys.holdsUnconfirmedKey)
    }

    /// The window opens again (the first run was closed by something else): the paper key is still in front.
    func testAnUnconfirmedPaperKeyIsTheFirstPage() async {
        let first = await atThePaperKey()
        let second = StartFlow(engine: engine, setup: SetupState(hasKeys: false, destinations: [server]), keys: first.keys)
        XCTAssertEqual(second.step, .paper)
        XCTAssertFalse(second.canSetUpLater)
    }

    /// While the engine makes the keys, the page stays: the text on it is the passphrase of these keys.
    func testThePageStaysWhileTheKeysAreMade() async throws {
        let flow = await atThePassphrase()
        engine.state.withLock { $0.holdsSetup = true }
        let creation = Task { await flow.forward() }
        try await wait("asked") { flow.keys.working }
        XCTAssertFalse(flow.canGoBack || flow.canSetUpLater || flow.canContinue)
        flow.back()
        flow.go(to: .library)
        XCTAssertEqual(flow.step, .passphrase)
        engine.state.withLock { $0.holdsSetup = false }
        _ = await creation.value
        XCTAssertEqual(flow.step, .paper)
    }

    // MARK: Copy

    /// ⌘C on the tiles: six words for one paste, and apps with a history of the clipboard leave them out.
    func testTheCopyIsMarkedAsSecret() {
        let board = NSPasteboard.withUniqueName()
        let general = ShareCenter.board
        ShareCenter.board = board
        defer { ShareCenter.board = general; board.releaseGlobally() }
        let model = KeysSetupModel(defaults: defaults)
        model.showWords()
        model.copyWords()
        XCTAssertEqual(board.string(forType: .string), model.words.joined(separator: " "))
        XCTAssertNotNil(board.data(forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")))
    }
}
