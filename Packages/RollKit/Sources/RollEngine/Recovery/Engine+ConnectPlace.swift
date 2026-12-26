import Foundation
import os
import RollSync

// MARK: - The places of a recovery

/// The page that asks where the backup is. A person who types a wrong folder there must not get a new one, so its test only
/// reads, and only a place that works is saved. The full test (`testDestination`) can write; it runs when the library is
/// back (`testPlacesSoon`).
extension Engine {
    private static let placeLog = Logger(subsystem: "app.roll.Roll", category: "recovery")

    public func connectBackupPlace(_ d: DestinationSettings, secret: String?) async throws -> DestinationTestResult {
        var settings = d
        settings.id = d.id.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.validate(settings)
        try refuseShareStorage(settings)
        let result = try await withDestinationsLockHeld {
            let old = currentConfig.destinations.first { $0.id == settings.id }
            settings.keepHostKey(of: old)
            _ = try await preparePlace(settings, makesFolder: false)
            let password: String?
            do {
                password = try secret ?? (old == nil ? nil : savedSecret(settings))
            } catch {
                return DestinationTestResult(ok: false, message: Self.secretReadMessage(destinationID: settings.id))
            }
            let destination = makeDestination(settings, secret: password)
            defer { (destination as? any ConnectionKeeping)?.closeIdleConnections() }
            do {
                if !settings.isTrusted { return try await askForTrust(destination) }
                try await look(in: destination, readsFile: settings.isReadableAtOnce)
            } catch {
                Self.placeLog.error("The test of a backup place failed: \(String(describing: error), privacy: .private)")
                return DestinationTestResult(ok: false, message: PlaceWords.problem(error, in: settings))
            }
            try await saveDestinationLocked(settings, secret: secret, makesFolder: false)
            return DestinationTestResult(
                ok: true, message: "Connected.",
                hostKeyFingerprint: settings.hostKey.flatMap { HostKeyFingerprint.sha256(openSSHPublicKey: $0) })
        }
        if result.ok { reconcileSoon() }
        publishSoon()
        return result
    }

    /// Connects, looks for keys, and reads one of them when there is one. Makes nothing in the place. A file in a cold
    /// archive cannot be read now, so there the list is enough.
    private func look(in destination: any Destination, readsFile: Bool) async throws {
        let scratch = try makeRecoveryFolder("connect")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let timings = engineHooks.watchdog
        try await Watchdog.value(timings, progressBased: false) { _ in
            let hasFolder = switch destination {
            case let server as any RootChecking: try await server.rootExists()
            case let drive as DriveDestination: try await drive.hasFolder()
            default: true
            }
            guard hasFolder else { throw NoSuchFolder() }
            guard let key = try await KeyGuard.keyFiles(on: destination).first, readsFile else { return }
            try await destination.download(key: key, to: scratch.appendingPathComponent("key.age"), progress: { _ in })
        }
    }

    public func removeBackupPlace(id: String) async throws {
        try await withDestinationsLockHeld {
            let isFree = try currentConfig.recipients.isEmpty && !isSettingUpKeys && !isLoadingLibrary && !catalog.hasAssets()
            guard isFree else {
                throw EngineError.invalidDestination("The library on this Mac uses this place. You can change it in Settings.")
            }
            try await forgetDestinationLocked(id: id)
        }
        publishSoon()
    }

    /// After a recovery the places are for backups too: each one gets the full test, and a problem shows as for any other.
    func testPlacesSoon() {
        recovery.placeTests?.cancel()
        recovery.placeTests = Task {
            for id in currentConfig.destinations.map(\.id) {
                guard !Task.isCancelled else { return }
                _ = try? await testDestination(id: id)
            }
        }
    }
}

/// The folder that the user typed is not in the place.
struct NoSuchFolder: Error {}

/// Why a test of a place did not work, for a person who only wants the library back: what to look at, and no technical words.
/// Those go to the log.
enum PlaceWords {
    static func problem(_ error: any Error, in settings: DestinationSettings) -> String {
        let isServer = settings.kind == .sftp
        return switch error {
        case is NoSuchFolder: "There is no folder with this name. Check the name."
        case DestinationError.notConnected(let name): "Connect \(name), then try again."
        case DestinationError.authenticationFailed, DestinationError.accessDenied:
            isServer
                ? "The server refused the user name or the password. Check both."
                : "The storage refused the access key or the secret key. Check both."
        case DestinationError.serverNotTrusted, DestinationError.serverKeyChanged: error.localizedDescription
        case DestinationError.misconfigured(let detail) where detail.hasPrefix("NoSuchBucket"):
            "There is no bucket with this name. Check the name and the region."
        case DestinationError.misconfigured where settings.kind == .s3:
            "The storage did not accept these details. Check the endpoint, the region and the bucket name."
        case DestinationError.misconfigured where isServer:
            "The server did not let Album read this folder. Check the name of the folder."
        default:
            switch settings.kind {
            case .sftp: "The server does not answer. Check its address and your internet connection, then try again."
            case .s3: "The storage does not answer. Check the endpoint and your internet connection, then try again."
            case .local: "Album cannot read this folder. Connect the drive again, then try again."
            }
        }
    }
}
