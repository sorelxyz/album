import Foundation
import RollCore
import RollCrypto
import RollEngine
import XCTest
@testable import Roll

@MainActor
final class KeysSetupModelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() async throws {
        suiteName = "roll.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// A model in the recovery step with the preview engine's key (it ends in "EALKEY").
    private func modelInRecovery() async -> KeysSetupModel {
        let model = KeysSetupModel(defaults: defaults)
        model.showWords()
        await model.createKeys(engine: PreviewEngine())
        return model
    }

    /// The two keys have one name each: "passphrase" and "paper key".
    func testTheTextsSayPaperKey() {
        for text in [KeysSetupModel.leaveWarning, KeysSetupModel.pendingWarning, KeysSetupModel.unconfirmedWarning, RestoreKeysModel.uncheckedMessage] {
            XCTAssertTrue(text.contains("paper key"), text)
            XCTAssertFalse(text.contains("recovery key") || text.contains("daily key"), text)
        }
    }

    func testLeavingDuringRecoveryIsRefusedWithoutAcknowledgement() async {
        let model = await modelInRecovery()
        guard case .recovery = model.step else { return XCTFail("expected the recovery step, got \(model.step)") }
        XCTAssertTrue(model.holdsUnconfirmedKey)
        // The engine has keys now, but they are not set up until the confirmation.
        XCTAssertEqual(SetupCheck.keysState(defaults), .unconfirmed)
        XCTAssertTrue(SetupCheck.recoveryUnconfirmed(setup: Self.engineWithKeys, keysState: SetupCheck.keysState(defaults)))
        XCTAssertTrue(SetupCheck.keysMissing(
            setup: SetupState(hasKeys: false, destinations: []), keysState: SetupCheck.keysState(defaults)))

        XCTAssertFalse(model.leave(acknowledgingLoss: false))
        XCTAssertTrue(model.holdsUnconfirmedKey, "a refused leave keeps the key on screen")

        XCTAssertTrue(model.leave(acknowledgingLoss: true))
        XCTAssertEqual(model.step, .passphrase)
        XCTAssertFalse(model.holdsUnconfirmedKey)
        // After an acknowledged leave, the keys stay unconfirmed: a warning with the real engine.
        XCTAssertEqual(model.keysState, .unconfirmed)
        XCTAssertTrue(SetupCheck.recoveryUnconfirmed(setup: Self.engineWithKeys, keysState: SetupCheck.keysState(defaults)))
        XCTAssertTrue(SetupCheck.keysMissing(
            setup: SetupState(hasKeys: false, destinations: []), keysState: SetupCheck.keysState(defaults)))
    }

    func testOnlyTheLastSixCharactersMarkKeysAsSetUp() async {
        let model = await modelInRecovery()
        model.typedSuffix = "WRONG1"
        await model.confirmKeys(engine: PreviewEngine())
        XCTAssertTrue(model.holdsUnconfirmedKey)
        XCTAssertEqual(SetupCheck.keysState(defaults), .unconfirmed)

        model.typedSuffix = "ealkey"
        await model.confirmKeys(engine: PreviewEngine())
        XCTAssertEqual(model.step, .done)
        XCTAssertEqual(model.keysState, .confirmed)
        XCTAssertEqual(SetupCheck.keysState(defaults), .confirmed)
        XCTAssertTrue(model.leave(acknowledgingLoss: false), "nothing to lose after the confirmation")
        XCTAssertFalse(SetupCheck.keysMissing(setup: Self.engineWithKeys, keysState: SetupCheck.keysState(defaults)))
        // The engine's own answer still wins.
        XCTAssertTrue(SetupCheck.keysMissing(
            setup: SetupState(hasKeys: false, destinations: []), keysState: SetupCheck.keysState(defaults)))
    }

    /// The engine commits the keys only when the app confirms them, with the recipient of the kit shown.
    func testConfirmationCommitsThePendingKeysInTheEngine() async {
        let engine = StubEngine()
        let kit = RecoveryKit(
            recoveryIdentityBech32: "AGE-SECRET-KEY-1STUBKEYENDS123456", dailyRecipient: "age1daily",
            recoveryRecipient: "age1recovery")
        engine.state.withLock { $0.kit = kit }
        let model = KeysSetupModel(defaults: defaults)
        model.showWords()
        await model.createKeys(engine: engine)
        XCTAssertEqual(model.step, .recovery(kit))
        XCTAssertEqual(engine.state.withLock { $0.confirmed }, [], "nothing is committed before the check")

        // The engine fails: the key stays on screen with the error, and nothing counts as set up.
        engine.state.withLock { $0.confirmFailure = StubEngine.Unused() }
        model.typedSuffix = "123456"
        await model.confirmKeys(engine: engine)
        XCTAssertTrue(model.holdsUnconfirmedKey)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(SetupCheck.keysState(defaults), .unconfirmed)

        engine.state.withLock { $0.confirmFailure = nil }
        await model.confirmKeys(engine: engine)
        XCTAssertEqual(model.step, .done)
        XCTAssertNil(model.error)
        XCTAssertEqual(SetupCheck.keysState(defaults), .confirmed)
        XCTAssertEqual(engine.state.withLock { $0.confirmed }, ["age1recovery", "age1recovery"])
    }

    func testPendingKeysAskForNewKeys() {
        XCTAssertTrue(SetupCheck.keysPending(SetupState(hasKeys: false, destinations: [], keysPending: true)))
        XCTAssertFalse(SetupCheck.keysPending(SetupState(hasKeys: false, destinations: [])))
        XCTAssertFalse(SetupCheck.keysPending(SetupState(hasKeys: true, destinations: [], keysPending: true)))
        XCTAssertFalse(SetupCheck.keysPending(nil))
        // Pending keys are missing keys: the first run asks for keys.
        XCTAssertTrue(SetupCheck.keysMissing(
            setup: SetupState(hasKeys: false, destinations: [], keysPending: true), keysState: .unconfirmed))
    }

    // MARK: The text on the screen is the text that the engine gets

    private let recovery = AgeIdentity.generate()

    private func keyEngine() -> StubEngine {
        let engine = StubEngine()
        engine.state.withLock { [recovery] in
            $0.kit = RecoveryKit(
                recoveryIdentityBech32: recovery.bech32, dailyRecipient: "age1daily", recoveryRecipient: recovery.recipient.bech32)
        }
        return engine
    }

    /// What the page shows: the tiles, or the field.
    private func shown(_ model: KeysSetupModel) -> String { model.usesOwn ? model.own : model.words.joined(separator: " ") }

    /// Makes the keys, and opens the key file with the text that was on the screen. Another text does not open it.
    private func assertTheShownTextOpensTheKeyFile(_ model: KeysSetupModel, line: UInt = #line) async throws {
        let engine = keyEngine(), text = shown(model)
        XCTAssertGreaterThanOrEqual(text.count, 12, line: line)
        await model.createKeys(engine: engine)
        XCTAssertTrue(model.holdsUnconfirmedKey, line: line)
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [text], line: line)
        let file = try XCTUnwrap(engine.state.withLock { $0.keyFile }, line: line)
        let typedLater = text.precomposedStringWithCanonicalMapping
        XCTAssertEqual(try Age.decrypt(file, passphrase: typedLater), Data("the daily key".utf8), line: line)
        XCTAssertThrowsError(try Age.decrypt(file, passphrase: typedLater + " "), line: line)
    }

    func testTheWordsThatAreShownAreUsedAfterSomeClicks() async throws {
        let model = KeysSetupModel(defaults: defaults)
        model.showWords()
        let first = model.words
        for index in [1, 4, 1, 5, 0] {
            let before = model.words
            model.replaceWord(at: index)
            XCTAssertFalse(before.contains(model.words[index]), "a word that is none of the six")
            XCTAssertEqual(Set(model.words).count, 6)
        }
        XCTAssertEqual([model.words[2], model.words[3]], [first[2], first[3]], "only the clicked ones change")
        try await assertTheShownTextOpensTheKeyFile(model)
    }

    func testAnOwnPassphraseIsUsedAfterOwnRandomOwn() async throws {
        let model = KeysSetupModel(defaults: defaults)
        model.showWords()
        let words = model.words
        model.useOwn()
        model.own = "my old one, 2019"
        model.useWords()
        XCTAssertEqual(model.passphrase, words.joined(separator: " "), "the same six words as before")
        model.useOwn()
        XCTAssertEqual(model.passphrase, model.own)
        // An é that is typed as e and an accent.
        model.own = "Caf\u{0065}\u{0301} on the corner"
        try await assertTheShownTextOpensTheKeyFile(model)
    }

    func testTheWordsAreUsedAfterAnOwnOneWasTyped() async throws {
        let model = KeysSetupModel(defaults: defaults)
        model.showWords()
        model.useOwn()
        model.own = "my old one, 2019"
        model.useWords()
        try await assertTheShownTextOpensTheKeyFile(model)
    }

    /// The page opens again: the person has maybe written the words down.
    func testTheWordsStayWhenThePageOpensAgain() {
        let model = KeysSetupModel(defaults: defaults)
        model.showWords()
        let words = model.words
        model.showWords()
        XCTAssertEqual(model.words, words)
    }

    /// While the engine works with the text, a click cannot put another one on the screen.
    func testNothingChangesWhileTheKeysAreMade() async throws {
        let engine = keyEngine(), model = KeysSetupModel(defaults: defaults)
        model.showWords()
        let text = shown(model)
        engine.state.withLock { $0.holdsSetup = true }
        let creation = Task { await model.createKeys(engine: engine) }
        for _ in 0..<500 where engine.state.withLock({ $0.passphrases.isEmpty }) { try await Task.sleep(for: .milliseconds(2)) }
        model.replaceWord(at: 0)
        model.useOwn()
        model.own = "another passphrase"
        XCTAssertEqual(shown(model), text)
        await model.createKeys(engine: engine)
        engine.state.withLock { $0.holdsSetup = false }
        await creation.value
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [text], "asked once, with the text on the screen")
        XCTAssertTrue(model.holdsUnconfirmedKey)
    }

    /// The keys were not made: the same text stays on the screen for the next try.
    func testAFailedCreationKeepsTheText() async {
        let engine = StubEngine(), model = KeysSetupModel(defaults: defaults)
        model.showWords()
        let words = model.words
        await model.createKeys(engine: engine)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.words, words)
        XCTAssertFalse(model.holdsUnconfirmedKey)
        XCTAssertEqual(SetupCheck.keysState(defaults), .none)
    }

    func testThePassphraseIsForgottenWhenTheKeysAreMade() async {
        let model = KeysSetupModel(defaults: defaults)
        model.useOwn()
        model.own = "my old one, 2019"
        await model.createKeys(engine: keyEngine())
        XCTAssertEqual([model.own, model.passphrase], ["", ""])
        XCTAssertEqual(model.words, [])
        // Nothing of it is in the settings of the app.
        let saved = defaults.dictionaryRepresentation().values.map { String(describing: $0) }.joined()
        XCTAssertFalse(saved.contains("my old one") || saved.contains(recovery.bech32))
        // After a leave the next keys get new words.
        XCTAssertTrue(model.leave(acknowledgingLoss: true))
        XCTAssertEqual(model.words.count, 6)
    }

    // MARK: An own passphrase

    func testTheRulesOfAnOwnPassphrase() async {
        let engine = keyEngine(), model = KeysSetupModel(defaults: defaults)
        model.useOwn()
        for (text, problem, missing) in [
            ("", .tooShort, 12), ("hello world", .tooShort, 1), ("hello worlds", nil, 0),
            // Nobody sees these, so nobody types them again.
            (" hello world", .hiddenSpace, 0), ("hello world ", .hiddenSpace, 0), ("hello worlds\n", .hiddenSpace, 0),
            ("             ", .hiddenSpace, 0),
            // The field of the recovery would take it for the other key.
            ("age-secret-key-1 is my passphrase", .looksLikePaperKey, 0),
        ] as [(String, PassphraseRules.Problem?, Int)] {
            model.own = text
            XCTAssertEqual(model.problem, problem, text)
            XCTAssertEqual(PassphraseRules.missing(text), missing, text)
            guard problem != nil else { continue }
            await model.createKeys(engine: engine)
        }
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [], "a passphrase with a problem makes no keys")
    }

    /// These look like a normal space, quote or hyphen, or like nothing. On another keyboard nobody types them again. The text is
    /// checked when it is used, so it does not matter how it came into the field.
    func testCharactersThatLookLikeOthersMakeNoKeys() async {
        let engine = keyEngine(), model = KeysSetupModel(defaults: defaults)
        model.useOwn()
        for scalar in [
            0x00A0, 0x2003, 0x2009, 0x202F, 0x3000, 0x2028, 0x0A, 0x09, // spaces and line breaks
            0x07, 0x7F, 0x200B, 0xFEFF, 0x00AD, // control characters, and format characters that nobody sees
            0x2018, 0x2019, 0x201A, 0x201C, 0x201D, 0x201E, // curly quotes
            0x2011, 0x2013, 0x2014, 0x2026, // dashes and the ellipsis
        ] as [UInt32] {
            let name = "U+" + String(scalar, radix: 16, uppercase: true)
            model.own = "river lamp\(Character(Unicode.Scalar(scalar)!))2019"
            XCTAssertEqual(model.problem, .unusualCharacter, name)
            await model.createKeys(engine: engine)
            XCTAssertFalse(model.holdsUnconfirmedKey, name)
            // The new passphrase in the settings is typed twice, in a field of dots.
            XCTAssertEqual(PassphraseRules.problem(model.own, model.own), .unusualCharacter, name)
        }
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [])
        // It says so before the text is long enough.
        model.own = "l\u{2019}été"
        XCTAssertEqual(model.problem, .unusualCharacter)
        for text in ["it's a \"river\" - lamp...", "l'été à la mer 2019", "река и лампа 2019", "川とランプの写真を撮った日です"] {
            model.own = text
            XCTAssertNil(model.problem, text)
        }
    }

    /// macOS would make other characters of a quote or of two hyphens. In a field of dots it does not, so the passphrase would not
    /// open anything there.
    func testTheFieldTakesTheTextAsItIsTyped() {
        let editor = NSTextView()
        editor.isAutomaticQuoteSubstitutionEnabled = true
        editor.isAutomaticDashSubstitutionEnabled = true
        editor.isAutomaticTextReplacementEnabled = true
        editor.isAutomaticSpellingCorrectionEnabled = true
        ExactTyping.apply(to: editor)
        XCTAssertFalse(
            editor.isAutomaticQuoteSubstitutionEnabled || editor.isAutomaticDashSubstitutionEnabled
                || editor.isAutomaticTextReplacementEnabled || editor.isAutomaticSpellingCorrectionEnabled)
    }

    /// The paper key can be copied while it is whole on the screen, and it is marked as a secret too.
    func testThePaperKeyIsCopiedAsASecret() async {
        let board = NSPasteboard.withUniqueName(), general = ShareCenter.board
        ShareCenter.board = board
        defer { ShareCenter.board = general; board.releaseGlobally() }
        let model = KeysSetupModel(defaults: defaults)
        model.showWords()
        await model.createKeys(engine: keyEngine())
        model.askForTheEnd()
        model.copyPaperKey()
        XCTAssertNil(board.string(forType: .string), "not while its end is asked for")
        model.showTheEnd()
        model.copyPaperKey()
        XCTAssertEqual(board.string(forType: .string), recovery.bech32)
        XCTAssertNotNil(board.data(forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")))
    }

    func testNothingOfTheKeysIsInADump() async {
        let model = KeysSetupModel(defaults: defaults)
        model.useOwn()
        model.own = "my old one, 2019"
        var text = ""
        dump(model, to: &text)
        XCTAssertFalse(text.contains("my old one"))
        await model.createKeys(engine: keyEngine())
        dump(model, to: &text)
        XCTAssertFalse(text.contains(recovery.bech32))
    }

    // MARK: Words from before

    private var wordsWereShown: Bool { defaults.bool(forKey: SetupCheck.wordsShownKey) }

    /// The app ended before the keys were confirmed, and the paper has the words from before.
    func testNewWordsAfterARestartSayThatTheyAreNew() async {
        let first = KeysSetupModel(defaults: defaults)
        XCTAssertFalse(wordsWereShown)
        first.showWords()
        XCTAssertTrue(wordsWereShown)
        XCTAssertEqual(first.advice, KeysSetupModel.writeDown)
        first.showWords()
        XCTAssertEqual(first.advice, KeysSetupModel.writeDown, "these are the words from before")
        // Only that there were words.
        let saved = defaults.dictionaryRepresentation().values.map { String(describing: $0) }.joined()
        for word in first.words where word.count > 5 { XCTAssertFalse(saved.contains(word)) }

        let second = KeysSetupModel(defaults: defaults)
        second.showWords()
        XCTAssertNotEqual(second.words, first.words)
        XCTAssertEqual(
            second.advice, "These words are new. The ones you wrote down before no longer count. Write these down now.")
        second.replaceWord(at: 2)
        second.showWords()
        XCTAssertEqual(second.advice, KeysSetupModel.newWordsAdvice)
        second.useOwn()
        XCTAssertEqual(second.advice, "Album does not keep it. Write it down now.", "an own passphrase is no new one")
        second.useWords()
        XCTAssertEqual(second.advice, KeysSetupModel.newWordsAdvice)
    }

    /// The person left the paper key: the next words are other ones, in the same run of the app too.
    func testNewWordsAfterALostPaperKeySayThatTheyAreNew() async {
        let model = await modelInRecovery()
        XCTAssertTrue(wordsWereShown, "the keys are not confirmed")
        XCTAssertTrue(model.leave(acknowledgingLoss: true))
        XCTAssertEqual(model.advice, KeysSetupModel.newWordsAdvice)
        XCTAssertTrue(KeysSetupModel.pendingWarning.contains("passphrase"), "it speaks of both keys")
    }

    func testConfirmedKeysForgetThatWordsWereShown() async {
        let model = await modelInRecovery()
        model.typedSuffix = "ealkey"
        await model.confirmKeys(engine: PreviewEngine())
        XCTAssertEqual(model.step, .done)
        XCTAssertFalse(wordsWereShown)
        // Whatever shows the tiles later: there are confirmed keys.
        for state in [model, KeysSetupModel(defaults: defaults)] {
            state.showWords()
            XCTAssertFalse(wordsWereShown)
            XCTAssertEqual(state.advice, KeysSetupModel.writeDown)
        }
    }

    /// A library that came back has its keys, with either key of it.
    func testKeysFromTheBackupForgetThatWordsWereShown() {
        for withPaperKey in [true, false] {
            defaults.removeObject(forKey: SetupCheck.keysStateKey)
            let model = KeysSetupModel(defaults: defaults)
            model.showWords()
            XCTAssertTrue(wordsWereShown)
            model.keysWork(withPaperKey: withPaperKey)
            XCTAssertFalse(wordsWereShown)
        }
    }

    // MARK: What the page keeps

    /// The page closes: nobody reads the own passphrase there later. The words stay, they are on paper maybe.
    func testAnOwnPassphraseIsForgottenWhenThePageCloses() {
        let model = KeysSetupModel(defaults: defaults)
        model.showWords()
        let words = model.words
        model.useOwn()
        model.own = "my old one, 2019"
        model.forgetOwn()
        XCTAssertEqual(model.own, "")
        XCTAssertEqual(model.words, words)
    }

    // MARK: No word list

    /// The file of the words is missing. The person can still choose a passphrase, and no link goes to words that are not there.
    func testWithoutTheListThePersonChoosesAPassphrase() async {
        let engine = keyEngine(), model = KeysSetupModel(defaults: defaults, newWords: { [] })
        model.showWords()
        XCTAssertTrue(model.usesOwn)
        XCTAssertFalse(wordsWereShown)
        model.useWords()
        XCTAssertTrue(model.usesOwn, "there is nothing to go back to")
        XCTAssertFalse(StartHead.ofWords(model).line.contains { if case .link = $0 { true } else { false } })
        model.own = "my old one, 2019"
        await model.createKeys(engine: engine)
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, ["my old one, 2019"])
    }

    func testWithoutWordsNoKeysAreMade() async {
        let engine = keyEngine(), model = KeysSetupModel(defaults: defaults)
        XCTAssertNotNil(model.problem)
        await model.createKeys(engine: engine)
        XCTAssertEqual(engine.state.withLock { $0.passphrases }, [])
    }

    // MARK: The paper key

    /// The groups are the key: nothing is left out, and the last one is what the check asks for.
    func testTheGroupsOfThePaperKeyAreTheWholeKey() {
        let key = recovery.bech32, groups = PaperKeyGroups(key)
        XCTAssertEqual(groups.start, "AGE-SECRET-KEY-1")
        XCTAssertEqual(groups.start + groups.lines.joined().joined(), key)
        XCTAssertEqual(groups.lines.map { $0.map(\.count) }, [[6, 6, 6, 6, 6], [6, 6, 6, 4, 6]])
        XCTAssertTrue(RecoveryConfirmation.matches(typed: groups.last, key: key))
        // The text of the print is the same key.
        let kit = RecoveryKit(recoveryIdentityBech32: key, dailyRecipient: "age1daily", recoveryRecipient: "age1recovery")
        XCTAssertTrue(RecoveryKeyText.sheet(kit: kit, created: Date()).text.contains(key))
        // A text of another length is whole too.
        for text in ["AGE-SECRET-KEY-1PREVIEWONLYNOTAREALKEY", "NOKEYATALL", "AGE-SECRET-KEY-1ABC", ""] {
            let groups = PaperKeyGroups(text)
            XCTAssertEqual(groups.start + groups.lines.joined().joined(), text)
        }
    }

    /// "It's on paper" hides the last six and asks for them. The key can be shown again until they are right.
    func testTheCheckHidesTheEndAndShowsItAgain() async {
        let engine = keyEngine(), model = KeysSetupModel(defaults: defaults)
        model.askForTheEnd()
        XCTAssertFalse(model.asksForTheEnd, "there is no key yet")
        model.showWords()
        await model.createKeys(engine: engine)
        XCTAssertFalse(model.asksForTheEnd)
        model.askForTheEnd()
        XCTAssertTrue(model.asksForTheEnd)
        model.typedSuffix = "ABC"
        model.showTheEnd()
        XCTAssertFalse(model.asksForTheEnd)
        XCTAssertEqual(model.typedSuffix, "")
        XCTAssertTrue(model.holdsUnconfirmedKey)
        XCTAssertEqual(engine.state.withLock { $0.confirmed }, [])

        model.askForTheEnd()
        model.typedSuffix = String(recovery.bech32.suffix(6)).lowercased()
        await model.confirmKeys(engine: engine)
        XCTAssertEqual(model.step, .done)
        XCTAssertEqual(engine.state.withLock { $0.confirmed }, [recovery.recipient.bech32], "the key that was on the screen")
        XCTAssertFalse(model.asksForTheEnd)
        XCTAssertEqual(model.typedSuffix, "")
    }

    func testDevSwitchesNeedThePreviewEngineOrDevData() {
        XCTAssertTrue(DevLaunchOptions.allows(PreviewEngine()))
        XCTAssertFalse(DevLaunchOptions.allows(StubEngine()))
        DevLaunchOptions.configure(engine: StubEngine())
        XCTAssertFalse(DevLaunchOptions.isEnabled)
        XCTAssertNil(DevLaunchOptions.firstRunStep)
        XCTAssertFalse(DevLaunchOptions.importStartsWithAll)
        // A real engine on ROLL_APP_SUPPORT data (Debug only, like these tests).
        XCTAssertTrue(DevLaunchOptions.allows(StubEngine(), devData: true))
        DevLaunchOptions.configure(engine: StubEngine())
    }

    /// The engine made keys (whatever this app knows about the recovery key).
    static let engineWithKeys = SetupState(hasKeys: true, destinations: [])
}
