import AppKit
import Observation
import RollEngine
import SwiftUI
import UniformTypeIdentifiers

/// The form of the storage for shared albums. The secret key goes only to the engine, which keeps it in the keychain.
@MainActor
@Observable
final class SharingForm {
    enum Phase: Equatable {
        case idle, working, works(String), failed(String)
    }

    // Empty at the start: a region that nobody chose must not look chosen.
    var endpoint = "" { didSet { noteEdit(endpoint != oldValue) } }
    var region = "" { didSet { noteEdit(region != oldValue) } }
    var bucket = "" { didSet { noteEdit(bucket != oldValue) } }
    var accessKeyID = "" { didSet { noteEdit(accessKeyID != oldValue) } }
    var publicAddress = "" { didSet { noteEdit(publicAddress != oldValue) } }
    var secret = "" { didSet { noteEdit(secret != oldValue) } }
    private(set) var isSaved = false
    private(set) var phase = Phase.idle
    /// "Change" was pressed: the page shows the fields of a storage that works.
    var isOpen = DevLaunchOptions.shareState == .change
    /// Counts the tests and the closings: the result of an older test goes nowhere.
    private var run = 0

    /// A result is about the settings that were tested.
    private func noteEdit(_ isEdit: Bool) {
        if isEdit, phase != .idle, phase != .working { phase = .idle }
    }

    func fill(from saved: ShareStorageSettings) {
        guard phase != .working else { return }
        (endpoint, region, bucket, accessKeyID) = (saved.endpoint, saved.region, saved.bucket, saved.accessKeyID)
        publicAddress = saved.publicAddress ?? ""
        isSaved = true
    }

    /// All that the links know. The keys are only at the storage company.
    func fill(from lost: ShareBucket) {
        guard phase != .working, bucket.isEmpty else { return }
        (endpoint, region, bucket, publicAddress) = (lost.endpoint, lost.region, lost.bucket, lost.publicAddress ?? "")
    }

    /// The form is closed, or opened again: it has what is saved, and no typed key and no result.
    func reset(saved: ShareStorageSettings?) {
        run += 1
        phase = .idle
        if let saved { fill(from: saved) }
        secret = ""
    }

    var settings: ShareStorageSettings {
        func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let address = clean(publicAddress)
        return ShareStorageSettings(
            endpoint: clean(endpoint), region: clean(region), bucket: clean(bucket), accessKeyID: clean(accessKeyID),
            publicAddress: address.isEmpty ? nil : address)
    }

    /// The first missing field, as a sentence; nil when the form is complete.
    var problem: String? {
        let settings = settings
        if settings.isInLocalZone { return ShareStorageSettings.localZoneProblem }
        if settings.endpoint.isEmpty { return "Type the endpoint." }
        if settings.region.isEmpty { return "Type the region." }
        if settings.bucket.isEmpty { return "Type the bucket name." }
        if settings.accessKeyID.isEmpty { return "Type the access key." }
        if secret.isEmpty, !isSaved { return "Type the secret key." }
        return nil
    }

    /// Shown under an empty form too, because it is about the choice and not about a missing field.
    var showsProblem: Bool { !bucket.isEmpty || settings.isInLocalZone }

    /// "Test sharing": the engine tries the settings as a visitor, and saves them only when they work.
    func test(engine: any RollEngineAPI) async {
        guard problem == nil, phase != .working else { return }
        phase = .working
        run += 1
        let number = run
        let end: Phase
        do {
            let result = try await engine.testShareStorage(settings, secret: secret.isEmpty ? nil : secret)
            end = result.ok ? .works(result.message) : .failed(result.message)
        } catch {
            end = .failed(ShareTexts.isSilence(error) ? ShareTexts.testDidNotEnd : error.localizedDescription)
        }
        guard number == run else { return }
        if case .works = end { (secret, isSaved) = ("", true) }
        phase = end
    }
}

/// The part "Sharing" of the settings: the storage with the steps to make it, and every link.
struct SharingSection: View {
    var environment: AppEnvironment
    @Bindable var form: SharingForm

    private var sharing: ShareCenter { environment.sharing }

    /// A storage that works needs no form on the page.
    private var isFolded: Bool { sharing.canShare && !form.isOpen }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsNote("Shared albums need a bucket of their own, because Album makes their files public there. \(ShareTexts.encrypted)")
                .padding(.bottom, 8)
            SettingsLine(title: "Storage", detail: storageDetail) {
                if sharing.canShare {
                    Button(isFolded ? "Change" : "Close") { isFolded ? open() : close() }
                        .buttonStyle(.roll(small: true))
                        .help(isFolded ? "Show the settings of this storage" : "Close these settings. What you did not save goes.")
                        .accessibilityLabel(isFolded ? "Change the storage for sharing" : "Close the storage for sharing")
                }
            } content: {
                if let problem = sharing.problem {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        SettingsWarning(problem)
                        Button("Try again") { sharing.refresh() }.buttonStyle(.roll(small: true)).help("Look for the storage and the links again")
                    }
                }
                if sharing.isLoaded, !isFolded { storage }
            }
            if !sharing.shares.isEmpty {
                SettingsHairline()
                links.padding(.top, 22)
            }
        }
        .onChange(of: sharing.storage, initial: true) { _, saved in
            guard let saved, !form.isSaved else { return }
            form.fill(from: saved)
            Task { await DevLaunchOptions.prepare(form, engine: environment.engine) }
        }
        .onChange(of: sharing.lostBucket, initial: true) { _, lost in
            if let lost { form.fill(from: lost) }
        }
    }

    @ViewBuilder private var storage: some View {
        if let lost = sharing.lostBucket {
            SettingsWarning(ShareTexts.bucketOfLinks(lost.bucket))
        } else if !sharing.canShare {
            SharingSteps(bucket: form.settings.bucket)
        }
        VStack(alignment: .leading, spacing: 10) { fields }.disabled(form.phase == .working)
        footer
    }

    /// "my-shared-albums. Works"
    private var storageDetail: String {
        [storageWord, sharing.storage == nil ? "" : sharing.canShare ? "Works" : "Not tested"].filter { !$0.isEmpty }.joined(separator: ". ")
    }

    private var storageWord: String {
        if let bucket = sharing.storage?.bucket { return bucket }
        if sharing.isLoaded { return "Not set up" }
        return sharing.problem == nil ? "Looking…" : ""
    }

    /// A test that passed after the form was closed saved other settings than the form has.
    private func open() {
        form.reset(saved: sharing.storage)
        form.isOpen = true
    }

    private func close() {
        form.isOpen = false
        form.reset(saved: sharing.storage)
    }

    @ViewBuilder private var fields: some View {
        field("Endpoint", "For example \(DestinationForm.ovhEndpoint)", $form.endpoint)
        field("Region", "For example \(DestinationForm.ovhRegion)", $form.region)
        field("Bucket", "For example my-shared-albums", $form.bucket)
        field("Access key", "Access key", $form.accessKeyID)
        FormRow(label: "Secret key") {
            SecureField(form.isSaved ? "Saved in the keychain" : "Secret key", text: $form.secret)
                .rollField()
                .accessibilityLabel("Secret key")
        }
        field("Public address", "Empty: the address of the bucket", $form.publicAddress)
        if !sharing.shares.isEmpty { FormRow(label: "") { SettingsNote(ShareTexts.newAddress) } }
    }

    private func field(_ label: String, _ example: String, _ text: Binding<String>) -> some View {
        FormRow(label: label) { TextField(example, text: text).rollField().accessibilityLabel(label) }
    }

    private var footer: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            switch form.phase {
            case .idle: if form.showsProblem, let problem = form.problem { SettingsNote(problem) }
            case .working: SettingsNote("Opening a small test page as a visitor…")
            case .works(let message): SettingsNote(message)
            case .failed(let message): SettingsWarning(message)
            }
            Spacer(minLength: 0)
            if form.phase == .working { ProgressView().controlSize(.small) }
            Button("Test sharing") {
                Task {
                    await form.test(engine: environment.engine)
                    sharing.refresh()
                    if case .works = form.phase { form.isOpen = false }
                }
            }
            .buttonStyle(.roll(.primary))
            .disabled(form.problem != nil || form.phase == .working)
            .help(form.problem ?? "Open a small test page as a visitor, then save these settings")
        }
        .padding(.top, 4)
    }

    private var links: some View {
        SettingsGroup("Links") {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(sharing.shares) { share in
                    if share.id != sharing.shares.first?.id { SettingsHairline() }
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(share.title).font(.system(size: 14.5, weight: .medium)).foregroundStyle(Color.rollInk).lineLimit(1)
                            Text(ShareTexts.status(share))
                                .font(.system(size: 13.5))
                                .foregroundStyle(Color.rollMuted)
                                .monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button("Show") { sharing.prompt = SharePrompt(shareID: share.id) }
                            .buttonStyle(.roll(small: true))
                            .help("Show the link, change it or stop sharing")
                            .accessibilityLabel("Show the link to \(share.title)")
                    }
                    .padding(.vertical, 13)
                }
            }
        }
    }
}

/// The steps for a new bucket at OVHcloud. `docs/SHARING.md` has the longer version.
private struct SharingSteps: View {
    var bucket: String

    @State private var problem: String?

    static let steps = [
        "At OVHcloud, open Object Storage. On the tab Users, make a user only for sharing. Keep its access key and secret key.",
        "On the tab Containers, choose Create an object container and the type S3-compatible API. As the deployment mode, take 1-AZ Region: it costs less, and a link has only copies of your photos. Then take a region near you.",
        "Leave Offsite Replication, versioning and Object Lock off, and take the new user. For the encryption, take No encryption: Album encrypts the files on this Mac already.",
        "Keep the bucket private: Album makes only the files of a link public.",
        "Type the bucket and both keys below, and the endpoint, which is on the tab Overview of the bucket. The region is the part of it after “s3.”. Then save the policy file.",
        "At OVHcloud, on the tab Users, open the menu of the user, choose Import a policy, and take this file. The user can then open only this bucket.",
        "Choose Test sharing.",
    ]
    /// The step that needs the button.
    private static let savesFile = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(Self.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(index + 1)").foregroundStyle(Color.rollMuted).monospacedDigit().frame(width: 12, alignment: .trailing)
                    Text(step).foregroundStyle(Color.rollInk).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                if index == Self.savesFile {
                    Button("Save policy file…", action: save)
                        .buttonStyle(.roll(small: true))
                        .disabled(bucket.isEmpty)
                        .help(bucket.isEmpty ? "Type the bucket name first" : "The rights of the key, only for this bucket")
                        .padding(.leading, 22)
                        .padding(.vertical, 2)
                    if let problem { SettingsWarning(problem).padding(.leading, 22) }
                }
            }
        }
        .rollText()
        .padding(.bottom, 6)
    }

    /// OVHcloud takes the policy as a file.
    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "album-sharing-policy.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(SharePolicy.json(bucket: bucket).utf8).write(to: url, options: .atomic)
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}
