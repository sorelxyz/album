import Foundation
import RollCrypto
import RollEngine
import Synchronization
import XCTest
@testable import Roll

/// Touch ID or the login password, answered by the test.
final class StubOwner: OwnerChecking {
    private let answers: Mutex<[Result<Bool, any Error>]>
    private let asked = Mutex(0)

    init(_ answers: Result<Bool, any Error>...) { self.answers = Mutex(answers) }

    var timesAsked: Int { asked.withLock { $0 } }

    func isOwner(reason: String) async throws -> Bool {
        asked.withLock { $0 += 1 }
        return try answers.withLock { $0.count > 1 ? $0.removeFirst() : $0.first ?? .success(false) }.get()
    }
}

/// The owner says yes, but only after the user did something else.
struct LateOwner: OwnerChecking {
    let meanwhile: @MainActor @Sendable () async -> Void

    func isOwner(reason: String) async throws -> Bool {
        await meanwhile()
        return true
    }
}

/// The dialog stays until somebody takes it away.
final class WaitingOwner: OwnerChecking {
    private let asking = Mutex(false)
    var isAsking: Bool { asking.withLock { $0 } }

    func isOwner(reason: String) async throws -> Bool {
        asking.withLock { $0 = true }
        defer { asking.withLock { $0 = false } }
        for _ in 0..<1500 { try await Task.sleep(for: .milliseconds(2)) }
        return true
    }
}

/// "Keys" in the settings.
@MainActor
final class KeysModelTests: XCTestCase {
    private let paperKey = AgeIdentity.generate().bech32
    private let engine = StubEngine()

    private var changes: [String] { engine.state.withLock { $0.recovery.changes } }

    private func type(_ passphrase: String, in model: KeysModel) { (model.passphrase, model.again) = (passphrase, passphrase) }

    // MARK: Change passphrase

    func testTheOwnerChangesThePassphrase() async {
        let owner = StubOwner(.success(true))
        let model = KeysModel(engine: engine, owner: owner)
        await model.open(.passphrase)
        XCTAssertEqual(model.row, .passphrase)
        type("a new passphrase", in: model)
        await model.changePassphrase()
        XCTAssertEqual(changes, ["new passphrase"])
        XCTAssertTrue(model.passphraseChanged)
        XCTAssertEqual(model.passphrase + model.again, "", "it is not kept")
        XCTAssertEqual(owner.timesAsked, 1, "once for the form")
    }

    /// The page after a change says where the new passphrase is. It waits for the state from after the change.
    func testAChangeIsShownWhenTheEngineAnsweredAgain() async {
        for answers in [true, false] {
            let model = KeysModel(engine: engine, owner: StubOwner(.success(true)))
            var shownBefore: [Bool] = []
            model.askAgain = {
                shownBefore.append(model.passphraseChanged)
                return answers
            }
            await model.open(.passphrase)
            type("a new passphrase", in: model)
            await model.changePassphrase()
            XCTAssertEqual(shownBefore, [false])
            XCTAssertTrue(model.passphraseChanged)
            XCTAssertEqual(model.knowsTheChange, answers)
            // The user closed the page meanwhile.
            model.askAgain = {
                model.close()
                return answers
            }
            await model.open(.passphrase)
            type("a new passphrase", in: model)
            await model.changePassphrase()
            XCTAssertFalse(model.passphraseChanged)
            XCTAssertNil(model.row)
        }
    }

    /// The protecting rule: without Touch ID or the login password there is no form and no change.
    func testNobodyElseChangesThePassphrase() async {
        let model = KeysModel(engine: engine, owner: StubOwner(.success(false)))
        await model.open(.passphrase)
        XCTAssertNil(model.row)
        XCTAssertNil(model.passphraseProblem, "a cancel is no error")
        type("a new passphrase", in: model)
        await model.changePassphrase()
        XCTAssertEqual(changes, [])
    }

    func testAMacWithoutAPasswordSaysSo() async {
        let model = KeysModel(engine: engine, owner: StubOwner(.failure(OwnerCheck.Failure.noPassword)))
        await model.open(.passphrase)
        XCTAssertNil(model.row)
        XCTAssertEqual(
            model.passphraseProblem, "This Mac has no login password. Set one in System Settings, then change your passphrase.")
        XCTAssertEqual(changes, [])
    }

    /// The user left the page while macOS asked: a yes for a page that is gone opens nothing, and counts for nothing.
    func testALateYesOpensNothing() async {
        var model: KeysModel!
        var timesAsked = 0
        model = KeysModel(engine: engine, owner: LateOwner {
            timesAsked += 1
            if timesAsked == 1 { model.close() }
        })
        await model.open(.passphrase)
        XCTAssertNil(model.row)
        await model.open(.passphrase)
        XCTAssertEqual(model.row, .passphrase)
        XCTAssertEqual(timesAsked, 2)

        var other: KeysModel!
        other = KeysModel(engine: engine, owner: LateOwner { await other.open(.paperKey) })
        await other.open(.passphrase)
        XCTAssertEqual(other.row, .paperKey, "the row that the user opened last")
        XCTAssertEqual(changes, [])
    }

    /// The dialog of macOS belongs to the page: it goes when the page goes.
    func testTheQuestionEndsWithItsPage() async throws {
        let owner = WaitingOwner()
        let model = KeysModel(engine: engine, owner: owner)
        let open = Task { await model.open(.passphrase) }
        for _ in 0..<500 where !owner.isAsking { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(owner.isAsking)
        let closedAt = ContinuousClock.now
        model.close()
        await open.value
        XCTAssertLessThan(ContinuousClock.now - closedAt, .seconds(1), "it does not wait for an answer")
        XCTAssertFalse(owner.isAsking)
        XCTAssertNil(model.row)
        XCTAssertNil(model.passphraseProblem)
    }

    /// The form was left open: the check counts for five minutes.
    func testTheCheckOfTheOwnerEnds() async {
        var now = Date()
        let owner = StubOwner(.success(true), .success(false), .success(true))
        let model = KeysModel(engine: engine, owner: owner, now: { now })
        await model.open(.passphrase)
        type("a new passphrase", in: model)
        now += KeysModel.ownerCheckLasts + 1
        await model.changePassphrase()
        XCTAssertEqual(owner.timesAsked, 2)
        XCTAssertEqual(changes, [], "cancelled")
        XCTAssertEqual(model.passphrase, "a new passphrase")
        await model.changePassphrase()
        XCTAssertEqual(owner.timesAsked, 3)
        XCTAssertEqual(changes, ["new passphrase"])
    }

    func testARuleOfThePassphraseHoldsTheChange() async {
        let model = KeysModel(engine: engine, owner: StubOwner(.success(true)))
        await model.open(.passphrase)
        type("short", in: model)
        await model.changePassphrase()
        (model.passphrase, model.again) = ("a new passphrase", "another passphrase")
        await model.changePassphrase()
        XCTAssertEqual(changes, [])
    }

    func testAFailedChangeSaysWhy() async {
        engine.state.withLock { $0.recovery.changeFailure = EngineError.notActiveMac(name: "New MacBook") }
        let model = KeysModel(engine: engine, owner: StubOwner(.success(true)))
        await model.open(.passphrase)
        type("a new passphrase", in: model)
        await model.changePassphrase()
        XCTAssertFalse(model.passphraseChanged)
        XCTAssertTrue(model.passphraseProblem?.contains("New MacBook") == true)
    }

    // MARK: Paper key

    func testTheRightPaperKey() async {
        engine.state.withLock { $0.recovery.paperKeyIsRight = true }
        var worked = 0
        let model = KeysModel(engine: engine, owner: StubOwner()) { worked += 1 }
        await model.open(.paperKey)
        model.paperKey = paperKey
        await model.checkPaperKey()
        XCTAssertEqual(model.paperKeyIsRight, true)
        XCTAssertEqual(model.paperKey, "", "it is not kept")
        XCTAssertEqual(worked, 1)
    }

    /// The right key, and one backup place was silent: no tick, and the place is named.
    func testAPaperKeyThatAPlaceDidNotCheck() async {
        engine.state.withLock { $0.recovery.paperKeyFailure = EngineError.paperKeyNotChecked("Cloud copy 2 did not answer.") }
        let model = KeysModel(engine: engine, owner: StubOwner())
        await model.open(.paperKey)
        model.paperKey = paperKey
        await model.checkPaperKey()
        XCTAssertNil(model.paperKeyIsRight)
        XCTAssertEqual(
            model.paperKeyProblem, "This paper key belongs to your library, but the check is not complete. Cloud copy 2 did not answer. "
                + "Keep the paper, and check it again later.")
        XCTAssertEqual(model.paperKey, paperKey, "the user can try again at once")
        engine.state.withLock { ($0.recovery.paperKeyFailure, $0.recovery.paperKeyIsRight) = (nil, true) }
        await model.checkPaperKey()
        XCTAssertEqual(model.paperKeyIsRight, true)
        XCTAssertNil(model.paperKeyProblem)
    }

    /// The tick says where the key was tried: only the places of the engine's answer.
    func testTheRightPaperKeyNamesThePlaces() {
        XCTAssertEqual(
            KeysTexts.paperKeyIsRight(["Cloud copy 1", "Cloud copy 2"]),
            "This is the right paper key. It opens your backup in Cloud copy 1 and Cloud copy 2. Put it back in its safe place.")
        XCTAssertEqual(
            KeysTexts.paperKeyIsRight([]),
            "This is the right paper key. This library has no backup place, so Album could not try it in a backup. Put it back in its safe "
                + "place.")
        XCTAssertEqual(
            KeysTexts.paperKeyIsRight(nil), "This is the right paper key. Put it back in its safe place.", "a helper from before")
        XCTAssertEqual(KeysTexts.checkPaperKey, "Type the key from your paper. Album tries it in your backup places and forgets it.")
    }

    /// The tick is about the places that were asked. It goes when the user changes them, and an answer that comes after the change
    /// names none.
    func testTheTickGoesWithItsPlaces() async throws {
        engine.state.withLock { ($0.recovery.paperKeyIsRight, $0.recovery.paperKeyPlaces) = (true, ["Cloud copy 1"]) }
        let model = KeysModel(engine: engine, owner: StubOwner())
        await model.open(.paperKey)
        model.paperKey = paperKey
        await model.checkPaperKey()
        XCTAssertEqual(model.paperKeyCheck, PaperKeyCheck(isRight: true, places: ["Cloud copy 1"]))
        model.placesChanged()
        XCTAssertNil(model.paperKeyCheck)

        engine.state.withLock { $0.recovery.holdsPaperKey = true }
        model.paperKey = paperKey
        let check = Task { await model.checkPaperKey() }
        for _ in 0..<500 where !model.isChecking { try await Task.sleep(for: .milliseconds(2)) }
        model.placesChanged()
        engine.state.withLock { $0.recovery.holdsPaperKey = false }
        await check.value
        XCTAssertEqual(model.paperKeyCheck, PaperKeyCheck(isRight: true))

        // Another paper stays another paper.
        engine.state.withLock { $0.recovery.paperKeyIsRight = false }
        model.paperKey = paperKey
        await model.checkPaperKey()
        model.placesChanged()
        XCTAssertEqual(model.paperKeyIsRight, false)
        XCTAssertEqual(model.paperKeyProblem, KeysTexts.wrongPaperKey)
    }

    func testAnotherPaperKey() async {
        var worked = 0
        let model = KeysModel(engine: engine, owner: StubOwner()) { worked += 1 }
        await model.open(.paperKey)
        model.paperKey = paperKey
        await model.checkPaperKey()
        XCTAssertEqual(model.paperKeyIsRight, false)
        XCTAssertEqual(model.paperKeyProblem, KeysTexts.wrongPaperKey)
        model.paperKey = "my passphrase"
        await model.checkPaperKey()
        XCTAssertEqual(model.paperKeyProblem, KeysTexts.notAPaperKey)
        model.paperKey = String(paperKey.dropLast())
        await model.checkPaperKey()
        XCTAssertEqual(model.paperKeyProblem, "A paper key has 74 characters. This one has 73.")
        XCTAssertEqual(engine.state.withLock { $0.recovery.checked.count }, 1, "only a whole paper key goes to the engine")
        XCTAssertEqual(worked, 0)
    }

    // MARK: Test

    private func result(ok: Bool = true, daysAgo: Double = 0, kind: RecoveryKeyKind = .paperKey, found: [String: Int] = ["hot": 410, "cold": 410])
        -> RecoveryTestResult {
        RecoveryTestResult(
            ok: ok, date: Date(timeIntervalSinceNow: -daysAgo * 86_400), photosInCatalog: 410, photosFound: found, filesChecked: 6,
            keyKind: kind, problems: ok ? [] : ["Cloud copy 2 has 380 of 410 photos."])
    }

    func testATestChangesNothingAndForgetsTheKey() async {
        engine.state.withLock { $0.recovery.test = .success(result()) }
        let model = KeysModel(engine: engine, owner: StubOwner())
        await model.open(.test)
        model.typed.first = paperKey
        await model.testRecovery()
        XCTAssertEqual(model.newResult?.photosInCatalog, 410)
        XCTAssertEqual(model.typed, TypedKeys())
        XCTAssertEqual(engine.state.withLock { $0.recovery.tested }, [.paperKey(paperKey)])
        XCTAssertEqual(changes, [])
    }

    func testATestWithTheWrongKey() async {
        engine.state.withLock { $0.recovery.test = .failure(EngineError.passphraseDoesNotMatch) }
        let model = KeysModel(engine: engine, owner: StubOwner())
        await model.open(.test)
        model.typed.first = "not this one"
        await model.testRecovery()
        XCTAssertNil(model.newResult)
        XCTAssertFalse(model.isTesting)
        XCTAssertTrue(model.testProblem?.hasPrefix("This passphrase does not open this backup.") == true)
    }

    func testClosingForgetsWhatWasTyped() async {
        let model = KeysModel(engine: engine, owner: StubOwner(.success(true)))
        await model.open(.passphrase)
        type("a new passphrase", in: model)
        await model.open(.paperKey)
        XCTAssertEqual(model.passphrase + model.again, "")
        model.paperKey = paperKey
        await model.open(.test)
        XCTAssertEqual(model.paperKey, "")
        model.typed.first = paperKey
        model.close()
        XCTAssertEqual(model.typed, TypedKeys())
        XCTAssertNil(model.row)
    }

    // MARK: An old test

    private let places = [
        DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.net"), DestinationSettings(id: "cold", kind: .s3, bucket: "album"),
    ]

    private func state(_ test: RecoveryTestResult?, _ reason: RecoveryTestReason? = nil, passphraseSet: Date? = nil) -> KeysTexts.TestState {
        KeysTexts.state(KeysStatus(
            passphraseSetAt: passphraseSet, lastTest: test, testReason: reason, activeMac: .init(isThisMac: true, name: nil)))
    }

    /// The protecting rule: only a test that still says something looks good. When and why it does not is the rule of the
    /// engine, and "Space on this Mac" shows the same sentence.
    func testAnOldTestNeverLooksLikeANewOne() {
        XCTAssertEqual(state(nil), .never)
        XCTAssertEqual(state(nil, .neverTested), .never)
        XCTAssertEqual(state(result()), .worked)
        XCTAssertEqual(state(result(ok: false), .lastTestFailed), .failed)
        XCTAssertEqual(state(result(ok: false, found: [:]), .lastTestStopped), .failed)
        XCTAssertEqual(state(result(ok: false)), .failed, "from a helper that gives no reason")
        for reason in RecoveryTestReason.allCases where ![.lastTestFailed, .lastTestStopped].contains(reason) {
            XCTAssertEqual(state(result(), reason), .old(reason.message))
            XCTAssertEqual(state(result(found: ["hot": 410, "cold": 409]), reason), .old(reason.message), "before what it found then")
            XCTAssertTrue(state(result(), reason).warns)
        }
        XCTAssertFalse(state(result()).warns)
    }

    /// The page looks at no date and no place: two rules would say two things one day.
    func testThePageHasNoRuleOfItsOwn() {
        XCTAssertEqual(state(result(daysAgo: 400)), .worked)
        XCTAssertEqual(state(result(daysAgo: 20), passphraseSet: Date()), .worked)
        XCTAssertEqual(state(result(found: ["hot": 410])), .worked)
    }

    /// The engine says ok when one place has every photo. With an open problem that is never a plain "works".
    func testATestWithAnOpenProblemIsNoPlainSuccess() {
        var test = result(found: ["hot": 410, "cold": 409])
        test.problems = ["Cloud copy 2 has 409 of 410 photos."]
        XCTAssertEqual(state(test), .problem)
        XCTAssertTrue(state(test).warns)
        XCTAssertEqual(
            KeysTexts.result(test, places: places),
            "Your library can come back, but the backup has a problem. Tested with your paper key.", "the problem has a line of its own")
        XCTAssertTrue(KeysTexts.testLine(test).hasPrefix("Found a problem today"))
        var noted = result()
        noted.problems = ["Something else."]
        XCTAssertEqual(state(noted), .problem)
        XCTAssertEqual(state(result(found: ["hot": 410, "cold": 409])), .problem, "the numbers are enough")
    }

    func testTheWordsOfATest() {
        let now = Date()
        XCTAssertEqual(KeysTexts.testLine(nil), "Last tested: never")
        XCTAssertEqual(KeysTexts.testLine(result(), now: now), "Worked today, with your paper key")
        XCTAssertTrue(KeysTexts.testLine(result(ok: false, daysAgo: 40), now: now).hasPrefix("Did not work on "))
        XCTAssertFalse(KeysTexts.testLine(result(daysAgo: 40), now: now).contains("works"), "the past, not the present")
        XCTAssertEqual(
            KeysTexts.result(result(), places: places),
            "Recovery works. 410 of 410 photos found in both backup places. Tested with your paper key.")
        XCTAssertEqual(
            KeysTexts.result(result(found: ["hot": 410, "cold": 380]), places: places),
            "Your library can come back, but the backup has a problem. 410 of 410 photos found in Cloud copy 1. "
                + "380 of 410 photos found in Cloud copy 2. Tested with your paper key.")
        XCTAssertTrue(KeysTexts.result(result(ok: false), places: places).hasPrefix("Your library cannot come back completely yet."))
    }

    /// It opened the backup, and it is no proof: the copy for it goes away.
    func testATestWithTheOldPassphrase() {
        var test = result(kind: .passphrase)
        test.usedOldPassphrase = false
        XCTAssertEqual(state(test), .worked)
        XCTAssertTrue(KeysTexts.result(test, places: places).hasSuffix("Tested with your passphrase."))
        test.usedOldPassphrase = true
        XCTAssertFalse(KeysTexts.isClean(test))
        XCTAssertTrue(state(test).warns)
        XCTAssertEqual(
            KeysTexts.result(test, places: places),
            "This is your old passphrase. It stops working when its copy is removed. Test again with the new one.")
        XCTAssertNil(KeysTexts.nextStep(test, places: places, status: uploads(0)), "the text says it")
        // Right after a change it is the only passphrase that opens the backup: a test with the new one would fail now.
        XCTAssertEqual(
            KeysTexts.result(test, places: places, keys: waiting),
            "This is your old passphrase. It opens your backup until the new one is there. Test again with the new one after that.")
        test.ok = false
        test.problems = ["Cloud copy 2 did not answer."]
        XCTAssertEqual(
            KeysTexts.result(test, places: places),
            "Your library cannot come back completely yet. Tested with your old passphrase.")
        XCTAssertTrue(KeysTexts.testLine(test).hasSuffix("with your old passphrase"))
    }

    /// Album finishes open uploads, and its daily look sends a lost file again. That look does not find a damaged file whose size
    /// is right, and it does not run while the backup is paused.
    func testAFailedTestSaysWhatToDo() {
        XCTAssertNil(KeysTexts.nextStep(result(), places: places, status: uploads(3)), "nothing is wrong")
        let failed = result(ok: false)
        XCTAssertEqual(
            KeysTexts.nextStep(failed, places: places, status: uploads(3)),
            "Album is still backing up. Test again when the Backup page says that everything is backed up.")
        XCTAssertEqual(
            KeysTexts.nextStep(failed, places: places, status: uploads(3, paused: true)),
            "Your backup is paused. Choose “Go on” on the Backup page, and test again when everything is backed up.")
        XCTAssertEqual(
            KeysTexts.nextStep(result(ok: false, found: ["hot": 410]), places: places, status: uploads(3)),
            "Check the connection of Cloud copy 2, then test again.")
        func next(_ counts: [String: Int], _ problems: [String], _ status: EngineStatus?) -> String? {
            var test = result(ok: false, found: counts)
            test.problems = problems
            return KeysTexts.nextStep(test, places: places, status: status)
        }
        let all = ["hot": 410, "cold": 410], less = ["hot": 410, "cold": 380], lost = "Cloud copy 2 has 380 of 410 photos."
        let damaged = "P1055415.RW2 in Cloud copy 2 is damaged or missing."
        for status in [uploads(0), nil] {
            XCTAssertEqual(
                next(less, [lost], status),
                "Album looks at your backup each day. It sends a lost file again if this Mac or another backup place has it. Keep your "
                    + "photos on this Mac, and test again tomorrow.")
            XCTAssertEqual(
                next(all, [damaged], status),
                "Album looks at your backup each day, but this look does not find a damaged file. Keep your photos on this Mac, and "
                    + "delete nothing in the backup.")
            XCTAssertEqual(
                next(less, [lost, damaged], status),
                "Album looks at your backup each day. It sends a lost file again if this Mac or another backup place has it. This look does "
                    + "not find a damaged file. Keep your photos on this Mac, and delete nothing in the backup.")
            XCTAssertEqual(
                next(all, ["1 photo is on this Mac and not in the backup yet."], status),
                "Keep your photos on this Mac, delete nothing in the backup, and test again tomorrow.")
        }
        XCTAssertEqual(
            next(less, [lost], uploads(0, paused: true)),
            "Your backup is paused, so Album does not send a lost file again. Choose “Go on” on the Backup page, and test again tomorrow.")
        XCTAssertEqual(
            next(all, [damaged], uploads(0, paused: true)),
            "Album looks at your backup each day, but this look does not find a damaged file. Keep your photos on this Mac, and "
                + "delete nothing in the backup.")
        XCTAssertEqual(
            KeysTexts.nextStep(ended(.stopped, []), places: places, status: uploads(3, paused: true)),
            "Check your backup places, then test again.")
    }

    /// The daily look runs only on the Mac that uses the library. The other one does not say that it repairs anything.
    func testAMacThatOnlyShowsTheLibraryRepairsNothing() {
        func next(_ counts: [String: Int], _ problems: [String], _ status: EngineStatus?) -> String? {
            var test = result(ok: false, found: counts)
            test.problems = problems
            return KeysTexts.nextStep(test, places: places, status: status, isInactive: true)
        }
        let all = ["hot": 410, "cold": 410], less = ["hot": 410, "cold": 380], lost = "Cloud copy 2 has 380 of 410 photos."
        let damaged = "P1055415.RW2 in Cloud copy 2 is damaged or missing."
        for status in [uploads(0), uploads(0, paused: true), nil] {
            XCTAssertEqual(
                next(less, [lost], status),
                "Only the Mac that uses the library sends lost files again. Keep your photos on this Mac, and test again tomorrow.")
            XCTAssertEqual(
                next(less, [lost, damaged], status),
                "Only the Mac that uses the library sends lost files again, and it does not find a damaged file. Keep your photos on this "
                    + "Mac, and delete nothing in the backup.")
            XCTAssertEqual(
                next(all, [damaged], status), "Keep your photos on this Mac, and delete nothing in the backup.")
        }
        // Its own photos still go to the backup.
        XCTAssertEqual(
            next(less, [lost], uploads(3)), "Album is still backing up. Test again when the Backup page says that everything is backed up.")
    }

    // MARK: Each place alone

    private func gap(_ parts: [PlaceGap.Part], _ state: PlaceGap.State, _ problem: String) -> PlaceGap {
        PlaceGap(place: "cold", parts: parts, state: state, problem: problem)
    }

    private func found(_ gaps: PlaceGap..., kind: RecoveryKeyKind = .passphrase, problems: [String] = []) -> RecoveryTestResult {
        var test = result(ok: false, kind: kind)
        (test.gaps, test.problems) = (gaps, problems + gaps.map(\.problem))
        return test
    }

    private let noPassphrase = "Your passphrase does not open your backup in Cloud copy 2."
    private let noPaperKey = "Your paper key does not open your backup in Cloud copy 2."
    private let noData = "Cloud copy 2 has no library information and no saved copy of your library."

    /// The library came back in the test, so the page does not say that it cannot. What is wrong has its own line.
    func testAPlaceThatTheKeyDoesNotOpen() {
        let test = found(gap([.passphraseCopy], .stays, noPassphrase))
        XCTAssertEqual(state(test, .lastTestFailed), .failed)
        XCTAssertTrue(KeysTexts.testLine(test).hasPrefix("Found a problem today"), KeysTexts.testLine(test))
        XCTAssertEqual(
            KeysTexts.result(test, places: places),
            "Your library can come back, but not from each backup place alone. Tested with your passphrase.")
        XCTAssertEqual(KeysTexts.problems(test), [noPassphrase])
        // A photo is missing too: then it is not only that.
        let more = found(gap([.passphraseCopy], .stays, noPassphrase), problems: ["Cloud copy 2 has 380 of 410 photos."])
        XCTAssertEqual(KeysTexts.outcome(more, places: places), "Your library cannot come back completely yet.")
        XCTAssertTrue(KeysTexts.testLine(more).hasPrefix("Did not work today"))
    }

    /// Each step is one that ends the problem: a new passphrase goes to every place, "Check paper key" sends a new key file, and the
    /// daily look sends what was there before.
    func testWhatToDoAboutAPlace() {
        func next(_ test: RecoveryTestResult, _ status: EngineStatus?, isInactive: Bool = false) -> String? {
            KeysTexts.nextStep(test, places: places, status: status, isInactive: isInactive)
        }
        let passphrase = found(gap([.passphraseCopy], .stays, noPassphrase), gap([.libraryInformation, .catalogCopy], .lost, noData))
        let paperKey = found(gap([.paperKeyCopy], .stays, noPaperKey), kind: .paperKey)
        let lost = found(gap([.passphraseCopy], .lost, noPassphrase), gap([.libraryInformation, .catalogCopy], .lost, noData))
        for status in [uploads(0), uploads(3), uploads(0, paused: true), nil] {
            let first = status?.uploadsPaused == true ? "Your backup is paused. Choose “Go on” on the Backup page first. " : ""
            XCTAssertEqual(
                next(passphrase, status), first
                    + "Choose “Change” next to your passphrase and set a new one. It goes to every backup place. Then test again with the new one.")
            XCTAssertEqual(
                next(paperKey, status), first
                    + "Choose “Check” next to your paper key. Album then sends a new key file to Cloud copy 2. Test again after that.")
            for test in [passphrase, paperKey, lost] {
                XCTAssertEqual(
                    next(test, status, isInactive: true), "Only the Mac that uses the library can repair this. Keep your photos on this Mac.")
            }
        }
        XCTAssertEqual(
            next(lost, uploads(0)),
            "Album looks at your backup each day. It sends a lost file again if this Mac or another backup place has it. Keep your "
                + "photos on this Mac, and test again tomorrow.")
        XCTAssertEqual(
            next(lost, uploads(0, paused: true)),
            "Your backup is paused, so Album does not send a lost file again. Choose “Go on” on the Backup page, and test again tomorrow.")
        XCTAssertEqual(
            next(found(gap([.libraryInformation], .stays, "The library information in Cloud copy 2 is damaged.")), uploads(0)),
            "Album looks at your backup each day, but this look does not find a damaged file. Keep your photos on this Mac, and "
                + "delete nothing in the backup.")
    }

    /// The result stays on the page until the next test. A step that the user took is not asked for again.
    func testAStepThatIsDoneIsNotAskedForAgain() {
        let passphrase = found(gap([.passphraseCopy], .stays, noPassphrase))
        let paperKey = found(gap([.paperKeyCopy], .stays, noPaperKey), kind: .paperKey)
        func next(_ test: RecoveryTestResult, _ change: (inout KeysStatus) -> Void) -> String? {
            var keys = KeysStatus(
                passphraseSetAt: test.date - 60, paperKeyCheckedAt: test.date - 60, lastTest: test, activeMac: .init(isThisMac: true, name: nil))
            change(&keys)
            return KeysTexts.nextStep(test, places: places, status: uploads(0), keys: keys)
        }
        XCTAssertEqual(next(passphrase) { _ in }?.hasPrefix("Choose “Change” next to your passphrase"), true)
        XCTAssertEqual(
            next(passphrase) { $0.newPassphraseSince = passphrase.date + 60 },
            "Your new passphrase is not in your backup yet. Test again when it is there.")
        XCTAssertEqual(next(passphrase) { $0.passphraseSetAt = passphrase.date + 60 }, "Test again with your new passphrase.")
        XCTAssertEqual(next(paperKey) { _ in }?.hasPrefix("Choose “Check” next to your paper key"), true)
        XCTAssertEqual(next(paperKey) { $0.paperKeyCheckedAt = paperKey.date + 60 }, "Test again with your paper key.")
    }

    /// Right after an update, or after a new passphrase: that is no fault, so no word says so.
    func testATestThatIsTooEarly() {
        let waits = "Cloud copy 2 does not have the library information yet. This Mac still has to send it."
        let test = found(gap([.libraryInformation], .onItsWay, waits))
        XCTAssertTrue(KeysTexts.testLine(test).hasPrefix("Not complete today"), KeysTexts.testLine(test))
        XCTAssertEqual(KeysTexts.result(test, places: places), "Your backup is not complete yet. Tested with your passphrase.")
        XCTAssertEqual(KeysTexts.problems(test), [waits])
        func next(_ status: EngineStatus?) -> String? { KeysTexts.nextStep(test, places: places, status: status) }
        XCTAssertEqual(next(uploads(3)), "Album is still backing up. Test again when the Backup page says that everything is backed up.")
        for pending in [0, 3] {
            XCTAssertEqual(
                next(uploads(pending, paused: true)),
                "Your backup is paused. Choose “Go on” on the Backup page, and test again when everything is backed up.")
        }
        for status in [uploads(0), nil] {
            XCTAssertEqual(next(status), "Choose “Back up now” on the Backup page. Test again when everything is backed up.")
        }
        XCTAssertFalse(RecoveryTestReason.lastTestStopped.message.contains("problem"))
    }

    /// After a recovery with the paper key, a new place gets no copy that a passphrase opens.
    func testThePlacesWithoutAPassphraseAreNamed() {
        var keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
        XCTAssertNil(KeysTexts.needsNewPassphrase(keys))
        XCTAssertNil(KeysTexts.needsNewPassphrase(nil))
        keys.placesWithoutPassphrase = ["Cloud copy 2"]
        XCTAssertEqual(
            KeysTexts.needsNewPassphrase(keys),
            "Your passphrase does not open your backup in Cloud copy 2. Choose “Change” and set a new one. It goes to every backup place.")
        keys.placesWithoutPassphrase = ["Cloud copy 1", "Drive copy 2"]
        XCTAssertEqual(KeysTexts.needsNewPassphrase(keys)?.contains("in Cloud copy 1 and Drive copy 2."), true)
    }

    /// "Each of these two keys opens your whole backup" is a promise about every place.
    func testTheFirstSentencePromisesOnlyWhatIsTrue() {
        let promise = "Each of these two keys opens your whole backup."
        var keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
        keys.keysOpenEveryPlace = true
        XCTAssertTrue(KeysTexts.intro(keys).contains(promise))
        for answer in [false, nil] {
            keys.keysOpenEveryPlace = answer
            XCTAssertEqual(
                KeysTexts.intro(keys),
                "Your files are encrypted before they leave this Mac. You need one of these two keys to open your backup. If you lose both, "
                    + "nobody can open it.")
        }
        XCTAssertFalse(KeysTexts.intro(nil).contains(promise), "nobody knows it yet")
    }

    private func uploads(_ pending: Int, paused: Bool = false) -> EngineStatus {
        EngineStatus(
            health: pending > 0 ? .backingUp : .safe, pendingUploads: pending, lastSnapshotAt: nil, destinations: [], uploadsPaused: paused)
    }

    /// The network went away: the test looked at no photo, so it knows nothing about the library.
    func testATestThatStoppedGivesNoVerdict() {
        let stopped = "The test stopped before it was complete."
        let away = ended(.stopped, ["Cloud copy 1 did not answer."])
        XCTAssertEqual(state(away), .failed)
        XCTAssertEqual(KeysTexts.outcome(away, places: places), stopped)
        XCTAssertEqual(KeysTexts.result(away, places: places), stopped)
        XCTAssertEqual(KeysTexts.problems(away), ["Cloud copy 1 did not answer."])
        XCTAssertEqual(KeysTexts.testLine(away), "Stopped today, with your passphrase")
        XCTAssertEqual(KeysTexts.nextStep(away, places: places, status: nil), "Check your backup places, then test again.")
        XCTAssertEqual(KeysTexts.outcome(ended(.stopped, []), places: places), stopped)
        // It looked at the photos: that is a verdict.
        XCTAssertEqual(KeysTexts.outcome(result(ok: false), places: places), "Your library cannot come back completely yet.")
    }

    private func ended(_ ending: RecoveryTestResult.Ending, _ problems: [String]) -> RecoveryTestResult {
        RecoveryTestResult(
            ok: false, date: Date(), photosInCatalog: 0, photosFound: [:], filesChecked: 0, keyKind: .passphrase, problems: problems,
            ending: ending)
    }

    /// The test found out why it cannot work: that is no stop, and the user can do something.
    func testATestThatCannotWorkSaysWhy() {
        func texts(_ test: RecoveryTestResult, _ status: EngineStatus? = nil) -> [String?] {
            XCTAssertTrue(KeysTexts.testLine(test).hasPrefix("Did not work today"), KeysTexts.testLine(test))
            XCTAssertEqual(state(test), .failed)
            return [KeysTexts.outcome(test, places: places), KeysTexts.nextStep(test, places: places, status: status)]
        }
        let empty = ended(.nothingToRecover, ["This backup has no photos yet."])
        XCTAssertEqual(texts(empty), [
            "This key is right, but your backup has no photos.",
            "Test again when your photos are backed up. If they were there before, check the folder or the bucket of your backup places.",
        ])
        XCTAssertEqual(KeysTexts.problems(empty), [], "the first sentence says it")
        XCTAssertEqual(
            texts(empty, uploads(3))[1], "Album is still backing up. Test again when the Backup page says that everything is backed up.")
        XCTAssertEqual(texts(ended(.newerAlbum, ["Update Album first. A newer version made this backup."])), [
            "A newer version of Album made this backup.", "Update Album, then test again.",
        ])
        XCTAssertEqual(texts(ended(.diskFull, [])), [
            "This Mac has too little free space for the test.", "Free some space, then test again.",
        ])
        XCTAssertEqual(texts(ended(.failed, [])), [
            "Album could not finish the test.", "Check your backup places and restart Album, then test again.",
        ])
    }

    func testANewPassphraseSaysWhenItIsInTheBackup() {
        XCTAssertEqual(
            KeysTexts.passphraseChanged(waiting, now: now),
            "Your passphrase is changed. The new one is not in your backup yet. Until it is there, the passphrase from "
                + "15 December 2026 opens your backup. Keep both.")
        let isInBackup = KeysStatus(passphraseSetAt: now, activeMac: .init(isThisMac: true, name: nil), passphraseInBackup: true)
        XCTAssertEqual(
            KeysTexts.passphraseChanged(isInBackup), "Your passphrase is changed. It is in your backup, and works on a new Mac now.")
        XCTAssertEqual(
            KeysTexts.passphraseChanged(nil),
            "Your passphrase is changed. Until the new one is in your backup, keep the one from before and your paper key.",
            "the engine did not answer after the change")
        XCTAssertEqual(KeysTexts.passphraseSet(Date(), isInBackup: false), "Set today. Not in your backup yet.")
        XCTAssertEqual(KeysTexts.passphraseSet(Date(), isInBackup: true), "Set today")
        XCTAssertEqual(KeysTexts.passphraseSet(Date(), isInBackup: nil), "Set today")
    }

    func testAnOldPassphraseInALockedPlace() {
        XCTAssertEqual(
            KeysTexts.oldPassphrase(places),
            "The old passphrase still opens the copy in Cloud copy 2 until you remove it. Recently deleted offers that when its lock ends.")
        XCTAssertNil(KeysTexts.oldPassphrase([places[0]]))
    }

    /// 25 December 2026, 14:00, on the clock of this Mac.
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14))!
    private func ago(days: Int, minutes: Int = 0) -> Date {
        Calendar.current.date(byAdding: DateComponents(day: -days, minute: -minutes), to: now)!
    }

    /// A new passphrase was typed now. The one from 10 days ago is in the backup, and so is the copy for the paper key.
    private var waiting: KeysStatus {
        KeysStatus(
            passphraseSetAt: ago(days: 10), activeMac: .init(isThisMac: true, name: nil), passphraseInBackup: false, newPassphraseSince: now,
            oldPassphraseInBackup: true, paperKeyInBackup: true)
    }

    /// The row, its page after the change and the form of the test name the passphrase that really opens the backup. "The old one" can
    /// be another new one that never arrived.
    func testUntilTheNewPassphraseIsInTheBackupTheOneThatIsThereCounts() {
        func check(_ keys: KeysStatus, _ until: String, _ type: String, line: UInt = #line) {
            XCTAssertEqual(KeysTexts.passphrase(keys), "The new one is not in your backup yet", line: line)
            XCTAssertEqual(KeysTexts.passphraseNotes(keys, now: now), [until], line: line)
            XCTAssertEqual(
                KeysTexts.passphraseChanged(keys, now: now),
                "Your passphrase is changed. The new one is not in your backup yet. " + until, line: line)
            XCTAssertEqual(KeysTexts.whichPassphrase(keys, now: now), "Your new passphrase is not in your backup yet" + type, line: line)
        }
        var keys = waiting
        check(
            keys, "Until it is there, the passphrase from 15 December 2026 opens your backup. Keep both.",
            ". Type the passphrase from 15 December 2026, or your paper key.")
        keys.passphraseSetAt = ago(days: 3)
        check(
            keys, "Until it is there, the passphrase from Tuesday 22 December opens your backup. Keep both.",
            ". Type the passphrase from Tuesday 22 December, or your paper key.")
        // Both are from today: the day alone does not say which one.
        keys.passphraseSetAt = ago(days: 0, minutes: 90)
        check(
            keys, "Until it is there, the passphrase from today, 12:30, opens your backup. Keep both.",
            ". Type the passphrase from today, 12:30, or your paper key.")
        keys.passphraseSetAt = nil
        keys.paperKeyInBackup = false
        check(
            keys, "Until it is there, the last passphrase that was in your backup opens it. Keep both.",
            ". Type the last one that was there.")
    }

    /// The first passphrase was changed before it arrived: its date is known, and it opens nothing.
    func testNoPassphraseOpensTheBackupYet() {
        var keys = waiting
        keys.oldPassphraseInBackup = false
        XCTAssertEqual(
            KeysTexts.passphraseNotes(keys, now: now), ["Until it is there, no passphrase opens your backup. Your paper key does."])
        XCTAssertEqual(
            KeysTexts.whichPassphrase(keys, now: now),
            "Your new passphrase is not in your backup yet, and no other passphrase opens it. Type your paper key.")
        keys.paperKeyInBackup = false
        XCTAssertEqual(KeysTexts.passphraseNotes(keys, now: now), ["Until it is there, none of your keys opens your backup."])
        XCTAssertEqual(
            KeysTexts.whichPassphrase(keys, now: now), "None of your keys opens your backup yet. Test when your new passphrase is there.")
        // Nobody knows what the copies in the backup open.
        (keys.oldPassphraseInBackup, keys.paperKeyInBackup) = (nil, true)
        XCTAssertEqual(
            KeysTexts.passphraseNotes(keys, now: now), ["Until it is there, keep the passphrase from before and your paper key."])
        XCTAssertEqual(
            KeysTexts.whichPassphrase(keys, now: now),
            "Your new passphrase is not in your backup yet. Type the one from before, or your paper key.")
    }

    /// The first passphrase has no old one, also when it is not in the backup yet. A Mac that only shows the library says both: what
    /// opens the backup, and who can change it.
    func testTheNotesUnderThePassphrase() {
        var keys = waiting
        let onlyThere = "Only the Mac that uses the library can change the passphrase."
        XCTAssertEqual(KeysTexts.passphraseNotes(keys, isInactive: true, now: now), KeysTexts.passphraseNotes(keys, now: now) + [onlyThere])
        keys.newPassphraseSince = nil
        for keys in [keys, nil] {
            XCTAssertEqual(KeysTexts.passphraseNotes(keys), [KeysTexts.passphraseUse])
            XCTAssertEqual(KeysTexts.passphraseNotes(keys, isInactive: true), [onlyThere])
            XCTAssertNil(KeysTexts.whichPassphrase(keys))
        }
    }

    func testANewPassphraseThatIsNotInTheBackupYet() {
        let set = Date(timeIntervalSince1970: 1_700_000_000)
        var keys = KeysStatus(passphraseSetAt: set, activeMac: .init(isThisMac: true, name: nil))
        XCTAssertEqual(KeysTexts.passphrase(keys), KeysTexts.passphraseSet(set, isInBackup: nil))
        keys.newPassphraseSince = set.addingTimeInterval(60)
        XCTAssertEqual(KeysTexts.passphrase(keys), "The new one is not in your backup yet")
    }
}
