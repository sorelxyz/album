import AppKit
import RollEngine
import SwiftUI

/// The two backup places. Each is an SFTP server, an S3 bucket or an external drive.
struct DestinationsView: View {
    var hot: DestinationForm
    var cold: DestinationForm
    var environment: AppEnvironment
    /// In the settings a saved place is one line; "Change" opens its form. So is the second place while only one is saved.
    var foldsSaved = false
    /// False: only the first place (one is enough to look for a library).
    var showsSecond = true
    /// False: the page has another way to connect a place that is not saved yet.
    var showsFree = true
    /// The page says what is wrong with them.
    var failedPlaces: Set<String> = []

    var body: some View {
        let shown = [hot, cold].filter { ($0.id == hot.id || showsSecond) && (showsFree || $0.isSaved) }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(shown, id: \.id) { form in
                if form.id != shown.first?.id { SettingsHairline() }
                DestinationCard(
                    form: form, environment: environment, status: environment.status?.destinations.first { $0.id == form.id },
                    folds: foldsSaved && (hot.isSaved || cold.isSaved), failed: failedPlaces.contains(form.id))
            }
        }
        // The forms open filled from the engine, and refill when it answers later.
        .task(id: environment.setup) {
            for form in [hot, cold] { form.fillIfEmpty(from: environment.setup) }
        }
    }

    /// "Connected", "Connect Photos" or "Does not answer": the saved place, as the engine saw it last. Nil when the form shows
    /// another place, or when the page has a newer answer.
    static func state(of form: DestinationForm, status: DestinationStatus?, failed: Bool) -> (text: String, isCalm: Bool)? {
        guard form.isSaved, !form.isChanged, !failed else { return nil }
        if let drive = status?.missingDrive { return (BackupTexts.connect(drive), true) }
        return status?.reachable.map { $0 ? ("Connected", true) : ("Does not answer", false) }
    }
}

private struct DestinationCard: View {
    var form: DestinationForm
    var environment: AppEnvironment
    var status: DestinationStatus?
    /// The place is one line until the user opens it.
    var folds: Bool
    var failed: Bool

    @State private var isOpen = false

    private var title: String { form.placeName }

    private var isFolded: Bool { folds && !isOpen && form.canFold }

    private var state: (text: String, isCalm: Bool)? {
        guard form.isSaved else { return isFolded ? (BackupTexts.notSetUp, true) : nil }
        return DestinationsView.state(of: form, status: status, failed: failed)
    }

    /// "Hetzner Storage Box. Connected", or "Connect Photos", which has the name of the drive already.
    private var detail: String {
        let state = state?.text ?? ""
        return (state.hasSuffix(form.summary) ? [state] : [form.summary, state]).filter { !$0.isEmpty }.joined(separator: ". ")
    }

    private var mark: PlaceMark.Kind {
        guard form.isSaved else { return .free }
        if state?.isCalm == false || failed || status?.riskyDisk != nil || status?.sharesDisk == true { return .warns }
        return state != nil && status?.missingDrive == nil ? .works : .free
    }

    private func close() {
        isOpen = false
        form.close(saved: SetupCheck.settings(form.id, in: environment.setup))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            PlaceMark(kind: mark).padding(.top, 21)
            SettingsLine(title: title, detail: detail) { buttons } content: {
                if let line = status.flatMap(BackupTexts.riskyDiskLine) { SettingsWarning(line) }
                // Said once, at the second place.
                if status?.sharesDisk == true, form.id == BackupTexts.Stage.copy2.destinationID { SettingsWarning(BackupTexts.oneDisk) }
                if !isFolded {
                    VStack(alignment: .leading, spacing: 10) {
                        if !form.isDevelopmentFolder { kindRow }
                        DestinationFields(form: form)
                        footer
                    }
                }
            }
        }
        // It stays open when the user deletes what they typed.
        .onChange(of: form.isChanged) { if form.isChanged { isOpen = true } }
        .modifier(PlaceQuestionAlert(form: form, environment: environment) { isOpen = false })
    }

    @ViewBuilder private var buttons: some View {
        if form.readsOnly, form.isSaved {
            Button("Remove") { form.remove(engine: environment.engine) { environment.refreshSetup() } }
                .buttonStyle(.roll(small: true))
                .disabled(form.phase == .working || !environment.knowsSetup)
                .help("Album forgets this place. Nothing in it changes.")
                .accessibilityLabel("Remove \(title)")
        }
        // No "Close" while the server key still needs the user.
        if folds, isFolded || isOpen || form.phase != .idle || form.isChanged {
            let open = form.isSaved ? "Change" : "Set up"
            Button(isFolded ? open : "Close") {
                if isFolded { isOpen = true } else { close() }
            }
            .buttonStyle(.roll(small: true))
            .disabled(form.phase == .working)
            .help(isFolded ? "Show the settings of this place" : "Close this place. What you did not save goes.")
            .accessibilityLabel(isFolded ? "\(open) \(title)" : "Close \(title)")
        }
    }

    private var kindRow: some View {
        FormRow(label: "Kind") {
            ChoiceMenu(
                label: "Kind", selection: Binding(get: { form.kind }, set: { form.choose($0) }),
                choices: [(.sftp, "Server (SFTP)"), (.s3, "Storage bucket (S3)"), (.local, "External drive")])
        }
    }

    private var footer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            DestinationAnswer(form: form, wait: environment.setupWait)
            Spacer(minLength: 0)
            // A saved place that asks for nothing: another place can be the next step.
            DestinationButtons(form: form, environment: environment, isQuiet: form.isSaved && form.canFold)
        }
        .padding(.top, 4)
    }
}

/// How a place is, in one sign: a tick, the warning, or an empty ring for a place that is not there.
private struct PlaceMark: View {
    enum Kind { case works, free, warns }

    var kind: Kind

    var body: some View {
        Group {
            switch kind {
            case .works:
                GlyphIcon(.tick, size: 13)
                    .foregroundStyle(Color.rollOnInk)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.rollInk))
            case .free: Circle().fill(Color.rollFill2).frame(width: 22, height: 22)
            case .warns: GlyphIcon(.warn, size: 22).foregroundStyle(Color.rollInk)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - The parts of a form, also for `ConnectPlaceView`

extension EnvironmentValues {
    /// The names of the fields are above them: beside a how-to there is no room at the left.
    @Entry var namesAreAbove = false
}

/// The name of a field and the field.
struct PlaceField<Content: View>: View {
    var label: String
    @ViewBuilder var content: Content

    @Environment(\.namesAreAbove) private var isAbove

    var body: some View {
        if isAbove {
            VStack(alignment: .leading, spacing: 5) {
                if !label.isEmpty { Text(label).font(.system(size: 13.5)).foregroundStyle(Color.rollMuted).accessibilityHidden(true) }
                HStack(alignment: .firstTextBaseline, spacing: 12) { content }
            }
        } else {
            FormRow(label: label) { content }
        }
    }
}

/// The fields of the kind that the form has.
struct DestinationFields: View {
    enum Part {
        case all
        /// What nobody but the person knows, and what is right as it is.
        case needed, rest
    }

    @Bindable var form: DestinationForm
    var part = Part.all

    var body: some View {
        let secretPrompt = form.hasSavedSecret ? "Saved in the keychain" : nil
        switch form.kind {
        case .s3:
            if part == .all {
                PlaceField(label: "Provider") {
                    ChoiceMenu(
                        label: "Provider", selection: Binding(get: { form.provider }, set: { form.choose($0) }),
                        choices: DestinationForm.Provider.allCases.map { ($0, $0.title) })
                }
            }
            if part != .rest {
                if form.provider != .aws {
                    text("Endpoint", form.provider == .ovh ? DestinationForm.ovhEndpoint : "https://s3.example.com", $form.endpoint)
                }
                text("Region", form.provider == .ovh ? DestinationForm.ovhRegion : DestinationForm.awsRegion, $form.region)
                text("Bucket", "roll", $form.bucket)
            }
            if part == .all { storageClass }
            if part != .rest {
                text("Access key", "Access key", $form.accessKeyID)
                secret("Secret key", secretPrompt)
            }
            if part == .rest { storageClass }
            if part != .needed {
                tick("This bucket has a delete lock. Files that you delete for good stay there until the lock ends, and need another key.",
                     isOn: $form.hasDeleteLock)
                    .help("The connection test reads it from the bucket when the bucket allows it.")
            }
        case .local where form.isDevelopmentFolder: text("Folder", "/private/tmp/roll", $form.path)
        case .local:
            PlaceField(label: "Folder") {
                if let folder = form.driveFolder {
                    Text(folder).font(.system(size: 13.5)).foregroundStyle(Color.rollInk).lineLimit(1).truncationMode(.middle)
                }
                Button(form.driveFolder == nil ? "Choose a drive…" : "Choose…", action: chooseDrive)
                    .buttonStyle(.roll(small: form.driveFolder != nil))
                    .disabled(form.phase == .working)
                    .help("Choose an external drive, or a folder on it")
                Spacer(minLength: 0)
            }
        case .sftp:
            text("Host", "u123456.your-storagebox.de", $form.host)
            PlaceField(label: "Port") {
                TextField(String(form.defaultPort), text: $form.port).rollField().frame(width: 80).accessibilityLabel("Port")
                Spacer(minLength: 0)
            }
            text("Username", "u123456", $form.username)
            secret("Password", secretPrompt)
            text("Folder", "roll", $form.path)
            if form.offersReadingBack {
                tick("Read files back. For a server that makes no checksums: Album downloads each file once to check it.",
                     isOn: $form.readsFilesBack)
            }
        }
    }

    private func text(_ label: String, _ example: String, _ text: Binding<String>) -> some View {
        PlaceField(label: label) { TextField(example, text: text).rollField().accessibilityLabel(label) }
    }

    private func secret(_ label: String, _ prompt: String?) -> some View {
        PlaceField(label: label) { SecureField(prompt ?? label, text: $form.secret).rollField().accessibilityLabel(label) }
    }

    private var storageClass: some View {
        PlaceField(label: "Storage class") {
            ChoiceMenu(label: "Storage class", selection: $form.storageClass, choices: form.storageClasses.map { ($0.value, $0.label) })
        }
    }

    private func tick(_ text: String, isOn: Binding<Bool>) -> some View {
        PlaceField(label: "") {
            Toggle(text, isOn: isOn)
                .toggleStyle(TickToggleStyle())
                .font(.system(size: 13.5))
                .foregroundStyle(Color.rollInk)
            Spacer(minLength: 0)
        }
    }

    private func chooseDrive() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = !form.readsOnly
        panel.directoryURL = URL(filePath: "/Volumes", directoryHint: .isDirectory)
        panel.message = "Choose an external drive, or a folder on it."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        form.chooseDrive(folder: url)
    }
}

/// "Test connection", and "Trust this server" when the server showed its key.
struct DestinationButtons: View {
    var form: DestinationForm
    var environment: AppEnvironment
    /// Another button of the page is the next step.
    var isQuiet = false

    var body: some View {
        if form.phase == .working { ProgressView().controlSize(.small) }
        if form.needsTrust {
            Button("Trust this server") {
                form.trust(engine: environment.engine) { environment.refreshSetup() }
            }
            .buttonStyle(.roll(.primary))
            .disabled(!environment.knowsSetup)
            .help("Save this server key. Album then logs in, and stops if the key ever changes.")
        }
        Button(form.kind == .local ? "Save" : "Test connection") {
            form.test(engine: environment.engine) { environment.refreshSetup() }
        }
        .buttonStyle(.roll(form.needsTrust || isQuiet ? .secondary : .primary))
        .disabled(form.problem != nil || form.phase == .working || !environment.knowsSetup)
        .help(form.problem ?? environment.setupWait ?? testHelp)
    }

    private var testHelp: String {
        if form.readsOnly { return "Connect and look in the folder. Nothing in it changes." }
        return form.kind == .local ? "Use this drive for the backup" : "Save these settings and connect to the server"
    }
}

/// What the last test said, or what is still missing.
struct DestinationAnswer: View {
    var form: DestinationForm
    /// Why nothing can be tested or saved now (`AppEnvironment.setupWait`).
    var wait: String?

    var body: some View {
        switch form.phase {
        case .idle where wait != nil: SettingsNote(wait ?? "")
        case .idle:
            if let problem = form.problem, form.isSaved || !form.secret.isEmpty {
                SettingsNote(problem)
            } else if let trust = form.trustLine {
                if form.pinnedFingerprint == nil { SettingsWarning(trust) } else { SettingsNote(trust).textSelection(.enabled) }
            } else if form.isSaved {
                SettingsNote("Saved.")
            }
        case .working: SettingsNote(form.kind == .local ? "Checking the drive…" : "Testing the connection…")
        case .needsTrust(let message, let fingerprint, _, _):
            VStack(alignment: .leading, spacing: 6) {
                SettingsWarning(message).textSelection(.enabled)
                // The engine of today says it in its sentence.
                if !message.contains(fingerprint) { SettingsNote("Server key \(fingerprint)").textSelection(.enabled) }
            }
        case .connected(let message, let fingerprint):
            VStack(alignment: .leading, spacing: 6) {
                SettingsGood(message)
                if form.suggestsReading { SettingsWarning(DestinationForm.readingHint) }
                if form.kind == .sftp {
                    if let fingerprint {
                        SettingsNote("Server key \(fingerprint) is now trusted. Album stops if this key changes.").textSelection(.enabled)
                    } else {
                        SettingsWarning(DestinationForm.trustFirst)
                    }
                }
            }
        case .failed(let message): SettingsWarning(message)
        }
    }
}

/// Originals are only in the place that goes. The two buttons end the question: nothing else may count as an answer.
struct PlaceQuestionAlert: ViewModifier {
    var form: DestinationForm
    var environment: AppEnvironment
    var kept: () -> Void = {}

    func body(content: Content) -> some View {
        content.alert(
            "Keep \(form.question?.place ?? form.placeName) for now?", isPresented: .constant(form.question != nil), presenting: form.question
        ) { _ in
            Button("Keep the place", role: .cancel) {
                kept()
                form.keepPlace(saved: SetupCheck.settings(form.id, in: environment.setup))
            }
            .keyboardShortcut(.defaultAction)
            Button("Change anyway", role: .destructive) {
                form.changeAnyway(engine: environment.engine) { environment.refreshSetup() }
            }
        } message: { question in
            Text(question.reason + " “Space on this Mac” shows how far it is.\n\nChange it anyway only when \(question.place) is lost "
                + "for good. These originals are then lost too, unless the new place has them.")
        }
    }
}

/// A button with the chosen value that opens a list.
struct ChoiceMenu<Value: Hashable>: View {
    var label: String
    @Binding var selection: Value
    var choices: [(value: Value, label: String)]

    init(label: String, selection: Binding<Value>, choices: [(Value, String)]) {
        self.label = label
        _selection = selection
        self.choices = choices.map { (value: $0.0, label: $0.1) }
    }

    var body: some View {
        Menu {
            Picker(label, selection: $selection) {
                ForEach(choices, id: \.value) { Text($0.label).tag($0.value) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(choices.first { $0.value == selection }?.label ?? "")
        }
        .menuStyle(.button)
        .buttonStyle(.roll())
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(label)
        Spacer(minLength: 0)
    }
}
