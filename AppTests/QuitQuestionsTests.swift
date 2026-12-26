import AppKit
import RollEngine
import XCTest
@testable import Roll

/// ⌘Q: a password that nobody copied is never lost without a question, and no question comes on top of another one.
@MainActor
final class QuitQuestionsTests: XCTestCase {
    private let engine = StubEngine()
    private var center: ShareCenter!
    private var keys: KeysSetupModel!
    private let password = "kanu-tobi-lise"
    private var asked: [NSAlert] = []

    override func setUp() async throws {
        ShareCenter.board = NSPasteboard(name: .init("app.roll.tests"))
        ShareCenter.board.clearContents()
        let suite = "app.roll.tests.\(UUID().uuidString)"
        keys = KeysSetupModel(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        engine.sharing.withLock {
            $0.storage = ShareStorageSettings(
                endpoint: "https://s3.example.test", region: "r", bucket: "shares", accessKeyID: "AK", isTested: true)
        }
        center = ShareCenter(engine: engine, toasts: ToastCenter())
        await center.look()
    }

    /// Presses the buttons with these numbers, one for each question.
    private func quit(_ buttons: Int..., uploads: Bool = false) -> Bool {
        asked = []
        return QuitQuestions.mayQuit(sharing: center, keys: keys, asksAboutUploads: uploads) { alert in
            asked.append(alert)
            guard asked.count <= buttons.count else {
                XCTFail("one question too many: \(alert.messageText)")
                return .alertFirstButtonReturn
            }
            return NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + buttons[asked.count - 1])
        }
    }

    private func share(_ album: String) async {
        center.open(album: album)
        await center.create(album: album, password: password, allowsRAW: false)
        XCTAssertEqual(center.newPasswords.count, 1)
    }

    func testAPasswordThatNobodyCopiedAsksFirst() async throws {
        XCTAssertTrue(quit())
        await share("Rome")
        XCTAssertFalse(quit(2), "Cancel did not cancel")
        let alert = try XCTUnwrap(asked.first)
        XCTAssertEqual(alert.messageText, "Quit without the password?")
        XCTAssertEqual(alert.informativeText, "Nobody copied the password of the link to Rome. Album cannot show it again.")
        XCTAssertEqual(alert.buttons.map(\.title), ["Copy password and quit", "Quit without it", "Cancel"])
        // Neither key loses it.
        XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["\r", "", "\u{1b}"])
        XCTAssertNil(ShareCenter.board.string(forType: .string))

        XCTAssertTrue(quit(1))
        XCTAssertNil(ShareCenter.board.string(forType: .string))
        XCTAssertEqual(center.newPasswords.count, 1, "another question can still keep the app open")

        XCTAssertTrue(quit(0))
        XCTAssertEqual(ShareCenter.board.string(forType: .string), password)
        XCTAssertTrue(quit(), "it is copied")
    }

    /// The link is being made, and its answer is not here: only the app has the password.
    func testThePasswordOfALinkThatIsBeingMadeCountsToo() async throws {
        let gate = Gate(), password = password
        engine.sharing.withLock { $0.beforeAnswer = { await gate.wait() } }
        let create = Task { await center.create(album: "Rome", password: password, allowsRAW: false) }
        for _ in 0..<400 where center.creations.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(quit(0))
        XCTAssertEqual(ShareCenter.board.string(forType: .string), password)
        gate.open()
        await create.value
    }

    func testSeveralPasswordsAreCopiedWithTheirNames() async {
        await share("Rome")
        // The next one came while its sheet was closed: it waits behind the open one.
        await center.create(album: "Oslo", password: "vilu-gaso-mora", allowsRAW: false)
        XCTAssertTrue(quit(0))
        XCTAssertEqual(asked.first?.informativeText, "Nobody copied the passwords of the links to Oslo and Rome. Album cannot show them again.")
        XCTAssertEqual(asked.first?.buttons.map(\.title), ["Copy passwords and quit", "Quit without them", "Cancel"])
        XCTAssertEqual(ShareCenter.board.string(forType: .string), "Oslo: vilu-gaso-mora\nRome: \(password)")
    }

    private func makeKeys(_ engine: PreviewEngine = PreviewEngine()) async {
        keys.showWords()
        await keys.createKeys(engine: engine)
        XCTAssertTrue(keys.holdsUnconfirmedKey)
    }

    func testTheQuestionsComeOneAfterTheOtherAndThePasswordFirst() async {
        await share("Rome")
        await makeKeys()
        XCTAssertFalse(quit(0, 0, uploads: true))
        XCTAssertEqual(asked.map(\.messageText), ["Quit without the password?", "Quit without confirming the paper key?"])
        XCTAssertEqual(ShareCenter.board.string(forType: .string), password)
        XCTAssertTrue(keys.holdsUnconfirmedKey)
        // The password is copied now. The uploads come last.
        XCTAssertFalse(quit(1, 0, uploads: true))
        XCTAssertEqual(asked.map(\.messageText), ["Quit without confirming the paper key?", QuitRule.question])
    }

    /// "Quit" is only the answer to one question. The paper key is on screen as long as Album is: nobody can show it again.
    func testThePaperKeyStaysWhenTheNextQuestionKeepsAlbumOpen() async {
        let engine = PreviewEngine()
        await makeKeys(engine)
        guard case .recovery(let kit) = keys.step else { return XCTFail("no paper key") }
        keys.typedSuffix = String(kit.recoveryIdentityBech32.suffix(3))

        XCTAssertFalse(quit(1, 0, uploads: true))
        XCTAssertEqual(keys.step, .recovery(kit), "the key is gone, and Album is still open")
        XCTAssertEqual(keys.typedSuffix.count, 3)

        // The next ⌘Q asks about it again, and the key can still be confirmed.
        XCTAssertFalse(quit(0, uploads: true))
        XCTAssertEqual(asked.map(\.messageText), ["Quit without confirming the paper key?"])
        keys.typedSuffix = String(kit.recoveryIdentityBech32.suffix(6))
        await keys.confirmKeys(engine: engine)
        XCTAssertEqual(keys.step, .done)
        XCTAssertTrue(quit(1, uploads: true))
        XCTAssertEqual(asked.map(\.messageText), [QuitRule.question])
    }
}
