import RollEngine
import SwiftUI

/// "Keys" in the settings: the passphrase, the paper key and the test of the recovery. One line each, and a form that opens
/// under it. Only for a library that has its keys; before that `KeysSetupView` makes them. `SettingsView` keeps the forms up to date.
struct KeysSection: View {
    var environment: AppEnvironment
    @Bindable var model: KeysModel

    init(environment: AppEnvironment) {
        self.environment = environment
        model = environment.recovery.settings
    }

    private var keys: KeysStatus? { environment.recovery.keys }
    private var places: [DestinationSettings] { environment.setup?.destinations ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsNote(KeysTexts.intro(keys)).padding(.bottom, 8)
            passphrase
            SettingsHairline()
            paperKey
            SettingsHairline()
            test
        }
    }

    // MARK: Passphrase

    private var passphrase: some View {
        KeyRow(
            title: "Passphrase", detail: keys.map { KeysTexts.passphrase($0) } ?? "", button: "Change",
            isOpen: model.row == .passphrase, isDisabled: environment.recovery.isInactive || model.isChanging,
            help: "Choose a new passphrase"
        ) { toggle(.passphrase) } content: {
            if model.row != .passphrase {
                ForEach(KeysTexts.passphraseNotes(keys, isInactive: environment.recovery.isInactive), id: \.self) { SettingsNote($0) }
                if let warning = KeysTexts.needsNewPassphrase(keys) { SettingsWarning(warning) }
                if let problem = model.passphraseProblem { SettingsWarning(problem) }
            } else if model.passphraseChanged {
                SettingsGood(KeysTexts.passphraseChanged(model.knowsTheChange ? keys : nil))
                if model.knowsTheChange, keys?.passphraseInBackup == true, let old = KeysTexts.oldPassphrase(places) { SettingsNote(old) }
            } else {
                SettingsNote(KeysTexts.newPassphrase)
                FormRow(label: "New passphrase") {
                    SecureField("At least \(PassphraseRules.minimumLength) characters", text: $model.passphrase)
                        .rollField()
                        .accessibilityLabel("New passphrase")
                }
                FormRow(label: "Again") {
                    SecureField("Type the new passphrase again", text: $model.again)
                        .rollField()
                        .accessibilityLabel("New passphrase again")
                        .onSubmit { run { await model.changePassphrase() } }
                }
                if let problem = model.passphraseProblem { SettingsWarning(problem) }
                footer(
                    "Change passphrase", help: "Save the new passphrase in your backup", busy: model.isChanging, isReady: model.passphraseRule == nil,
                    line: model.passphrase.isEmpty ? nil : model.passphraseRule.map(PassphraseRules.message)
                ) { await model.changePassphrase() }
            }
        }
    }

    // MARK: Paper key

    private var isUnconfirmed: Bool {
        SetupCheck.recoveryUnconfirmed(setup: environment.setup, keysState: environment.keysSetup.keysState)
    }

    private var paperKey: some View {
        KeyRow(
            title: "Paper key", detail: keys.map { KeysTexts.paperKeyChecked($0.paperKeyCheckedAt) } ?? "", button: "Check",
            isOpen: model.row == .paperKey, isDisabled: model.isChecking,
            help: "Type the key from your paper, to see that it opens your backup"
        ) { toggle(.paperKey) } content: {
            if model.row != .paperKey {
                if isUnconfirmed {
                    SettingsWarning(KeysSetupModel.unconfirmedWarning)
                } else {
                    SettingsNote(KeysTexts.paperKeyUse)
                }
            } else if model.paperKeyIsRight == true {
                SettingsGood(KeysTexts.paperKeyIsRight(model.paperKeyCheck?.places))
            } else {
                SettingsNote(KeysTexts.checkPaperKey)
                FormRow(label: "Paper key") {
                    KeyField(label: "Paper key", prompt: "AGE-SECRET-KEY-1…", text: $model.paperKey) { run { await model.checkPaperKey() } }
                }
                if let problem = model.paperKeyProblem { SettingsWarning(problem) }
                footer("Check paper key", help: "Try this key in your backup places", busy: model.isChecking, isReady: !model.paperKey.isEmpty) {
                    await model.checkPaperKey()
                }
            }
        }
    }

    // MARK: Test

    private var testState: KeysTexts.TestState? { keys.map { KeysTexts.state($0) } }

    private var test: some View {
        KeyRow(
            title: "Recovery", detail: keys.map { KeysTexts.testLine($0.lastTest) } ?? "", button: "Test recovery",
            isOpen: model.row == .test && !model.isTesting, isDisabled: model.isTesting,
            help: "See that your library can come back on a new Mac"
        ) { toggle(.test) } content: {
            if model.isTesting {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ProgressView().controlSize(.small)
                    SettingsNote(KeysTexts.testRuns)
                }
            } else if model.row == .test, let result = model.newResult {
                TestResultView(
                    text: KeysTexts.result(result, places: places, keys: keys), result: result, warns: !KeysTexts.isClean(result),
                    nextStep: nextStep(result))
            } else if model.row == .test {
                SettingsNote(KeysTexts.howTestWorks)
                if let which = KeysTexts.whichPassphrase(keys) { SettingsNote(which) }
                KeyFields(typed: $model.typed, problem: model.testProblem) { run { await model.testRecovery() } }
                footer("Test recovery", help: "Open your backup with this key and look for every photo", busy: false, isReady: model.typed.key != nil) {
                    await model.testRecovery()
                }
            } else {
                switch testState {
                case nil: EmptyView()
                case .never?:
                    SettingsWarning(KeysTexts.neverTested)
                    SettingsNote(KeysTexts.testUse)
                case .failed?, .problem?:
                    if let result = keys?.lastTest {
                        TestResultView(
                            text: KeysTexts.outcome(result, places: places), result: result, warns: true, nextStep: nextStep(result))
                    }
                case .old(let why)?:
                    SettingsWarning(why)
                    if let result = keys?.lastTest { SettingsNote(KeysTexts.found(result, places: places)) }
                case .worked?:
                    if let result = keys?.lastTest {
                        TestResultView(text: KeysTexts.found(result, places: places), result: result, warns: false)
                    }
                }
                if let problem = model.testProblem { SettingsWarning(problem) }
            }
        }
    }

    private func nextStep(_ result: RecoveryTestResult) -> String? {
        KeysTexts.nextStep(result, places: places, status: environment.status, keys: keys, isInactive: environment.recovery.isInactive)
    }

    // MARK: Parts

    private func toggle(_ row: KeysModel.Row) {
        if model.row == row { model.close() } else { run { await model.open(row) } }
    }

    private func run(_ job: @escaping @MainActor () async -> Void) { Task { await job() } }

    private func footer(
        _ title: String, help: String, busy: Bool, isReady: Bool, line: String? = nil, action: @escaping @MainActor () async -> Void
    ) -> some View {
        HStack(spacing: 10) {
            if let line {
                Text(line).font(.system(size: 13.5)).foregroundStyle(Color.rollMuted)
            }
            Spacer(minLength: 0)
            if busy { ProgressView().controlSize(.small) }
            Button(title) { run(action) }
                .buttonStyle(.roll(.primary))
                .disabled(!isReady || busy)
                .help(help)
        }
        .padding(.top, 2)
    }
}

/// The name of a key, what is known about it, and the button that opens its form.
private struct KeyRow<Content: View>: View {
    var title: String
    var detail: String
    var button: String
    var isOpen: Bool
    var isDisabled: Bool
    var help: String
    var toggle: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        SettingsLine(title: title, detail: detail) {
            Button(isOpen ? "Close" : button, action: toggle)
                .buttonStyle(.roll(small: true))
                .disabled(isDisabled)
                .help(isOpen ? "Close this form. What you typed goes." : help)
                .accessibilityLabel(isOpen ? "Close \(title)" : button)
        } content: { content }
    }
}

/// What a test found: the counts, every problem on its own line, and how many files were really read.
private struct TestResultView: View {
    var text: String
    var result: RecoveryTestResult
    var warns: Bool
    var nextStep: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if warns { SettingsWarning(text).monospacedDigit() } else { SettingsGood(text).monospacedDigit() }
            Group {
                ForEach(KeysTexts.problems(result), id: \.self) { problem in
                    Text(problem).foregroundStyle(Color.rollInk).fixedSize(horizontal: false, vertical: true)
                }
                if let checked = KeysTexts.filesChecked(result.filesChecked) {
                    Text(checked).foregroundStyle(Color.rollMuted)
                }
                if let nextStep {
                    Text(nextStep).foregroundStyle(Color.rollInk).fixedSize(horizontal: false, vertical: true)
                }
            }
            .rollText()
            .monospacedDigit()
            .padding(.leading, 27)
        }
    }
}
