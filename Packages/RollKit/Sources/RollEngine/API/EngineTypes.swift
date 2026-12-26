import Foundation
import RollCore
import RollSync

// Value types of the engine API. Every type here is Sendable, Codable and Hashable
// so that it can cross the XPC boundary as JSON.

public enum EngineEvent: Sendable, Codable, Hashable {
    /// A card was mounted. Sent again with the same `id` when the card's counts change
    /// (after an import or a clean), so the UI replaces the summary it holds.
    case cardInserted(CardSummary)
    case cardRemoved(id: String)
    case importProgress(ImportProgress)
    case backupProgress(BackupProgress)
    case statusChanged(EngineStatus)
    case assetsChanged
    /// The engine wrote these assets' thumbnail files again (an edit, a revert, or stale thumbnails made later),
    /// by content hash. Sent before the `.assetsChanged` of the same change, so the app drops its decoded copies
    /// first.
    case thumbnailsChanged(contentHashes: [String])
    // MARK: - Recovery
    /// The recovery, the active Mac or the keys changed (`recoveryStatus`, `keysStatus`).
    case recoveryChanged
    // MARK: - Sharing
    /// A link was made or changed, or it made progress. Its state is in `shares()`: an event holds no link.
    case sharesChanged
    // MARK: - Space
    /// The limit, the small copies or the originals on this Mac changed (`spaceStatus`).
    case spaceChanged
}

public struct CardSummary: Sendable, Codable, Hashable {
    public var id: String
    public var volumeName: String
    public var cameraModel: String
    public var cameraSerial: String?
    public var newCount: Int
    public var newBytes: Int64
    public var alreadyBackedUpCount: Int
    /// Files on the card that Roll does not import (other names or folders, such as `PRIVATE/AVCHD`);
    /// system files like `.Spotlight-V100` are not counted. The card is not clean while this is above 0.
    public var otherFileCount: Int
    /// Of `alreadyBackedUpCount`: files of photos that the user deleted from the library.
    public var deletedCount: Int

    public init(
        id: String, volumeName: String, cameraModel: String, cameraSerial: String?,
        newCount: Int, newBytes: Int64, alreadyBackedUpCount: Int, otherFileCount: Int = 0, deletedCount: Int = 0
    ) {
        self.id = id
        self.volumeName = volumeName
        self.cameraModel = cameraModel
        self.cameraSerial = cameraSerial
        self.newCount = newCount
        self.newBytes = newBytes
        self.alreadyBackedUpCount = alreadyBackedUpCount
        self.otherFileCount = otherFileCount
        self.deletedCount = deletedCount
    }

    enum CodingKeys: String, CodingKey {
        case id, volumeName, cameraModel, cameraSerial, newCount, newBytes, alreadyBackedUpCount, otherFileCount, deletedCount
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        volumeName = try c.decode(String.self, forKey: .volumeName)
        cameraModel = try c.decode(String.self, forKey: .cameraModel)
        cameraSerial = try c.decodeIfPresent(String.self, forKey: .cameraSerial)
        newCount = try c.decode(Int.self, forKey: .newCount)
        newBytes = try c.decode(Int64.self, forKey: .newBytes)
        alreadyBackedUpCount = try c.decode(Int.self, forKey: .alreadyBackedUpCount)
        otherFileCount = try c.decodeIfPresent(Int.self, forKey: .otherFileCount) ?? 0
        deletedCount = try c.decodeIfPresent(Int.self, forKey: .deletedCount) ?? 0
    }
}

/// Where a photo is that the user deleted. Its file is not imported again.
public enum DeletedPhoto: String, Sendable, Codable, Hashable {
    case inRecentlyDeleted, forGood
}

public struct ReviewItem: Sendable, Codable, Hashable {
    public var id: String
    public var fileName: String
    public var kind: MediaKind
    public var captureDate: Date?
    public var byteSize: Int64
    /// The engine knows this photo: it is in the library, or the user deleted it (`deleted`).
    public var alreadyBackedUp: Bool
    public var deleted: DeletedPhoto?

    public init(
        id: String, fileName: String, kind: MediaKind, captureDate: Date?,
        byteSize: Int64, alreadyBackedUp: Bool, deleted: DeletedPhoto? = nil
    ) {
        self.id = id
        self.fileName = fileName
        self.kind = kind
        self.captureDate = captureDate
        self.byteSize = byteSize
        self.alreadyBackedUp = alreadyBackedUp
        self.deleted = deleted
    }
}

/// What the edit panel needs to know about an opened original (`reviewEditSource`).
public struct EditSourceInfo: Sendable, Codable, Hashable {
    public var isRAW: Bool
    /// The size of the full render, in pixels, after orientation.
    public var width: Double
    public var height: Double
    public var asShotTemperature: Double?
    public var asShotTint: Double?
    public var supportsLensCorrection: Bool
    /// The system's enhanced RAW decoder can open it (macOS 27).
    public var supportsEnhanced: Bool

    public init(
        isRAW: Bool, width: Double, height: Double, asShotTemperature: Double?, asShotTint: Double?,
        supportsLensCorrection: Bool, supportsEnhanced: Bool = false
    ) {
        self.isRAW = isRAW
        self.width = width
        self.height = height
        self.asShotTemperature = asShotTemperature
        self.asShotTint = asShotTint
        self.supportsLensCorrection = supportsLensCorrection
        self.supportsEnhanced = supportsEnhanced
    }

    /// An engine from before `supportsEnhanced` does not send it.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isRAW = try c.decode(Bool.self, forKey: .isRAW)
        width = try c.decode(Double.self, forKey: .width)
        height = try c.decode(Double.self, forKey: .height)
        asShotTemperature = try c.decodeIfPresent(Double.self, forKey: .asShotTemperature)
        asShotTint = try c.decodeIfPresent(Double.self, forKey: .asShotTint)
        supportsLensCorrection = try c.decode(Bool.self, forKey: .supportsLensCorrection)
        supportsEnhanced = try c.decodeIfPresent(Bool.self, forKey: .supportsEnhanced) ?? false
    }
}

public struct ReviewDecision: Sendable, Codable, Hashable {
    public var itemID: String
    public var keep: Bool
    public var collections: [String]

    public init(itemID: String, keep: Bool, collections: [String] = []) {
        self.itemID = itemID
        self.keep = keep
        self.collections = collections
    }
}

public struct ImportProgress: Sendable, Codable, Hashable {
    /// The import: the card id of a card import, or the id `startFileImport` returned for dropped files.
    public var cardID: String
    /// Files done (imported, found in Roll already, or failed). In the last event of a cancelled import, the
    /// files that are in Roll.
    public var copied: Int
    /// Files to import. In the last event of a cancelled import, the files done before the cancel.
    public var total: Int
    public var bytesCopied: Int64
    public var bytesTotal: Int64
    public var currentFile: String?
    // MARK: - Import cancel and drag-in
    /// Dropped files skipped because the engine knows their content.
    public var duplicates: Int
    /// Of `duplicates`: files of photos that are in Recently Deleted, and of photos that the user deleted for good.
    public var inRecentlyDeleted: Int
    public var deletedForGood: Int
    /// Dropped files that are not photos or videos Roll imports (not in `total`).
    public var unsupported: Int
    /// Dropped items Roll cannot read (privacy settings or permissions; not in `total`).
    public var unreadable: Int
    /// True in the last event of an import: nothing is copied to this Mac any more, nothing is left to cancel.
    public var finished: Bool
    /// True when the user cancelled the import (with `finished`).
    public var cancelled: Bool

    public init(
        cardID: String, copied: Int, total: Int, bytesCopied: Int64, bytesTotal: Int64,
        currentFile: String?, duplicates: Int = 0, inRecentlyDeleted: Int = 0, deletedForGood: Int = 0, unsupported: Int = 0,
        unreadable: Int = 0, finished: Bool = false, cancelled: Bool = false
    ) {
        self.cardID = cardID
        self.copied = copied
        self.total = total
        self.bytesCopied = bytesCopied
        self.bytesTotal = bytesTotal
        self.currentFile = currentFile
        self.duplicates = duplicates
        self.inRecentlyDeleted = inRecentlyDeleted
        self.deletedForGood = deletedForGood
        self.unsupported = unsupported
        self.unreadable = unreadable
        self.finished = finished
        self.cancelled = cancelled
    }

    /// The id of the import (`cardID`, which is also the id of an import of dropped files).
    public var importID: String { cardID }

    enum CodingKeys: String, CodingKey {
        case cardID, copied, total, bytesCopied, bytesTotal, currentFile, duplicates, unsupported, unreadable, finished
        case cancelled, inRecentlyDeleted, deletedForGood
    }

    /// The import cancel and drag-in fields are missing in data from an older engine: zero and false.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardID = try c.decode(String.self, forKey: .cardID)
        copied = try c.decode(Int.self, forKey: .copied)
        total = try c.decode(Int.self, forKey: .total)
        bytesCopied = try c.decode(Int64.self, forKey: .bytesCopied)
        bytesTotal = try c.decode(Int64.self, forKey: .bytesTotal)
        currentFile = try c.decodeIfPresent(String.self, forKey: .currentFile)
        duplicates = try c.decodeIfPresent(Int.self, forKey: .duplicates) ?? 0
        inRecentlyDeleted = try c.decodeIfPresent(Int.self, forKey: .inRecentlyDeleted) ?? 0
        deletedForGood = try c.decodeIfPresent(Int.self, forKey: .deletedForGood) ?? 0
        unsupported = try c.decodeIfPresent(Int.self, forKey: .unsupported) ?? 0
        unreadable = try c.decodeIfPresent(Int.self, forKey: .unreadable) ?? 0
        finished = try c.decodeIfPresent(Bool.self, forKey: .finished) ?? false
        cancelled = try c.decodeIfPresent(Bool.self, forKey: .cancelled) ?? false
    }
}

public struct StageProgress: Sendable, Codable, Hashable {
    public var done: Int
    public var total: Int
    public var bytesDone: Int64
    public var bytesTotal: Int64
    public var bytesPerSecond: Double

    public init(done: Int, total: Int, bytesDone: Int64, bytesTotal: Int64, bytesPerSecond: Double) {
        self.done = done
        self.total = total
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.bytesPerSecond = bytesPerSecond
    }

    public static let idle = StageProgress(done: 0, total: 0, bytesDone: 0, bytesTotal: 0, bytesPerSecond: 0)
}

/// The backup state of one file. `local`, `hot` and `cold` are fractions from 0 to 1.
///
/// The fractions are for the progress bars only. `fullyBackedUp` is the one safety flag: true only
/// when the local copy is verified (or the original left this Mac) and the original and its sidecar are verified on every
/// configured destination (the rule of the clean-card gate). A fraction of 1 never means "safe".
public struct FileBackupState: Sendable, Codable, Hashable {
    public var assetID: Int64
    public var fileName: String
    public var local: Double
    public var hot: Double
    public var cold: Double
    public var note: String?
    public var fullyBackedUp: Bool

    public init(
        assetID: Int64, fileName: String, local: Double, hot: Double, cold: Double, note: String?,
        fullyBackedUp: Bool = false
    ) {
        self.assetID = assetID
        self.fileName = fileName
        self.local = local
        self.hot = hot
        self.cold = cold
        self.note = note
        self.fullyBackedUp = fullyBackedUp
    }

    enum CodingKeys: String, CodingKey {
        case assetID, fileName, local, hot, cold, note, fullyBackedUp
    }

    /// `fullyBackedUp` is missing in data from an older engine: it decodes as false (not safe).
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        assetID = try c.decode(Int64.self, forKey: .assetID)
        fileName = try c.decode(String.self, forKey: .fileName)
        local = try c.decode(Double.self, forKey: .local)
        hot = try c.decode(Double.self, forKey: .hot)
        cold = try c.decode(Double.self, forKey: .cold)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        fullyBackedUp = try c.decodeIfPresent(Bool.self, forKey: .fullyBackedUp) ?? false
    }
}

public struct BackupProgress: Sendable, Codable, Hashable {
    public var local: StageProgress
    public var hot: StageProgress
    public var cold: StageProgress
    public var files: [FileBackupState]
    public var pause: PauseReason?
    /// Photos and videos of this backup (`files` lists at most 200 of them), and those that are safe on every
    /// destination.
    public var filesTotal: Int
    public var filesSafe: Int

    /// Without `filesTotal` and `filesSafe`, both are counted from `files`.
    public init(
        local: StageProgress, hot: StageProgress, cold: StageProgress,
        files: [FileBackupState], pause: PauseReason?, filesTotal: Int? = nil, filesSafe: Int? = nil
    ) {
        self.local = local
        self.hot = hot
        self.cold = cold
        self.files = files
        self.pause = pause
        self.filesTotal = filesTotal ?? files.count
        self.filesSafe = filesSafe ?? files.count(where: \.fullyBackedUp)
    }

    enum CodingKeys: String, CodingKey {
        case local, hot, cold, files, pause, filesTotal, filesSafe
    }

    /// The counts are missing in data from an older engine: they come from `files`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            local: try c.decode(StageProgress.self, forKey: .local), hot: try c.decode(StageProgress.self, forKey: .hot),
            cold: try c.decode(StageProgress.self, forKey: .cold), files: try c.decode([FileBackupState].self, forKey: .files),
            pause: try c.decodeIfPresent(PauseReason.self, forKey: .pause),
            filesTotal: try c.decodeIfPresent(Int.self, forKey: .filesTotal),
            filesSafe: try c.decodeIfPresent(Int.self, forKey: .filesSafe))
    }

    public static let idle = BackupProgress(local: .idle, hot: .idle, cold: .idle, files: [], pause: nil)
}

public enum PauseReason: Sendable, Codable, Hashable {
    case noNetwork
    case expensiveNetwork
    case lowBattery
    case missingKeys
    case destinationError(id: String, message: String)
    // MARK: - Pause and delete
    /// The user chose "Pause uploads". It wins over every other reason, and copies to the Mac go on.
    case userPaused
    // MARK: - External drives
    /// An external drive with files to copy is not connected. No error: the copies wait until the user connects it.
    case placeNotConnected(id: String, name: String)
}

public enum Health: Sendable, Codable, Hashable {
    case safe
    case backingUp
    case attention(String)
    // MARK: - One backup place
    /// Everything is in the one place that is set up. No error, but nothing counts as safe: no card is cleaned and no
    /// original leaves this Mac until there is a second place.
    case onePlace
}

public struct EngineStatus: Sendable, Codable, Hashable {
    public var health: Health
    public var pendingUploads: Int
    public var lastSnapshotAt: Date?
    public var destinations: [DestinationStatus]
    /// True while the user paused uploads (kept across restarts until "Resume uploads").
    public var uploadsPaused: Bool
    /// The build of the process that runs the engine (`RollBuild.current`), as it was when that process started.
    /// Nil from an engine that is older than this field. The app restarts a helper whose build is not its own.
    public var build: String?

    public init(
        health: Health, pendingUploads: Int, lastSnapshotAt: Date?, destinations: [DestinationStatus],
        uploadsPaused: Bool = false, build: String? = nil
    ) {
        self.health = health
        self.pendingUploads = pendingUploads
        self.lastSnapshotAt = lastSnapshotAt
        self.destinations = destinations
        self.uploadsPaused = uploadsPaused
        self.build = build
    }

    enum CodingKeys: String, CodingKey {
        case health, pendingUploads, lastSnapshotAt, destinations, uploadsPaused, build
    }

    /// `uploadsPaused` is missing in data from an older engine: it decodes as false.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        health = try c.decode(Health.self, forKey: .health)
        pendingUploads = try c.decode(Int.self, forKey: .pendingUploads)
        lastSnapshotAt = try c.decodeIfPresent(Date.self, forKey: .lastSnapshotAt)
        destinations = try c.decode([DestinationStatus].self, forKey: .destinations)
        uploadsPaused = try c.decodeIfPresent(Bool.self, forKey: .uploadsPaused) ?? false
        build = try c.decodeIfPresent(String.self, forKey: .build)
    }
}

public enum DestinationKind: String, Sendable, Codable, Hashable {
    case local
    case sftp
    case s3
}

/// A disk that takes the backup on it along when it breaks. A new place there is refused; one from before stays, with a warning.
public enum RiskyDisk: String, Sendable, Codable, Hashable {
    case library
    /// The disk that macOS runs from.
    case mac
    case diskImage
}

public struct DestinationStatus: Sendable, Codable, Hashable {
    public var id: String
    public var kind: DestinationKind
    /// `nil` when the engine has not checked the destination yet.
    public var reachable: Bool?
    public var verifiedBytes: Int64
    /// The name of an external drive that is not connected now.
    public var missingDrive: String?
    /// Nobody looked at the files on this drive since it was last connected: none of them counts as backed up.
    public var isUnchecked: Bool
    /// The other backup place is on the same physical disk: both copies are gone when it breaks. A new place like that is
    /// refused.
    public var sharesDisk: Bool
    /// Why this place is on a bad disk; nil for a good one, and while its drive is away.
    public var riskyDisk: RiskyDisk?

    public init(
        id: String, kind: DestinationKind, reachable: Bool?, verifiedBytes: Int64, missingDrive: String? = nil,
        isUnchecked: Bool = false, sharesDisk: Bool = false, riskyDisk: RiskyDisk? = nil
    ) {
        self.id = id
        self.kind = kind
        self.reachable = reachable
        self.verifiedBytes = verifiedBytes
        self.missingDrive = missingDrive
        self.isUnchecked = isUnchecked
        self.sharesDisk = sharesDisk
        self.riskyDisk = riskyDisk
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(DestinationKind.self, forKey: .kind)
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable)
        verifiedBytes = try c.decode(Int64.self, forKey: .verifiedBytes)
        missingDrive = try c.decodeIfPresent(String.self, forKey: .missingDrive)
        isUnchecked = try c.decodeIfPresent(Bool.self, forKey: .isUnchecked) ?? false
        sharesDisk = try c.decodeIfPresent(Bool.self, forKey: .sharesDisk) ?? false
        riskyDisk = try c.decodeIfPresent(RiskyDisk.self, forKey: .riskyDisk)
    }

    /// See `DestinationSettings.placeName`.
    public var placeName: String { DestinationSettings.placeName(id: id, kind: kind) }
}

/// The non-secret settings of a destination. Secrets go to the keychain, never here.
public struct DestinationSettings: Sendable, Codable, Hashable {
    public var id: String
    public var kind: DestinationKind
    public var host: String?
    public var port: Int?
    public var username: String?
    public var path: String?
    public var endpoint: String?
    public var region: String?
    public var bucket: String?
    public var accessKeyID: String?
    /// SFTP only: the server's host key as an OpenSSH public key line (`ssh-ed25519 AAAA…`),
    /// saved when the user trusts it (trust on first use). Every login requires this key; without it there is none
    /// (`isTrusted`).
    public var hostKey: String?
    /// S3 only: the storage class of uploads (`STANDARD_IA`, `STANDARD`, `DEEP_ARCHIVE`).
    /// `nil` means `defaultStorageClass`.
    public var storageClass: String?
    /// An external drive (`local`): the UUID of its volume. `path` is then the folder below the volume's root, because
    /// the mount point can change. `nil` for a plain folder on this Mac (development and tests).
    public var volumeID: String?
    /// The name of the volume when the user chose it, for "Connect Photos".
    public var volumeName: String?
    /// S3 only: the bucket has Object Lock, so a permanent delete needs a key that the user pastes. `nil` in settings
    /// saved before the field existed (`needsDeleteKey` says what that means).
    public var deleteLock: Bool?
    /// The place makes no checksums: each file is read back and compared. `nil` while nobody knows.
    public var verifiesByReading: Bool?
    /// S3 only: the server refuses an upload that brings its checksum along. `nil` while nobody knows.
    public var refusesChecksums: Bool?

    /// The S3 storage class when none is set; the same value as `S3Settings.defaultStorageClass`.
    public static let defaultStorageClass = "STANDARD_IA"

    public init(
        id: String, kind: DestinationKind, host: String? = nil, port: Int? = nil,
        username: String? = nil, path: String? = nil, endpoint: String? = nil,
        region: String? = nil, bucket: String? = nil, accessKeyID: String? = nil,
        hostKey: String? = nil, storageClass: String? = nil, volumeID: String? = nil, volumeName: String? = nil,
        deleteLock: Bool? = nil, verifiesByReading: Bool? = nil, refusesChecksums: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
        self.path = path
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.accessKeyID = accessKeyID
        self.hostKey = hostKey
        self.storageClass = storageClass
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.deleteLock = deleteLock
        self.verifiesByReading = verifiesByReading
        self.refusesChecksums = refusesChecksums
    }

    /// False for a server whose key the user did not trust yet. Album does not log in there: that would send it the password.
    public var isTrusted: Bool { kind != .sftp || hostKey != nil }

    /// The server is the same as in `old`, so the key that the user trusts stays the same too.
    mutating func keepHostKey(of old: DestinationSettings?) {
        guard hostKey == nil, let old, old.kind == kind, old.host == host, old.port == port else { return }
        hostKey = old.hostKey
    }

    /// True when only a key that the user pastes for one delete can remove a file here for good.
    public var needsDeleteKey: Bool { deleteLock ?? (id == "cold" && kind == .s3) }

    /// False for the archive classes of S3: a file there has to be asked for hours before it can be read.
    public var isReadableAtOnce: Bool {
        kind != .s3 || S3Settings.isReadableAtOnce(storageClass: storageClass ?? Self.defaultStorageClass)
    }

    /// "Cloud copy 1" or "Drive copy 2": the number from the id, the word from the kind. Every text uses it.
    public var placeName: String { Self.placeName(id: id, kind: kind) }

    static func placeName(id: String, kind: DestinationKind?) -> String {
        let word = kind == .local ? "Drive" : "Cloud"
        return switch id {
        case "hot": "\(word) copy 1"
        case "cold": "\(word) copy 2"
        default: id
        }
    }
}

extension Collection<DestinationSettings> {
    /// The name of the place with this id. A place that is not set up yet has the name of a cloud copy.
    public func placeName(_ id: String) -> String {
        DestinationSettings.placeName(id: id, kind: first { $0.id == id }?.kind)
    }
}

public struct DestinationTestResult: Sendable, Codable, Hashable {
    public var ok: Bool
    public var message: String
    /// SFTP only: the SHA-256 fingerprint in OpenSSH form (`SHA256:…`, base64 without padding, as
    /// `ssh-keygen -lf` prints it) of the pinned host key, or of `presentedHostKey` when that is set.
    /// Nil for other kinds and when no key is known.
    public var hostKeyFingerprint: String?
    /// SFTP only: the key a server presented that nobody trusted yet (an OpenSSH public key line). The
    /// test stopped before it sent the password. The user checks `hostKeyFingerprint` and trusts the key by
    /// saving the destination with this `hostKey`; then a new test logs in.
    public var presentedHostKey: String?
    /// What the test learned about the place and saved in its settings (`DestinationSettings`): whether the bucket has a
    /// delete lock, and whether files are read back. Nil when the place gave no clear answer.
    public var deleteLock: Bool?
    public var verifiesByReading: Bool?
    /// The login works, but the server gave no useful answer to a command. Files may have to be read back, which only
    /// the user can decide.
    public var suggestsReading: Bool

    public init(
        ok: Bool, message: String, hostKeyFingerprint: String? = nil, presentedHostKey: String? = nil,
        deleteLock: Bool? = nil, verifiesByReading: Bool? = nil, suggestsReading: Bool = false
    ) {
        self.ok = ok
        self.message = message
        self.hostKeyFingerprint = hostKeyFingerprint
        self.presentedHostKey = presentedHostKey
        self.deleteLock = deleteLock
        self.verifiesByReading = verifiesByReading
        self.suggestsReading = suggestsReading
    }

    /// True when the server's key waits for the user's trust.
    public var needsTrust: Bool { presentedHostKey != nil }

    enum CodingKeys: String, CodingKey {
        case ok, message, hostKeyFingerprint, presentedHostKey, deleteLock, verifiesByReading, suggestsReading
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        message = try c.decode(String.self, forKey: .message)
        hostKeyFingerprint = try c.decodeIfPresent(String.self, forKey: .hostKeyFingerprint)
        presentedHostKey = try c.decodeIfPresent(String.self, forKey: .presentedHostKey)
        deleteLock = try c.decodeIfPresent(Bool.self, forKey: .deleteLock)
        verifiesByReading = try c.decodeIfPresent(Bool.self, forKey: .verifiesByReading)
        suggestsReading = try c.decodeIfPresent(Bool.self, forKey: .suggestsReading) ?? false
    }
}

/// What the engine has set up, for the first run and the settings. Never holds a secret: passwords
/// and secret keys stay in the keychain, and `DestinationSettings` has no field for them.
public struct SetupState: Sendable, Codable, Hashable {
    /// True when the engine has the daily and recovery recipients (keys were created and their recovery
    /// key confirmed).
    public var hasKeys: Bool
    public var destinations: [DestinationSettings]
    /// True when keys were created but their recovery key was never confirmed (`confirmRecoveryKey`). They
    /// are not used: create the keys again.
    public var keysPending: Bool

    public init(hasKeys: Bool, destinations: [DestinationSettings], keysPending: Bool = false) {
        self.hasKeys = hasKeys
        self.destinations = destinations
        self.keysPending = keysPending
    }

    enum CodingKeys: String, CodingKey {
        case hasKeys, destinations, keysPending
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hasKeys = try c.decode(Bool.self, forKey: .hasKeys)
        destinations = try c.decode([DestinationSettings].self, forKey: .destinations)
        keysPending = try c.decodeIfPresent(Bool.self, forKey: .keysPending) ?? false
    }
}

/// The import state of one mounted card, counted for the files the user kept on this card in this
/// session only (no snapshot or key objects, no limit).
public struct CardImportStatus: Sendable, Codable, Hashable {
    /// Files the user chose to keep (imported or still being imported).
    public var kept: Int
    /// Kept files whose copy on this Mac is verified.
    public var localVerified: Int
    /// Kept files whose local copy is verified (or whose original left this Mac) and whose original and sidecar are verified on every
    /// configured destination. Zero when no destination is configured.
    public var fullyBackedUp: Int
    /// Kept files that `cleanCard(includeOlderBackedUp: false)` would delete now, as far as the catalog
    /// tells (it still hashes each card file again before it deletes it).
    public var deletableNow: Int
    /// Files on the card from an earlier import (not kept or skipped now) that are fully backed up.
    public var olderBackedUp: Int
    /// The day the last of those older files became fully backed up; nil when there are none.
    public var olderBackedUpSince: Date?
    /// Of `deletableNow` and of `olderBackedUp`: files whose original is not on this Mac, only in the backup.
    public var deletableOnlyInBackup: Int
    public var olderOnlyInBackup: Int
    /// All photos and videos on the card now. This one and the next three are nil when the engine does not know them: an older
    /// one, or while it cannot tell what is in Album (it reads the card, or the card is out). "Delete all" is then not offered.
    public var onCard: Int?
    /// Of `onCard`: files that are not in Album (never imported, or deleted there).
    public var notInAlbum: Int?
    /// Of `onCard`: files that are in Album, but whose backups are not all checked. `emptyCard` leaves them on the card.
    public var inAlbumNotSafe: Int?
    /// Another value means that `notInAlbum` counts other files, also when the number is the same (another card with the same
    /// id). `emptyCard` gets it back. It says nothing else, and the engine has new values after each start.
    public var notInAlbumMark: Int?

    public init(
        kept: Int, localVerified: Int, fullyBackedUp: Int, deletableNow: Int, olderBackedUp: Int,
        olderBackedUpSince: Date?, deletableOnlyInBackup: Int = 0, olderOnlyInBackup: Int = 0,
        onCard: Int? = nil, notInAlbum: Int? = nil, inAlbumNotSafe: Int? = nil, notInAlbumMark: Int? = nil
    ) {
        self.kept = kept
        self.localVerified = localVerified
        self.fullyBackedUp = fullyBackedUp
        self.deletableNow = deletableNow
        self.olderBackedUp = olderBackedUp
        self.olderBackedUpSince = olderBackedUpSince
        self.deletableOnlyInBackup = deletableOnlyInBackup
        self.olderOnlyInBackup = olderOnlyInBackup
        self.onCard = onCard
        self.notInAlbum = notInAlbum
        self.inAlbumNotSafe = inAlbumNotSafe
        self.notInAlbumMark = notInAlbumMark
    }

    /// After an update the old helper can answer for a moment: a count that it does not know is zero, or nil where zero
    /// would be a wrong answer.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            kept: try c.decode(Int.self, forKey: .kept), localVerified: try c.decode(Int.self, forKey: .localVerified),
            fullyBackedUp: try c.decode(Int.self, forKey: .fullyBackedUp), deletableNow: try c.decode(Int.self, forKey: .deletableNow),
            olderBackedUp: try c.decode(Int.self, forKey: .olderBackedUp),
            olderBackedUpSince: try c.decodeIfPresent(Date.self, forKey: .olderBackedUpSince),
            deletableOnlyInBackup: try c.decodeIfPresent(Int.self, forKey: .deletableOnlyInBackup) ?? 0,
            olderOnlyInBackup: try c.decodeIfPresent(Int.self, forKey: .olderOnlyInBackup) ?? 0,
            onCard: try c.decodeIfPresent(Int.self, forKey: .onCard),
            notInAlbum: try c.decodeIfPresent(Int.self, forKey: .notInAlbum),
            inAlbumNotSafe: try c.decodeIfPresent(Int.self, forKey: .inAlbumNotSafe),
            notInAlbumMark: try c.decodeIfPresent(Int.self, forKey: .notInAlbumMark))
    }

    /// True when every kept file is fully backed up.
    public var everyKeptFileIsSafe: Bool { kept > 0 && fullyBackedUp == kept }
}

public struct CleanResult: Sendable, Codable, Hashable {
    public var deleted: Int
    public var refused: Int
    public var skippedNotKept: Int
    /// Files left on the card that Roll does not import (`CardSummary.otherFileCount` after the clean).
    public var otherFiles: Int
    /// Of `deleted`: files that were not in Album (`emptyCard`).
    public var deletedNotInAlbum: Int
    /// Photos and videos that `emptyCard` left for another reason than their backups: a locked file, or one that came,
    /// changed or got into Album after the count.
    public var notDeleted: Int

    public init(
        deleted: Int, refused: Int, skippedNotKept: Int, otherFiles: Int = 0, deletedNotInAlbum: Int = 0, notDeleted: Int = 0
    ) {
        self.deleted = deleted
        self.refused = refused
        self.skippedNotKept = skippedNotKept
        self.otherFiles = otherFiles
        self.deletedNotInAlbum = deletedNotInAlbum
        self.notDeleted = notDeleted
    }

    enum CodingKeys: String, CodingKey {
        case deleted, refused, skippedNotKept, otherFiles, deletedNotInAlbum, notDeleted
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deleted = try c.decode(Int.self, forKey: .deleted)
        refused = try c.decode(Int.self, forKey: .refused)
        skippedNotKept = try c.decode(Int.self, forKey: .skippedNotKept)
        otherFiles = try c.decodeIfPresent(Int.self, forKey: .otherFiles) ?? 0
        deletedNotInAlbum = try c.decodeIfPresent(Int.self, forKey: .deletedNotInAlbum) ?? 0
        notDeleted = try c.decodeIfPresent(Int.self, forKey: .notDeleted) ?? 0
    }

    /// True only when nothing is left on the card: no file refused, skipped, not imported or left for another reason.
    public var cardIsEmpty: Bool { refused == 0 && skippedNotKept == 0 && otherFiles == 0 && notDeleted == 0 }
}

public struct RecoveryKit: Sendable, Codable, Hashable {
    /// The recovery identity (`AGE-SECRET-KEY-1…`). Shown once for printing, never stored.
    public var recoveryIdentityBech32: String
    public var dailyRecipient: String
    public var recoveryRecipient: String

    public init(recoveryIdentityBech32: String, dailyRecipient: String, recoveryRecipient: String) {
        self.recoveryIdentityBech32 = recoveryIdentityBech32
        self.dailyRecipient = dailyRecipient
        self.recoveryRecipient = recoveryRecipient
    }
}

// MARK: - Key guard

/// A wrapped daily key (`keys/daily-identity-<hash>.age`) found on a saved destination.
public struct KeyFileRef: Sendable, Codable, Hashable {
    public var destinationID: String
    public var key: String

    public init(destinationID: String, key: String) {
        self.destinationID = destinationID
        self.key = key
    }
}

/// What the saved destinations already hold of a backup's keys.
public struct ExistingKeys: Sendable, Codable, Hashable {
    /// Why nothing is known about a place.
    public enum Reason: Sendable, Codable, Hashable {
        case noAnswer
        /// The external drive with this name is not connected.
        case driveIsAway(name: String)
        case loginRefused
        /// The user did not trust the key of this server yet, so Album does not log in there.
        case serverNotTrusted
        case serverKeyChanged
    }

    public var found: [KeyFileRef]
    /// Ids of destinations that could not be listed, or were not asked. Nothing is known about them.
    public var unreachable: [String]
    /// By id: why a place is in `unreachable`. A place without a reason gave no answer.
    public var reasons: [String: Reason]

    public init(found: [KeyFileRef], unreachable: [String], reasons: [String: Reason] = [:]) {
        self.found = found
        self.unreachable = unreachable
        self.reasons = reasons
    }

    /// A helper of an earlier version gives no `reasons`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        found = try c.decode([KeyFileRef].self, forKey: .found)
        unreachable = try c.decode([String].self, forKey: .unreachable)
        reasons = try c.decodeIfPresent([String: Reason].self, forKey: .reasons) ?? [:]
    }
}

// MARK: - Pause and delete

/// The result of `purgeDeleted`.
public struct PurgeResult: Sendable, Codable, Hashable {
    /// Assets whose Mac original went to the Trash (and whose hot copy was deleted or is queued for deletion).
    public var purged: Int
    /// Assets left for the next purge because an upload of them was still stopping.
    public var skipped: Int
    /// Assets or hot copies that could not be removed now; the purge tries them again.
    public var failed: Int
    public var message: String?

    public init(purged: Int, skipped: Int = 0, failed: Int = 0, message: String? = nil) {
        self.purged = purged
        self.skipped = skipped
        self.failed = failed
        self.message = message
    }
}

/// Files of purged assets still on the OVH copy (cloud copy 2).
public struct OVHRemovalStatus: Sendable, Codable, Hashable {
    /// Past their Object Lock retention: `removeFromOVH` tries them.
    public var ready: Int
    /// Still locked.
    public var waiting: Int
    /// When the next waiting file is ready; nil when none waits.
    public var nextReadyDate: Date?
    /// Places without a delete lock whose stored key may not delete: their files wait for a pasted key too.
    public var refusingPlaces: [String]

    public init(ready: Int, waiting: Int, nextReadyDate: Date?, refusingPlaces: [String] = []) {
        self.ready = ready
        self.waiting = waiting
        self.nextReadyDate = nextReadyDate
        self.refusingPlaces = refusingPlaces
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ready = try c.decode(Int.self, forKey: .ready)
        waiting = try c.decode(Int.self, forKey: .waiting)
        nextReadyDate = try c.decodeIfPresent(Date.self, forKey: .nextReadyDate)
        refusingPlaces = try c.decodeIfPresent([String].self, forKey: .refusingPlaces) ?? []
    }

    public static let none = OVHRemovalStatus(ready: 0, waiting: 0, nextReadyDate: nil)
}

/// The result of `removeFromOVH`.
public struct OVHRemovalResult: Sendable, Codable, Hashable {
    /// Files whose every version was deleted (or that were already gone).
    public var removed: Int
    /// Files that OVH still keeps locked; they wait for their retain-until date.
    public var stillLocked: Int
    /// Files that could not be removed for another reason (a refused key stops the run).
    public var failed: Int
    public var message: String?

    public init(removed: Int, stillLocked: Int, failed: Int, message: String?) {
        self.removed = removed
        self.stillLocked = stillLocked
        self.failed = failed
        self.message = message
    }
}

// MARK: - Faces

/// How far the face scan is. Only photos are scanned.
public struct FaceScanProgress: Sendable, Codable, Hashable {
    /// Photos scanned for faces.
    public var done: Int
    /// All photos.
    public var total: Int
    /// The face model is downloaded and checked.
    public var modelReady: Bool
    /// What the scan waits for or why it stopped ("Downloading the face model"), or nil.
    public var message: String?

    public init(done: Int, total: Int, modelReady: Bool, message: String?) {
        self.done = done
        self.total = total
        self.modelReady = modelReady
        self.message = message
    }
}

// MARK: - Many edits

/// The edit of one photo, for `saveEdits`. An empty recipe takes the edit away.
public struct SavedEdit: Sendable, Codable, Hashable {
    public var assetID: Int64
    public var recipe: EditRecipe

    public init(assetID: Int64, recipe: EditRecipe) {
        self.assetID = assetID
        self.recipe = recipe
    }
}
