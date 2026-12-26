import Foundation
import RollEngine
import XCTest
@testable import Roll

@MainActor
final class RestoreKeysTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() async throws {
        suiteName = "roll.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testStartsInTheCheckingState() {
        let model = RestoreKeysModel(defaults: defaults)
        XCTAssertEqual(model.state, .checking)
        XCTAssertFalse(model.allowsNewKeys)
    }

    func testNothingFoundAllowsNewKeys() async {
        let engine = StubEngine()
        let model = RestoreKeysModel(defaults: defaults)
        await model.check(engine: engine)
        XCTAssertEqual(model.state, .none)
        XCTAssertTrue(model.allowsNewKeys)
    }

    func testFoundKeysOfferRestoreAndNoNewKeys() async {
        let engine = StubEngine()
        let ref = KeyFileRef(destinationID: "hot", key: "keys/daily-identity-aaaaaaaa.age")
        engine.state.withLock { $0.existing = ExistingKeys(found: [ref], unreachable: ["cold"]) }
        let model = RestoreKeysModel(defaults: defaults)
        await model.check(engine: engine)
        XCTAssertEqual(model.state, .found([ref]))
        XCTAssertFalse(model.allowsNewKeys, "no Make new keys button when a backup has keys")
    }

    func testUnreachablePlaceBlocksNewKeysAndNamesThePlace() async {
        let engine = StubEngine()
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: ["hot", "cold"])
            $0.setup.destinations = [DestinationSettings(id: "cold", kind: .local, volumeID: "A", volumeName: "Photos")]
        }
        let model = RestoreKeysModel(defaults: defaults)
        await model.check(engine: engine)
        XCTAssertEqual(
            model.state, .unreachable("Album could not reach Cloud copy 1 and Drive copy 2. Check the connection, then try again."))
        XCTAssertFalse(model.allowsNewKeys)
    }

    /// A server that Album does not log in to yet can have keys too.
    func testAServerThatIsNotTrustedBlocksNewKeys() async {
        let engine = StubEngine()
        engine.state.withLock {
            $0.existing = ExistingKeys(found: [], unreachable: ["hot"], reasons: ["hot": .serverNotTrusted])
        }
        let model = RestoreKeysModel(defaults: defaults)
        await model.check(engine: engine)
        XCTAssertEqual(
            model.state, .unreachable("Album did not look in Cloud copy 1 yet. Test its connection, and trust its server key first."))
        XCTAssertFalse(model.allowsNewKeys)
    }

    func testThePaperKeyCanHaveSpacesAndIsForgotten() async {
        let engine = StubEngine()
        engine.state.withLock { $0.restoreFailure = EngineError.recoveryKeyDoesNotMatch }
        let model = RestoreKeysModel(defaults: defaults)
        model.passphrase = "a passphrase"
        model.recoveryKey = " age-secret-key-1ab c\nde "
        await model.restore(engine: engine)
        XCTAssertEqual(engine.state.withLock { $0.restored.map(\.1) }, ["AGE-SECRET-KEY-1ABCDE"])
        XCTAssertEqual(
            model.error, "The paper key does not open this backup. It can belong to another library. Look for another paper.")
        model.forget()
        XCTAssertEqual([model.passphrase, model.recoveryKey], ["", ""])
        XCTAssertNil(model.error)
    }

    func testCheckAgainAfterTheConnectionReturns() async {
        let engine = StubEngine()
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: ["cold"]) }
        let model = RestoreKeysModel(defaults: defaults)
        await model.check(engine: engine)
        XCTAssertFalse(model.allowsNewKeys)
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: []) }
        await model.check(engine: engine)
        XCTAssertTrue(model.allowsNewKeys)
    }

    func testRestoreNeedsBothFields() async {
        let engine = StubEngine()
        let model = RestoreKeysModel(defaults: defaults)
        XCTAssertFalse(model.canRestore)
        model.passphrase = "a passphrase"
        XCTAssertFalse(model.canRestore)
        model.recoveryKey = "  \n"
        XCTAssertFalse(model.canRestore)
        await model.restore(engine: engine)
        XCTAssertEqual(engine.state.withLock { $0.restored.count }, 0)
        model.recoveryKey = "AGE-SECRET-KEY-1ABC"
        XCTAssertTrue(model.canRestore)
    }

    func testRestoreSuccessClearsTheSecretsAndMarksKeysConfirmed() async {
        let engine = StubEngine()
        let model = RestoreKeysModel(defaults: defaults)
        model.passphrase = "a passphrase"
        model.recoveryKey = "AGE-SECRET-KEY-1ABC"
        await model.restore(engine: engine)
        XCTAssertTrue(model.restored)
        XCTAssertNil(model.error)
        XCTAssertEqual(engine.state.withLock { $0.restored.map { "\($0.0)|\($0.1)" } }, ["a passphrase|AGE-SECRET-KEY-1ABC"])
        XCTAssertEqual(model.recoveryKey, "")
        XCTAssertEqual(model.passphrase, "")
        XCTAssertEqual(SetupCheck.keysState(defaults), .confirmed)
    }

    func testRestoreFailureShowsTheReasonAndKeepsTheFields() async {
        let engine = StubEngine()
        engine.state.withLock { $0.restoreFailure = EngineError.passphraseDoesNotMatch }
        let model = RestoreKeysModel(defaults: defaults)
        model.passphrase = "wrong"
        model.recoveryKey = "AGE-SECRET-KEY-1ABC"
        await model.restore(engine: engine)
        XCTAssertFalse(model.restored)
        XCTAssertEqual(model.error, "The passphrase does not open this backup. Check capital letters and spaces.")
        XCTAssertEqual(model.passphrase, "wrong")
        XCTAssertEqual(SetupCheck.keysState(defaults), .none)
        XCTAssertFalse(model.working)
    }

    func testUncheckedRecoveryKeyAsksTheUserAndUseThisKeyRetriesWithAllow() async {
        let engine = StubEngine()
        engine.state.withLock { $0.restoreNeedsConfirmation = true }
        let model = RestoreKeysModel(defaults: defaults)
        model.passphrase = "a passphrase"
        model.recoveryKey = "AGE-SECRET-KEY-1ABC"
        await model.restore(engine: engine)
        XCTAssertTrue(model.needsUncheckedConfirmation)
        XCTAssertFalse(model.restored)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.passphrase, "a passphrase", "the fields stay for Check again")
        XCTAssertEqual(
            RestoreKeysModel.uncheckedMessage,
            "Album could not check your paper key, because this backup has no files yet. Check that you typed it as it is on the paper.")

        model.dismissUncheckedConfirmation()
        XCTAssertFalse(model.needsUncheckedConfirmation)

        await model.restore(engine: engine, allowUnverifiedRecovery: true)
        XCTAssertTrue(model.restored)
        XCTAssertFalse(model.needsUncheckedConfirmation)
        XCTAssertEqual(engine.state.withLock { $0.restoredAllow }, [false, true])
    }

    func testFirstRunPutsTheBackupPlacesBeforeTheKeys() {
        XCTAssertEqual(StartFlow.Step.setup, [.place, .passphrase, .paper])
    }
}
