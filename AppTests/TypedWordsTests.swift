import RollCrypto
import RollEngine
import XCTest
@testable import Roll

/// Six words with capitals or two spaces open the backup too, wherever a typed key opens it. The exact text always goes first.
@MainActor
final class TypedWordsTests: XCTestCase {
    private let six = "abacus zoom abdomen acid acorn acre"
    private let typed = "Abacus zoom  abdomen acid acorn acre"
    private let engine = StubEngine()

    override func setUp() async throws {
        engine.state.withLock { state in
            state.recovery.found = .success(.sample())
            state.recovery.opensWith = six
            state.recovery.test = .success(RecoveryTestResult(
                ok: true, date: Date(), photosInCatalog: 1, photosFound: [:], filesChecked: 1, keyKind: .passphrase, problems: []))
        }
    }

    private var searched: [RecoveryKey] { engine.state.withLock { $0.recovery.searched } }

    private func open(_ text: String) async -> RecoveryFlow {
        let flow = RecoveryFlow(engine: engine, page: .unlock)
        flow.typed.first = text
        await flow.open()
        return flow
    }

    func testTheExactTextGoesFirst() async {
        let flow = await open(typed)
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(searched, [.passphrase(typed), .passphrase(six)])
        XCTAssertEqual(flow.openedWith, .passphrase)
    }

    /// Somebody's own passphrase can look like the six words with a capital: then the exact text is the right one.
    func testAnExactTextIsNotChanged() async {
        engine.state.withLock { $0.recovery.opensWith = typed }
        let flow = await open(typed)
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(searched, [.passphrase(typed)])
    }

    func testAWrongTextIsTriedOnce() async {
        let flow = await open("Correct Horse Battery")
        XCTAssertEqual(flow.page, .unlock)
        XCTAssertEqual(searched, [.passphrase("Correct Horse Battery")])
        XCTAssertEqual(flow.problem, RecoveryTexts.problem(EngineError.passphraseDoesNotMatch))
        XCTAssertEqual(flow.typed.first, "Correct Horse Battery", "the text stays, to correct it")
    }

    /// A passphrase from before the rule about such characters still opens its backup, exactly as it is.
    func testAnOldPassphraseWithUnusualCharactersOpensItsBackup() async {
        let old = "\u{201C}river\u{00A0}lamp\u{201D} \u{2013} 2019\u{2026}"
        XCTAssertNotNil(PassphraseRules.problem(old, old))
        engine.state.withLock { $0.recovery.opensWith = old }
        let flow = await open(old)
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(searched, [.passphrase(old)])

        let settings = KeysModel(engine: engine, owner: PreviewOwnerCheck())
        await settings.open(.test)
        settings.typed.first = old
        await settings.testRecovery()
        XCTAssertNil(settings.testProblem)
        XCTAssertEqual(engine.state.withLock { $0.recovery.tested }, [.passphrase(old)])
    }

    func testSixWordsOfAnotherBackupDoNotOpenThisOne() async {
        engine.state.withLock { $0.recovery.opensWith = "zoom zoom zoom zoom zoom zoom" }
        let flow = await open(typed)
        XCTAssertEqual(flow.page, .unlock)
        XCTAssertEqual(searched.count, 2)
        XCTAssertEqual(flow.problem, RecoveryTexts.problem(EngineError.passphraseDoesNotMatch))
    }

    /// Only "this passphrase does not open it" is a reason for another try.
    func testAnotherProblemIsNoReasonForASecondTry() async {
        engine.state.withLock { $0.recovery.opensWith = nil; $0.recovery.found = .failure(EngineError.backupCheckFailed("Cloud copy 1")) }
        let flow = await open(typed)
        XCTAssertEqual(searched, [.passphrase(typed)])
        XCTAssertEqual(flow.problem, "Album could not reach Cloud copy 1. Check the connection, then try again.")
    }

    func testBothKeysTogether() async {
        let paper = AgeIdentity.generate().bech32
        let flow = RecoveryFlow(engine: engine, page: .unlock)
        flow.typed.askForBoth()
        (flow.typed.first, flow.typed.second) = (typed, paper)
        await flow.open()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(searched, [.both(passphrase: typed, paperKey: paper), .both(passphrase: six, paperKey: paper)])
        XCTAssertEqual(flow.openedWith, .both)
    }

    func testTheTestInTheSettings() async {
        let model = KeysModel(engine: engine, owner: PreviewOwnerCheck())
        await model.open(.test)
        model.typed.first = typed
        await model.testRecovery()
        XCTAssertNil(model.testProblem)
        XCTAssertEqual(model.newResult?.ok, true)
        XCTAssertEqual(engine.state.withLock { $0.recovery.tested }, [.passphrase(typed), .passphrase(six)])
    }

    func testTheKeysOfABackupWithoutPhotos() async {
        let defaults = UserDefaults(suiteName: "roll.tests.\(UUID().uuidString)")!
        let model = RestoreKeysModel(defaults: defaults)
        (model.passphrase, model.recoveryKey) = (typed, AgeIdentity.generate().bech32)
        await model.restore(engine: engine)
        XCTAssertTrue(model.restored)
        XCTAssertNil(model.error)
        XCTAssertEqual(engine.state.withLock { $0.restored.map(\.0) }, [typed, six])
    }
}
