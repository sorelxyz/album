import AppKit
import FileProvider
import os

/// The Finder folder: the read-only File Provider domain "Roll" served by the `RollFinder` extension, which
/// reads through RollHelper. The app adds it at launch in helper mode only (`AppEnvironment.registerFinderFolder`).
enum FinderDomain {
    static let identifier = NSFileProviderDomainIdentifier("app.roll.library")
    static let displayName = "Album"

    static let addFailed = "Album could not add its folder to Finder."
    static let openFailed = "Album could not open its folder in Finder. Look for it under Locations in Finder's sidebar."
    /// The user (or macOS) has not turned on Roll's File Provider extension (`NSFileProviderError.domainDisabled`).
    static let disabledMessage = "Turn on Album in System Settings → General → Login Items & Extensions → File Providers."
    /// System Settings → General → Login Items & Extensions. The app only opens the pane; it never changes it.
    static let extensionSettingsURL = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!

    /// The words for a File Provider failure: `disabledMessage` when the domain is turned off, else `fallback`.
    static func problem(for error: any Error, fallback: String) -> String {
        isDisabled(error) ? disabledMessage : fallback
    }

    /// `NSFileProviderError.domainDisabled` (-2011).
    static func isDisabled(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == NSFileProviderErrorDomain && error.code == NSFileProviderError.Code.domainDisabled.rawValue
    }

    /// Opens System Settings at Login Items & Extensions (the user turns Roll on under File Providers).
    @MainActor
    static func openExtensionSettings() {
        NSWorkspace.shared.open(extensionSettingsURL)
    }

    private static let log = Logger(subsystem: "app.roll.Roll", category: "finder")

    static func makeDomain() -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(identifier: identifier, displayName: displayName)
        // Read-only: nothing goes to a Trash of the domain.
        domain.supportsSyncingTrash = false
        return domain
    }

    /// Adds the domain (again: adding an existing domain only updates it). Nil when it worked, else the problem
    /// (`disabledMessage` while the user has not turned the extension on).
    static func add() async -> String? {
        do {
            try await NSFileProviderManager.add(makeDomain())
            log.notice("Finder folder domain \(identifier.rawValue, privacy: .public) is added.")
        } catch {
            log.error("Adding the Finder folder failed: \(error.localizedDescription, privacy: .public)")
            return problem(for: error, fallback: addFailed)
        }
        if let domains = try? await NSFileProviderManager.domains(),
           let domain = domains.first(where: { $0.identifier == identifier }), !domain.userEnabled {
            log.notice("The Finder folder is added but turned off in System Settings.")
            return disabledMessage
        }
        return nil
    }

    /// Tells the extension that the library changed: it compares the helper's change token and lists again.
    /// Returns `disabledMessage` when the domain is turned off, else nil.
    @discardableResult
    static func signalChanges() async -> String? {
        guard let manager = NSFileProviderManager(for: makeDomain()) else { return nil }
        do {
            try await manager.signalEnumerator(for: .workingSet)
            return nil
        } catch {
            log.error("Signalling the Finder folder failed: \(error.localizedDescription, privacy: .public)")
            return isDisabled(error) ? disabledMessage : nil
        }
    }

    /// Opens the domain's root in Finder. Nil when it worked, else the problem.
    @MainActor
    static func open() async -> String? {
        guard let manager = NSFileProviderManager(for: makeDomain()) else { return openFailed }
        do {
            let url = try await manager.getUserVisibleURL(for: .rootContainer)
            guard NSWorkspace.shared.open(url) else { return openFailed }
            return nil
        } catch {
            log.error("Opening the Finder folder failed: \(error.localizedDescription, privacy: .public)")
            return problem(for: error, fallback: openFailed)
        }
    }
}
