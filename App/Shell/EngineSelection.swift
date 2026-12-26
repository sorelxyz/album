import Foundation
import os
import RollCrypto
import RollEngine
import ServiceManagement

/// Which engine the app talks to, and how it gets there.
///
/// - `ROLL_PREVIEW=1`, Debug builds only: `PreviewEngine` (fake data; a sample library with `ROLL_DEV_CATALOG`).
/// - A build signed with a team (`RollTeamID` in Info.plist, from `DEVELOPMENT_TEAM`, equal to the
///   team in the app's own signature): the engine runs in `RollHelper`, a launch agent registered
///   with `SMAppService`, and the app uses `XPCEngineClient`. When macOS asks the user to allow the
///   helper first (`.requiresApproval`), the app still uses the client and shows a banner that opens
///   Login Items; it never starts a second engine meanwhile.
/// - Otherwise (ad-hoc builds, no team): an in-process `Engine`. The helper is then unregistered,
///   so the catalog never has two writers.
///
/// Debug builds only: `ROLL_APP_SUPPORT=<folder>` puts the in-process engine's data (config,
/// catalog, staging; the library in `<folder>/Roll Library` unless its config says otherwise) in
/// that folder and its keys under the keychain service `app.roll.keys.dev`. It is ignored in
/// Release builds and in helper mode.
///
/// When the real engine cannot start, the app gets `UnavailableEngine`: the reason as "attention",
/// no cards, nothing safe. It never falls back to the preview's fake data.
enum EngineSelection {
    enum Mode: Equatable, Sendable {
        case preview
        case helper
        case inProcess
        /// The engine could not start (`UnavailableEngine`).
        case unavailable
    }

    /// The state of the helper's registration, as far as the choice needs it.
    enum HelperState: Equatable, Sendable {
        case enabled
        case requiresApproval
        case notRegistered
        /// Registration failed or the plist is missing from the bundle.
        case unavailable
    }

    static let helperPlistName = "app.roll.Roll.Helper.plist"
    static let teamIDInfoKey = "RollTeamID"
    static let devKeychainService = "app.roll.keys.dev"
    private static let log = Logger(subsystem: "app.roll.Roll", category: "engine")

    /// The team the helper may use: the Info.plist team when it is a valid team id and the app's
    /// own signature has the same team. Nil otherwise (ad-hoc builds, an unset `DEVELOPMENT_TEAM`).
    static func team(infoPlistTeamID: String?, signatureTeamID: String?) -> String? {
        guard let declared = infoPlistTeamID?.trimmingCharacters(in: .whitespaces), RollXPC.isValidTeamID(declared),
              declared == signatureTeamID
        else { return nil }
        return declared
    }

    /// The mode for these facts. `helper` is the state after `register()` was tried.
    /// `ROLL_PREVIEW` acts only in Debug builds: a Release build never shows fake "safe" data.
    static func mode(environment: [String: String], isDebug: Bool, team: String?, helper: HelperState) -> Mode {
        if isDebug, environment["ROLL_PREVIEW"] == "1" { return .preview }
        guard team != nil else { return .inProcess }
        switch helper {
        case .enabled, .requiresApproval: return .helper
        case .notRegistered, .unavailable: return .inProcess
        }
    }

    /// The dev data folder from `ROLL_APP_SUPPORT`, in Debug builds only.
    static func devAppSupport(environment: [String: String], isDebug: Bool) -> URL? {
        guard isDebug, let path = environment["ROLL_APP_SUPPORT"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
    }

    static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// What `make()` built.
    struct Choice {
        var engine: any RollEngineAPI
        var mode: Mode
        /// The helper waits for the user's approval in System Settings → Login Items.
        var helperNeedsApproval: Bool
        /// The in-process engine runs on the `ROLL_APP_SUPPORT` folder (Debug only).
        var devDataFolder: URL?
    }

    /// Builds the engine for this launch. Never leaves both a helper and an in-process engine running.
    @MainActor
    static func make(environment: [String: String] = ProcessInfo.processInfo.environment) async -> Choice {
        if isDebugBuild, environment["ROLL_PREVIEW"] == "1" {
            log.notice("Engine mode: preview (ROLL_PREVIEW=1)")
            let engine = PreviewEngine(library: await PreviewLibrary.forUIWork(environment: environment))
            return Choice(engine: engine, mode: .preview, helperNeedsApproval: false, devDataFolder: nil)
        }
        let declared = Bundle.main.object(forInfoDictionaryKey: teamIDInfoKey) as? String
        let signature = RollXPC.ownTeamID()
        let team = team(infoPlistTeamID: declared, signatureTeamID: signature)
        let service = SMAppService.agent(plistName: helperPlistName)

        var helper = HelperState.notRegistered
        if let team {
            if devAppSupport(environment: environment, isDebug: isDebugBuild) != nil {
                log.notice("ROLL_APP_SUPPORT is ignored: the engine runs in the helper (team \(team, privacy: .public)).")
            }
            let renewal = await unregisterIfPlistChanged(service)
            helper = register(service)
            if HelperPlistStamp.shouldStore(after: renewal, state: helper) {
                UserDefaults.standard.set(
                    HelperPlistStamp.stamp(of: HelperPlistStamp.bundledPlist()), forKey: HelperPlistStamp.defaultsKey)
            }
            let mode = mode(environment: environment, isDebug: isDebugBuild, team: team, helper: helper)
            if mode == .helper {
                log.notice("Engine mode: helper over XPC (team \(team, privacy: .public), approval needed: \(helper == .requiresApproval, privacy: .public))")
                let client = XPCEngineClient(
                    catalogPath: EngineConfig.defaultCatalogPath, helperRequirement: RollXPC.helperRequirement(teamID: team))
                return Choice(
                    engine: client, mode: .helper, helperNeedsApproval: helper == .requiresApproval, devDataFolder: nil)
            }
            log.error("The helper could not be registered; the engine runs in the app.")
        } else {
            log.notice("No team id (RollTeamID \(declared ?? "nil", privacy: .public), signature \(signature ?? "ad hoc", privacy: .public)): the helper is not used.")
        }

        // In-process: the helper must not run next to this engine.
        guard await unregisterIfNeeded(service) else {
            let reason = "Album could not start its backup engine: the background helper is still registered and "
                + "could not be removed. Remove Album in System Settings → General → Login Items, then open it again."
            log.fault("\(reason, privacy: .public)")
            return unavailable(reason)
        }
        let dev = devAppSupport(environment: environment, isDebug: isDebugBuild)
        do {
            let engine = try makeInProcessEngine(devAppSupport: dev)
            await engine.start()
            log.notice("Engine mode: in-process\(dev.map { " (dev data in \($0.path))" } ?? "", privacy: .public)")
            return Choice(engine: engine, mode: .inProcess, helperNeedsApproval: false, devDataFolder: dev)
        } catch {
            // A config that exists but cannot be read is never replaced, and nothing fake is shown.
            let reason = failureReason(error)
            log.fault("\(reason, privacy: .public)")
            return unavailable(reason)
        }
    }

    /// The reason the failure-only engine shows when the in-process engine cannot start.
    static func failureReason(_ error: any Error) -> String {
        if (error as? EngineError) == .engineAlreadyRunning {
            return "Another copy of Album is running. Quit the other copy, then open this one again. "
                + "Nothing is imported, backed up or deleted here until then."
        }
        return "Album could not start its backup engine: \(error.localizedDescription) "
            + "Nothing is imported, backed up or deleted until this is fixed."
    }

    private static func unavailable(_ reason: String) -> Choice {
        Choice(engine: UnavailableEngine(reason: reason), mode: .unavailable, helperNeedsApproval: false, devDataFolder: nil)
    }

    static func makeInProcessEngine(devAppSupport: URL?) throws -> Engine {
        guard let dev = devAppSupport else {
            return try Engine(config: EngineConfig.loadDefault(), keyVault: KeyVault.forThisProcess())
        }
        let configURL = dev.appendingPathComponent("config.json")
        let config = FileManager.default.fileExists(atPath: configURL.path)
            ? try EngineConfig.load(from: configURL)
            : EngineConfig(appSupport: dev, libraryRoot: dev.appendingPathComponent("Roll Library", isDirectory: true))
        // The config's own folders win, but it must live in the dev folder.
        var adjusted = config
        adjusted.appSupport = dev
        return try Engine(config: adjusted, keyVault: KeyVault.forThisProcess(service: devKeychainService))
    }

    /// Unregisters an enabled helper whose registration came from another plist (`HelperPlistStamp`), so that
    /// `register` gives launchd the bundled one (for example a new Mach service). The helper restarts with it.
    private static func unregisterIfPlistChanged(_ service: SMAppService) async -> HelperPlistStamp.Renewal {
        let current = HelperPlistStamp.stamp(of: HelperPlistStamp.bundledPlist())
        let stored = UserDefaults.standard.string(forKey: HelperPlistStamp.defaultsKey)
        guard HelperPlistStamp.needsNewRegistration(state: state(of: service), stored: stored, current: current) else {
            return .notNeeded
        }
        log.notice("The helper's plist changed since it was registered: registering it again.")
        do {
            try await service.unregister()
            return .unregistered
        } catch {
            log.error("Unregistering the helper for its new plist failed: \(error.localizedDescription, privacy: .public)")
            return .unregisterFailed
        }
    }

    /// Registers the helper when it is not enabled yet, and reports its state.
    private static func register(_ service: SMAppService) -> HelperState {
        switch service.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound, .notRegistered: break
        @unknown default: break
        }
        do {
            try service.register()
        } catch {
            log.error("SMAppService register failed: \(error.localizedDescription, privacy: .public)")
        }
        return state(of: service)
    }

    static func state(of service: SMAppService) -> HelperState {
        switch service.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered: .notRegistered
        case .notFound: .unavailable
        @unknown default: .unavailable
        }
    }

    /// The helper's current state (the approval banner polls this).
    static func helperState() -> HelperState {
        state(of: SMAppService.agent(plistName: helperPlistName))
    }

    /// Unregisters the helper when it is registered. False when it stays registered.
    private static func unregisterIfNeeded(_ service: SMAppService) async -> Bool {
        switch service.status {
        case .enabled, .requiresApproval:
            do {
                try await service.unregister()
                log.notice("Unregistered the helper: the engine runs in the app.")
                return true
            } catch {
                log.error("Could not unregister the helper: \(error.localizedDescription, privacy: .public)")
                return service.status != .enabled && service.status != .requiresApproval
            }
        default:
            return true
        }
    }

    /// Opens System Settings → General → Login Items.
    static func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
