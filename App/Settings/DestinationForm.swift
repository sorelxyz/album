import Foundation
import RollEngine

/// The form of one backup place. It opens filled from the engine's saved settings
/// (`setupState().destinations`); the password or secret key goes only to the engine
/// (`saveDestination`), which stores it in the keychain (`KeyVault`), and never comes back.
@MainActor
@Observable
final class DestinationForm {
    enum Phase: Equatable {
        case idle
        case working
        case connected(message: String, fingerprint: String?)
        /// SFTP: the server showed its key and Roll did not send the password. The user checks the
        /// fingerprint and chooses "Trust this server" (`trust(engine:)`) for these tested settings.
        case needsTrust(message: String, fingerprint: String, key: String, tested: DestinationSettings)
        case failed(String)
    }

    /// Who keeps the bucket. It only fills the form: the engine knows the address, the region and the bucket.
    enum Provider: CaseIterable {
        case ovh, aws, other

        var title: String {
            switch self {
            case .ovh: "OVHcloud"
            case .aws: "Amazon S3"
            case .other: "Other"
            }
        }

        /// The storage classes the form offers, as (value, label). The first one is the default.
        var storageClasses: [(value: String, label: String)] {
            switch self {
            case .ovh:
                [("STANDARD_IA", "Infrequent Access"), ("STANDARD", "Standard"), ("DEEP_ARCHIVE", "Cold Archive (Paris only)")]
            case .aws, .other:
                [("STANDARD", "Standard"), ("STANDARD_IA", "Infrequent Access")]
            }
        }
    }

    let id: String
    /// For a place that should have a backup (the pages of a recovery): the test only reads there, and only a place that
    /// works is saved (`connectBackupPlace`).
    let readsOnly: Bool
    private let firstKind: DestinationKind
    private(set) var kind: DestinationKind
    var host = ""
    /// Empty: `defaultPort`.
    var port = ""
    var username = ""
    var path = ""
    private(set) var provider = Provider.ovh
    var endpoint = ""
    var region = ""
    var bucket = ""
    var storageClass = DestinationSettings.defaultStorageClass
    var accessKeyID = ""
    var secret = ""
    /// The engine did not save: originals are only in the saved place. The user decides.
    private(set) var question: PlaceQuestion?
    /// The external drive that the user chose. `path` is the folder on it.
    private(set) var volumeID: String?
    private(set) var volumeName: String?
    /// S3: what the user, or the last connection test, said about this bucket. Nothing is known about another bucket.
    private var lock: (bucket: String, isOn: Bool)?
    /// SFTP: the app reads each file back, because the server makes no checksums.
    private var readsBack: Bool?
    /// The last test let the login in, but the server answered no command.
    private(set) var suggestsReading = false
    /// The saved settings: a password or secret key was saved with them, so an empty field keeps it.
    private var saved: DestinationSettings?
    /// "Remove" worked, and the setup that the app knows can still have the place (`fillIfEmpty`).
    private var wasRemoved = false
    /// SFTP: the host key the engine pinned (`SHA256:…`), from the saved settings or the last test.
    private(set) var pinnedFingerprint: String?
    var phase = Phase.idle

    static let hetznerPort = 23
    static let sshPort = 22
    static let ovhEndpoint = "https://s3.us-east-va.io.cloud.ovh.us"
    static let ovhRegion = "us-east-va"
    static let awsRegion = "us-east-1"
    static let trustFirst = "Test the connection, check the server's key, then trust it."
    static let settingsChanged = "The settings changed after the test. Test the connection again."
    static let readingHint = "This server gave no answer to a command, or was too slow. Test again. If you see this each time, "
        + "turn on “Read files back”."

    /// Backup place 1. A new one starts as an SFTP server.
    static func hot(_ saved: DestinationSettings? = nil, readsOnly: Bool = false) -> DestinationForm {
        DestinationForm(id: "hot", kind: .sftp, saved: saved, readsOnly: readsOnly)
    }
    /// Backup place 2. A new one starts as an S3 bucket.
    static func cold(_ saved: DestinationSettings? = nil, readsOnly: Bool = false) -> DestinationForm {
        DestinationForm(id: "cold", kind: .s3, saved: saved, readsOnly: readsOnly)
    }

    init(id: String, kind: DestinationKind, saved: DestinationSettings? = nil, readsOnly: Bool = false) {
        self.id = id
        self.kind = kind
        firstKind = kind
        self.readsOnly = readsOnly
        choose(Provider.ovh)
        if let saved { fill(from: saved) }
    }

    /// Fills the fields from the engine's saved settings. Typing in progress is not overwritten
    /// once the form was filled (the user may be editing it).
    func fill(from saved: DestinationSettings) {
        guard saved.id == id, phase != .working else { return }
        kind = saved.kind
        host = saved.host ?? ""
        port = saved.port.map(String.init) ?? ""
        username = saved.username ?? ""
        path = saved.path ?? ""
        if saved.kind == .s3 {
            provider = Self.provider(of: saved)
            endpoint = saved.endpoint ?? endpoint
            region = saved.region ?? region
            storageClass = saved.storageClass ?? DestinationSettings.defaultStorageClass
        }
        bucket = saved.bucket ?? ""
        accessKeyID = saved.accessKeyID ?? ""
        volumeID = saved.volumeID
        volumeName = saved.volumeName
        lock = saved.deleteLock.map { (bucketAddress, $0) }
        readsBack = saved.verifiesByReading
        suggestsReading = false
        pinnedFingerprint = saved.hostKey.flatMap { HostKeyFingerprint.sha256(openSSHPublicKey: $0) }
        self.saved = saved
    }

    /// The engine answered after the form was made. A form that already has a place, or that is at work, keeps it.
    func fillIfEmpty(from setup: SetupState?) {
        guard let setup else { return }
        guard let place = SetupCheck.settings(id, in: setup) else {
            wasRemoved = false
            return
        }
        if !isSaved, !wasRemoved { fill(from: place) }
    }

    // MARK: - Choices

    var isSaved: Bool { saved != nil }
    /// True when the saved place has a password or secret key and the form still shows a place of that kind.
    var hasSavedSecret: Bool { kind != .local && saved?.kind == kind }

    /// A folder on this Mac in dev data. The form never offers one.
    var isDevelopmentFolder: Bool { kind == .local && saved?.kind == .local && saved?.volumeID == nil && volumeID == nil }

    /// "Cloud copy 1", "Drive copy 2".
    var placeName: String { settings.placeName }

    /// Another kind of place. The fields of the other kinds stay, for the way back.
    func choose(_ kind: DestinationKind) {
        guard kind != self.kind, phase != .working else { return }
        self.kind = kind
        path = saved?.kind == kind ? saved?.path ?? "" : ""
        secret = ""
        phase = .idle
    }

    /// Fills the address, the region and the storage class of this provider.
    func choose(_ provider: Provider) {
        self.provider = provider
        (endpoint, region) = Self.address(of: provider)
        storageClass = provider.storageClasses[0].value
        phase = .idle
    }

    /// What the form fills in by itself.
    private static func address(of provider: Provider) -> (endpoint: String, region: String) {
        switch provider {
        case .ovh: (ovhEndpoint, ovhRegion)
        case .aws: ("", awsRegion)
        case .other: ("", "")
        }
    }

    /// The drive with this folder. An error is shown in the form.
    func chooseDrive(folder: URL) {
        do {
            let drive = try DrivePlaces.settings(id: id, folder: folder)
            (volumeID, volumeName, path) = (drive.volumeID, drive.volumeName, drive.path ?? "")
            phase = .idle
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// "Photos, Album Backup".
    var driveFolder: String? { volumeName.map { "\($0), \(path)" } }

    /// What the engine takes for this bucket: a place that says nothing keeps the rule of `DestinationSettings`.
    var hasDeleteLock: Bool {
        get { settings.needsDeleteKey }
        set { lock = (bucketAddress, newValue) }
    }

    private var bucketAddress: String { "\(endpoint) \(region) \(bucket)" }

    var readsFilesBack: Bool {
        get { readsBack ?? false }
        set {
            readsBack = newValue
            if newValue { suggestsReading = false }
        }
    }

    /// Only for a server that needs it: every other server makes the checksums itself, which is much faster.
    var offersReadingBack: Bool { kind == .sftp && (readsFilesBack || suggestsReading) }

    /// The storage classes of the provider, and the saved one when it is another.
    var storageClasses: [(value: String, label: String)] {
        let offered = provider.storageClasses
        return offered.contains { $0.value == storageClass } ? offered : offered + [(storageClass, storageClass)]
    }

    var defaultPort: Int { Self.isHetzner(host) || host.isEmpty ? Self.hetznerPort : Self.sshPort }

    private static func isHetzner(_ host: String) -> Bool { host.lowercased().hasSuffix("your-storagebox.de") }

    private static func awsEndpoint(_ region: String) -> String { "https://s3.\(region).amazonaws.com" }

    private static func provider(of saved: DestinationSettings) -> Provider {
        guard let endpoint = saved.endpoint?.lowercased() else { return .ovh }
        if endpoint.contains(".cloud.ovh.") { return .ovh }
        return endpoint == saved.region.map(awsEndpoint) ? .aws : .other
    }

    /// Where the place is, in a few words: "Hetzner Storage Box", "OVHcloud", "Photos".
    var summary: String {
        guard isSaved || kind == .local else { return "" }
        switch kind {
        case .local: return isDevelopmentFolder ? "A folder on this Mac (development)" : volumeName ?? ""
        case .sftp: return Self.isHetzner(host) ? "Hetzner Storage Box" : host
        case .s3: return provider == .other ? URL(string: endpoint)?.host() ?? endpoint : provider.title
        }
    }

    // MARK: - Settings

    var settings: DestinationSettings {
        func value(_ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        switch kind {
        case .s3:
            let region = value(region)
            return DestinationSettings(
                id: id, kind: kind, endpoint: provider == .aws ? region.map(Self.awsEndpoint) : value(endpoint), region: region,
                bucket: value(bucket), accessKeyID: value(accessKeyID), storageClass: storageClass,
                deleteLock: lock?.bucket == bucketAddress ? lock?.isOn : nil)
        case .sftp:
            return DestinationSettings(
                id: id, kind: kind, host: value(host), port: value(port).map { Int($0) } ?? defaultPort,
                username: value(username), path: value(path), verifiesByReading: readsBack)
        case .local:
            return DestinationSettings(id: id, kind: kind, path: value(path), volumeID: volumeID, volumeName: volumeName)
        }
    }

    /// The first missing field, as a sentence; nil when the form is complete.
    var problem: String? {
        let settings = settings
        let secretMissing = secret.isEmpty && !hasSavedSecret
        switch kind {
        case .s3:
            if settings.region == nil, provider == .aws { return "Type the region." }
            if settings.endpoint == nil { return "Type the endpoint." }
            if settings.region == nil { return "Type the region." }
            if settings.bucket == nil { return "Type the bucket name." }
            if settings.accessKeyID == nil { return "Type the access key." }
            if secretMissing { return "Type the secret key." }
        case .sftp:
            if settings.host == nil { return "Type the host." }
            if settings.port == nil { return "Type the port (23 for a Hetzner Storage Box, else mostly 22)." }
            if settings.username == nil { return "Type the username." }
            if secretMissing { return "Type the password." }
        case .local:
            if isDevelopmentFolder { return settings.path == nil ? "Type the folder." : nil }
            if settings.volumeID == nil { return "Choose a folder on the drive." }
        }
        return nil
    }

    /// True while the server's key waits for "Trust this server".
    var needsTrust: Bool {
        if case .needsTrust = phase { return true }
        return false
    }

    /// The SFTP trust line when no test ran in this window: the pinned key, or what to do first.
    var trustLine: String? {
        guard kind == .sftp, hasSavedSecret else { return nil }
        guard let pinnedFingerprint else { return Self.trustFirst }
        return "Server key \(pinnedFingerprint) is trusted. Album stops if this key changes."
    }

    // MARK: - Originals that are only in the saved place

    struct PlaceQuestion: Equatable {
        /// What the engine said: how many originals, and in which place.
        var reason: String
        var place: String
        /// What the user typed.
        var settings: DestinationSettings
    }

    /// "Keep the place": the form shows the saved place again.
    func keepPlace(saved: DestinationSettings?) {
        question = nil
        close(saved: saved)
    }

    /// "Change anyway": the originals that only the saved place has are lost with it.
    func changeAnyway(engine: any RollEngineAPI, saved: @escaping @MainActor () -> Void = {}) {
        guard let question, phase != .working else { return }
        self.question = nil
        save(question.settings, anyway: true, engine: engine, saved: saved)
    }

    // MARK: - Save and test

    /// Before each change: what does the engine have? A helper that is silent now would do the change later, when nobody expects it.
    /// False: the engine has a place here that this form does not know. The form shows that one, and nothing goes over it.
    private func mayChange(_ engine: any RollEngineAPI) async throws -> Bool {
        let setup = try await engine.realSetupState()
        guard saved == nil, let place = SetupCheck.settings(id, in: setup) else { return true }
        phase = .failed("\(place.placeName) is set up already. This is the saved place. Nothing changed.")
        secret = ""
        fill(from: place)
        return false
    }

    /// Saves the destination, then tests it. `saved` runs after the engine saved it.
    func test(engine: any RollEngineAPI, saved: @escaping @MainActor () -> Void = {}) {
        guard problem == nil, phase != .working else { return }
        guard !readsOnly else {
            phase = .working
            return connect(settings, engine: engine, saved: saved)
        }
        save(settings, anyway: false, engine: engine, saved: saved)
    }

    private func save(
        _ settings: DestinationSettings, anyway: Bool, engine: any RollEngineAPI, saved: @escaping @MainActor () -> Void
    ) {
        phase = .working
        let secret = secret.isEmpty ? nil : secret
        Task {
            do {
                guard try await mayChange(engine) else { return }
                try await engine.saveDestination(settings, secret: secret, anyway: anyway)
                self.secret = ""
                self.saved = settings
                saved()
                let result = try await engine.testDestination(id: settings.id)
                show(result, settings: settings)
                saved()
            } catch let error as EngineError {
                guard case .originalsOnlyThere(_, let place) = error else {
                    phase = .failed(error.localizedDescription)
                    return
                }
                phase = .idle
                question = PlaceQuestion(reason: error.localizedDescription, place: place, settings: settings)
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// "Trust this server": pins the key that the last test showed, for the settings that were tested,
    /// then tests again (now with the password).
    func trust(engine: any RollEngineAPI, saved: @escaping @MainActor () -> Void = {}) {
        guard case .needsTrust(_, _, let key, let tested) = phase else { return }
        guard settings == tested else {
            phase = .failed(Self.settingsChanged)
            return
        }
        phase = .working
        var trusted = tested
        trusted.hostKey = key
        guard !readsOnly else { return connect(trusted, engine: engine, saved: saved) }
        Task {
            do {
                guard try await mayChange(engine) else { return }
                try await engine.saveDestination(trusted, secret: nil)
                saved()
                let result = try await engine.testDestination(id: trusted.id)
                show(result, settings: trusted)
                saved()
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// The typed password stays until the place works: after the question about the server's key it is needed again.
    private func connect(_ settings: DestinationSettings, engine: any RollEngineAPI, saved: @escaping @MainActor () -> Void) {
        let secret = secret.isEmpty ? nil : secret
        Task {
            do {
                guard try await mayChange(engine) else { return }
                let result = try await engine.connectBackupPlace(settings, secret: secret)
                if result.ok {
                    self.secret = ""
                    self.saved = settings
                }
                show(result, settings: settings)
                saved()
            } catch {
                phase = .failed(RecoveryTexts.problem(error))
            }
        }
    }

    /// "Remove": this Mac forgets the place, and the form is empty again. Nothing in the place changes.
    func remove(engine: any RollEngineAPI, removed: @escaping @MainActor () -> Void = {}) {
        guard isSaved, phase != .working else { return }
        phase = .working
        Task {
            do {
                _ = try await engine.realSetupState()
                try await engine.removeBackupPlace(id: id)
                empty()
                wasRemoved = true
                removed()
            } catch {
                phase = .failed(RecoveryTexts.problem(error))
            }
        }
    }

    /// The place can be one line: no typed text goes out of sight, and no answer or server key waits for the user.
    var canFold: Bool {
        let needsKey = isSaved && kind == .sftp && pinnedFingerprint == nil
        return phase == .idle && !needsKey && !isChanged
    }

    /// "Close": back to what is saved, as the engine has it now. A place that was never saved is empty again.
    func close(saved: DestinationSettings?) {
        phase = .idle
        secret = ""
        if let saved = saved ?? self.saved { fill(from: saved) } else { empty() }
    }

    private func empty() {
        saved = nil
        kind = firstKind
        (host, port, username, path, bucket, accessKeyID, secret) = ("", "", "", "", "", "", "")
        (volumeID, volumeName, lock, readsBack, suggestsReading, pinnedFingerprint) = (nil, nil, nil, nil, false, nil)
        choose(Provider.ovh)
    }

    /// What is typed is not what is saved. In a form without a saved place: something is typed. What Album filled in for a
    /// provider does not count.
    var isChanged: Bool {
        guard let saved else {
            return volumeID != nil || (endpoint, region) != Self.address(of: provider)
                || [host, port, username, path, bucket, accessKeyID, secret].contains { !$0.isEmpty }
        }
        return !secret.isEmpty || settings != DestinationForm(id: id, kind: saved.kind, saved: saved).settings
    }

    private func show(_ result: DestinationTestResult, settings: DestinationSettings) {
        if let key = result.presentedHostKey, let fingerprint = result.hostKeyFingerprint {
            pinnedFingerprint = nil
            phase = .needsTrust(message: result.message, fingerprint: fingerprint, key: key, tested: settings)
            return
        }
        if settings.kind == .sftp { pinnedFingerprint = result.hostKeyFingerprint }
        guard result.ok else {
            phase = .failed(result.message)
            return
        }
        if let isOn = result.deleteLock { lock = (bucketAddress, isOn) }
        readsBack = result.verifiesByReading ?? readsBack
        // The engine saved what the test found out, so it is no change of the user.
        if var known = saved {
            known.deleteLock = result.deleteLock ?? known.deleteLock
            known.verifiesByReading = result.verifiesByReading ?? known.verifiesByReading
            saved = known
        }
        suggestsReading = result.suggestsReading
        phase = .connected(message: result.message, fingerprint: settings.kind == .sftp ? result.hostKeyFingerprint : nil)
    }
}
