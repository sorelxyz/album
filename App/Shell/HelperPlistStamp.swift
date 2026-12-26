import CryptoKit
import Foundation

/// launchd keeps the helper's plist from the time the app registered it: a new `MachServices` entry (the Finder
/// service) or any other change in an updated app reaches launchd only through a new registration. The app keeps
/// the SHA-256 of the plist it last registered; when the bundled plist differs, it registers the agent again once.
enum HelperPlistStamp {
    static let defaultsKey = "helperPlistStamp"

    /// The bundled plist of the helper (`Contents/Library/LaunchAgents/<name>`).
    static func bundledPlist(in bundle: Bundle = .main) -> URL {
        bundle.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(EngineSelection.helperPlistName)")
    }

    /// The SHA-256 (hex) of the plist's bytes; nil when it cannot be read.
    static func stamp(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// True when an enabled registration was made from another plist (or from a build before the stamp existed).
    static func needsNewRegistration(state: EngineSelection.HelperState, stored: String?, current: String?) -> Bool {
        guard state == .enabled, let current else { return false }
        return stored != current
    }

    /// What the launch did about a changed plist.
    enum Renewal: Equatable, Sendable {
        /// The registration already came from the bundled plist (or there is none to renew).
        case notNeeded
        /// The old registration is gone; `register` makes the new one.
        case unregistered
        /// The old registration stays: the stamp is not saved, so the next launch tries again.
        case unregisterFailed
    }

    /// Saves the bundled plist's stamp only when launchd has a registration from it: none was needed, or the old one
    /// was removed and the new one is enabled (or waits for approval).
    static func shouldStore(after renewal: Renewal, state: EngineSelection.HelperState) -> Bool {
        renewal != .unregisterFailed && (state == .enabled || state == .requiresApproval)
    }
}
