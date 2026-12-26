import Foundation
import Observation
import RollEngine

/// The rows of "Keys" in the settings: change the passphrase, check the paper key, test the recovery. It belongs to the
/// app and not to the page, so a test goes on when the user looks at something else. What is typed goes with the page.
@MainActor
@Observable
final class KeysModel {
    enum Row: Equatable { case passphrase, paperKey, test }

    /// The row that is open; one at a time.
    private(set) var row: Row?

    // MARK: Passphrase
    var passphrase = ""
    var again = ""
    private(set) var isChanging = false
    private(set) var passphraseProblem: String?
    private(set) var passphraseChanged = false
    /// The engine answered after the change. Before that, what the page knows of the backup is about the passphrase from before.
    private(set) var knowsTheChange = true

    // MARK: Paper key
    var paperKey = ""
    private(set) var isChecking = false
    /// The answer to the last check; nil before it.
    private(set) var paperKeyCheck: PaperKeyCheck?
    var paperKeyIsRight: Bool? { paperKeyCheck?.isRight }
    private(set) var paperKeyProblem: String?

    // MARK: Test
    var typed = TypedKeys()
    private(set) var isTesting = false
    private(set) var testProblem: String?
    /// The result of a test that ended while the app is open. Later the page shows its date.
    private(set) var newResult: RecoveryTestResult?

    /// Touch ID or the login password counts for this long.
    static let ownerCheckLasts: TimeInterval = 5 * 60

    @ObservationIgnored private let engine: any RollEngineAPI
    @ObservationIgnored private let owner: any OwnerChecking
    @ObservationIgnored private let now: () -> Date
    /// The paper key was right: the user has it.
    @ObservationIgnored private let paperKeyWorked: @MainActor () -> Void
    /// Gets the state of the keys again. False without a real answer.
    @ObservationIgnored var askAgain: @MainActor () async -> Bool = { true }
    @ObservationIgnored private var ownerCheckedAt: Date?
    /// Touch ID or the login password is asked for now.
    @ObservationIgnored private var question: Task<Bool, any Error>?
    @ObservationIgnored private var placeChanges = 0
    /// Goes up when a row closes: a yes to an earlier question then comes too late.
    @ObservationIgnored private var visit = 0

    init(
        engine: any RollEngineAPI, owner: any OwnerChecking, paperKeyWorked: @escaping @MainActor () -> Void = {},
        now: @escaping () -> Date = { Date() }
    ) {
        self.engine = engine
        self.owner = owner
        self.now = now
        self.paperKeyWorked = paperKeyWorked
    }

    /// Opens a row. The form of the passphrase opens only for the owner of this Mac.
    func open(_ row: Row) async {
        close()
        if row == .passphrase {
            guard await isOwner() else { return }
        }
        self.row = row
    }

    /// Closes the open row and forgets what was typed.
    func close() {
        visit += 1
        question?.cancel()
        row = nil
        (passphrase, again, paperKey) = ("", "", "")
        typed.clear()
        (passphraseProblem, passphraseChanged) = (nil, false)
        (paperKeyProblem, paperKeyCheck) = (nil, nil)
        testProblem = nil
        ownerCheckedAt = nil
    }

    private func isOwner() async -> Bool {
        if let ownerCheckedAt, (0..<Self.ownerCheckLasts).contains(now().timeIntervalSince(ownerCheckedAt)) { return true }
        let visit = visit
        let owner = owner
        let question = Task { try await owner.isOwner(reason: "change the passphrase of your backup") }
        self.question = question
        do {
            guard try await question.value, self.visit == visit else { return false }
            ownerCheckedAt = now()
            return true
        } catch {
            guard self.visit == visit else { return false }
            passphraseProblem = error.localizedDescription
            return false
        }
    }

    // MARK: Passphrase

    var passphraseRule: PassphraseRules.Problem? { PassphraseRules.problem(passphrase, again) }

    func changePassphrase() async {
        guard row == .passphrase, !isChanging, passphraseRule == nil else { return }
        isChanging = true
        defer { isChanging = false }
        passphraseProblem = nil
        let new = passphrase
        guard await isOwner(), row == .passphrase else { return }
        let visit = visit
        do {
            try await engine.changePassphrase(new)
            (passphrase, again) = ("", "")
            let answered = await askAgain()
            guard self.visit == visit else { return }
            (knowsTheChange, passphraseChanged) = (answered, true)
        } catch {
            passphraseProblem = RecoveryTexts.problem(error)
        }
    }

    // MARK: Paper key

    func checkPaperKey() async {
        guard row == .paperKey, !isChecking else { return }
        paperKeyCheck = nil
        let entry = KeyEntry(paperKey)
        guard entry == .paperKey else {
            paperKeyProblem = entry == .passphrase ? KeysTexts.notAPaperKey : entry.hint
            return
        }
        isChecking = true
        paperKeyProblem = nil
        do {
            let changes = placeChanges
            var check = try await engine.checkPaperKey(paperKey)
            if changes != placeChanges { check.places = nil }
            paperKeyCheck = check
            if check.isRight {
                paperKey = ""
                paperKeyWorked()
            } else {
                paperKeyProblem = KeysTexts.wrongPaperKey
            }
        } catch {
            paperKeyProblem = RecoveryTexts.problem(error)
        }
        isChecking = false
    }

    /// The tick is about the places that were asked. For other ones it says nothing.
    func placesChanged() {
        placeChanges += 1
        if paperKeyIsRight == true { paperKeyCheck = nil }
    }

    // MARK: Test

    /// Looks for the library with the typed key, as a new Mac would. Nothing on this Mac or in the backup changes.
    func testRecovery() async {
        guard row == .test, !isTesting, let key = typed.key else { return }
        isTesting = true
        (testProblem, newResult) = (nil, nil)
        do {
            let result = try await TypedWords.open(key, plain: key.plainForm) { try await engine.testRecovery(key: $0) }
            newResult = result
            typed.clear()
            // The paper key opened the backup, so the user has the right one.
            if result.ok, key.kind != .passphrase { paperKeyWorked() }
        } catch {
            testProblem = RecoveryTexts.problem(error, key: key.kind)
            if error as? EngineError == .bothKeysNeeded { typed.askForBoth() }
        }
        isTesting = false
    }
}
