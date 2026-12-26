import Foundation

/// The engine's settings, saved as `config.json` in the app-support folder. Secrets are not here:
/// destination passwords and keys are in the keychain.
public struct EngineConfig: Codable, Sendable, Hashable {
    /// `~/Library/Application Support/Roll/`: `catalog.sqlite`, `thumbs/`, `staging/`, `config.json`.
    public var appSupport: URL
    /// `~/Pictures/Roll Library/`: originals as `YYYY/MM/<originalName>`.
    public var libraryRoot: URL
    /// The age recipients (`age1…`) every object is encrypted to: the daily and the recovery recipient.
    public var recipients: [String]
    public var destinations: [DestinationSettings]
    /// Only cards of these camera models are offered for import. Empty: every camera.
    public var allowedCameraModels: [String] = []
    /// "Keep originals up to": the limit in bytes for the space rule. Nil (the default): "Keep all originals".
    public var originalsLimit: Int64?
    /// The rule of Album 2, always off. An Album 2 that reads `true` here removes originals after `keepLocalDays` and asks
    /// no place, so this version never writes that, whatever is in the file.
    public let evictionEnabled = false
    /// The numbers of that rule. They stay in the file as they were and mean nothing any more.
    public var keepLocalDays: Int = 30
    public var localCacheBytes: Int64 = 100 << 30
    /// The user paused uploads ("Pause uploads"); kept until "Resume uploads". Copies to the Mac go on.
    public var uploadsPaused: Bool = false
    /// The public storage for shared albums. Its secret key is in the keychain.
    public var shareStorage: ShareStorageSettings?

    public init(
        appSupport: URL, libraryRoot: URL, recipients: [String] = [], destinations: [DestinationSettings] = [],
        allowedCameraModels: [String] = [], originalsLimit: Int64? = nil
    ) {
        self.appSupport = appSupport
        self.libraryRoot = libraryRoot
        self.recipients = recipients
        self.destinations = destinations
        self.allowedCameraModels = allowedCameraModels
        self.originalsLimit = originalsLimit
    }

    private static let formerDefaultCameraModels = ["DC-S5M2X"]

    enum CodingKeys: String, CodingKey {
        case appSupport, libraryRoot, recipients, destinations, allowedCameraModels, keepLocalDays, localCacheBytes
        case evictionEnabled, originalsLimit
        case uploadsPaused
        case shareStorage
    }

    /// Fields added after the first release decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appSupport = try c.decode(URL.self, forKey: .appSupport)
        libraryRoot = try c.decode(URL.self, forKey: .libraryRoot)
        recipients = try c.decodeIfPresent([String].self, forKey: .recipients) ?? []
        destinations = try c.decodeIfPresent([DestinationSettings].self, forKey: .destinations) ?? []
        let models = try c.decodeIfPresent([String].self, forKey: .allowedCameraModels) ?? []
        // The first releases took one camera and saved it, not as a choice of the user. Any other list is one.
        allowedCameraModels = models == Self.formerDefaultCameraModels ? [] : models
        keepLocalDays = try c.decodeIfPresent(Int.self, forKey: .keepLocalDays) ?? 30
        localCacheBytes = try c.decodeIfPresent(Int64.self, forKey: .localCacheBytes) ?? 100 << 30
        originalsLimit = try c.decodeIfPresent(Int64.self, forKey: .originalsLimit).flatMap { $0 >= 0 ? $0 : nil }
        uploadsPaused = try c.decodeIfPresent(Bool.self, forKey: .uploadsPaused) ?? false
        shareStorage = try c.decodeIfPresent(ShareStorageSettings.self, forKey: .shareStorage)
    }

    // MARK: - Files

    public static func load(from url: URL) throws -> EngineConfig {
        try JSONDecoder().decode(EngineConfig.self, from: Data(contentsOf: url))
    }

    /// Writes the config atomically (temporary file, then rename).
    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    /// `~/Library/Application Support/Roll/config.json`.
    public static var defaultURL: URL {
        defaultAppSupport.appendingPathComponent("config.json", isDirectory: false)
    }

    public static var defaultAppSupport: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Roll", isDirectory: true)
    }

    public static var defaultLibraryRoot: URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures")
        return pictures.appendingPathComponent("Roll Library", isDirectory: true)
    }

    /// The default catalog path, which the app opens read-only.
    public static var defaultCatalogPath: URL {
        defaultAppSupport.appendingPathComponent("catalog.sqlite", isDirectory: false)
    }

    /// A config with the default folders, no keys and no destinations.
    public static func makeDefault() -> EngineConfig {
        EngineConfig(appSupport: defaultAppSupport, libraryRoot: defaultLibraryRoot)
    }

    /// The saved config at `defaultURL`, or the default config when none is saved yet.
    /// A config file that exists but cannot be read throws, so it is never overwritten by mistake.
    public static func loadDefault() throws -> EngineConfig {
        guard FileManager.default.fileExists(atPath: defaultURL.path) else { return makeDefault() }
        return try load(from: defaultURL)
    }

    /// Turns the rule of Album 2 off in a file that has it on (`evictionEnabled`). Everything else in it stays.
    static func turnOffOldRule(at url: URL) {
        struct OldRule: Decodable { var evictionEnabled: Bool? }
        guard let data = try? Data(contentsOf: url),
              (try? JSONDecoder().decode(OldRule.self, from: data))?.evictionEnabled == true
        else { return }
        try? load(from: url).save(to: url)
    }

    // MARK: - Derived paths

    var configURL: URL { appSupport.appendingPathComponent("config.json", isDirectory: false) }
    var catalogURL: URL { appSupport.appendingPathComponent("catalog.sqlite", isDirectory: false) }
    var stagingURL: URL { appSupport.appendingPathComponent("staging", isDirectory: true) }
    var thumbsURL: URL { appSupport.appendingPathComponent("thumbs", isDirectory: true) }
    var restoredURL: URL { appSupport.appendingPathComponent("restored", isDirectory: true) }
    /// Files of shared albums on their way to the public storage. Emptied at every start.
    var sharesURL: URL { appSupport.appendingPathComponent("shares", isDirectory: true) }
    var stateURL: URL { appSupport.appendingPathComponent("engine-state.json", isDirectory: false) }
    /// `flock` target of `EngineLock`: one engine per app-support folder.
    var engineLockURL: URL { appSupport.appendingPathComponent("engine.lock", isDirectory: false) }
    /// The passphrase-wrapped daily identity. It is kept (not in staging) so that a destination added
    /// later also gets `keys/daily-identity-<hash>.age`.
    var wrappedKeyURL: URL { appSupport.appendingPathComponent("daily-identity.age", isDirectory: false) }
    /// The wrapped daily identity of keys that are not confirmed yet (see `Engine.setupKeys`).
    var pendingWrappedKeyURL: URL { appSupport.appendingPathComponent("daily-identity.pending.age", isDirectory: false) }
}
