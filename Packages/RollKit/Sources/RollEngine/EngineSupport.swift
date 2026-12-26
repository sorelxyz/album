import CoreGraphics
import Foundation
import GRDB
import RollCore
import RollCrypto
import RollIngest
import RollSync
import Synchronization

public enum EngineError: Error, Equatable, Sendable, LocalizedError, Codable {
    case unknownCard(String)
    case unknownItem(String)
    case unknownDestination(String)
    case invalidDestination(String)
    case importInProgress
    case keysMissing
    case keysAlreadySetUp
    case keySetupInProgress
    case localCopyChanged(String)
    case keyBackupConflict
    case emptyPassphrase
    case originalMissing(String)
    case stagingFileMissing(String)
    case keyInUse(String)
    case restoreMismatch(String, String)
    case noCopyAvailable(String)
    case ejectFailed(String)
    case noPendingKeys
    case pendingKeysChanged
    case engineAlreadyRunning
    // MARK: - Key guard
    case existingBackupFound
    case recoveryKeyDoesNotMatch
    case passphraseDoesNotMatch
    /// The backup has no encrypted file yet, so the recovery key cannot be checked against one.
    case recoveryKeyCannotBeChecked
    /// A saved place could not be listed or read (its name), so nothing is known about its backup.
    case backupCheckFailed(String)
    // MARK: - Pause and delete
    case removalKeyMissing
    case noOVHCopy
    // MARK: - Import cancel and drag-in
    /// None of the dropped files is a photo or video that Roll imports (the number of files dropped).
    case noSupportedFiles(Int)
    /// Roll cannot read these dropped items (macOS privacy settings or file permissions), and found nothing to import.
    case unreadableDrop(Int)
    // MARK: - AI edits
    /// The file that should become an AI edit is no JPEG picture (its name).
    case notAPicture(String)
    /// The library already has the same picture, under this name.
    case alreadyInLibrary(String)
    // MARK: - Recovery
    /// The library is used on another Mac now (its name): this Mac shows it, but does not change it.
    case notActiveMac(name: String?)
    /// A backup that no version with recovery has updated: it opens with the passphrase and the paper key together.
    case bothKeysNeeded
    /// The backup was made by a newer version of Album.
    case newerAlbumNeeded
    /// Only a place whose files take hours to read is connected.
    case onlyColdArchive
    /// The backup has keys, but no photos.
    case nothingToRecover
    /// The library is being put together: nothing can be changed until it is there.
    case recoveryInProgress
    /// The search that found the library is too old, or another one replaced it.
    case findAgain
    /// Photos of this Mac are not in the clouds yet.
    case uploadsNotFinished
    /// The copy of the library data did not reach a cloud (the reason).
    case libraryDataNotUploaded(String)
    // MARK: - Sharing
    case shareStorageMissing
    case shareStorageNotTested
    case invalidShareStorage(String)
    /// The bucket for shared albums is one of the backup places.
    case shareStorageIsBackup
    /// The new backup place is the bucket for shared albums.
    case backupInShareStorage
    /// Links are still in another bucket (its name).
    case shareStorageInUse(String)
    /// The album has a link already (its name).
    case alreadyShared(String)
    case nothingToShare(String)
    case unknownShare
    case shareIsStopping
    case sharedAlbumGone
    /// The password of a link breaks a rule (the rule, in words).
    case sharePasswordRefused(String)
    /// Only the active Mac makes, changes and stops links.
    case sharingOnOtherMac
    /// The keys or the address of a link in the catalog cannot be read (its title).
    case shareUnreadable(String)
    /// Only a link whose stop failed can be forgotten.
    case shareCannotBeForgotten
    // MARK: - Space
    /// An original cannot come back: the disk of this Mac is nearly full.
    case notEnoughSpace
    /// An original is only in the backup, and no place answers.
    case originalOutOfReach
    /// The place that another one would replace has the only copy of so many originals that can be read now (its name).
    case originalsOnlyThere(count: Int, place: String)
    // MARK: - Recovery
    /// The text is the paper key of this library, but it was not seen to open the backup in every backup place (the reason).
    case paperKeyNotChecked(String)
    /// This Mac gave the library up for a newer copy that another Mac saved, and no place gives that copy now (the name of that Mac,
    /// and the places that had it).
    case newerWorkOutOfReach(mac: String?, places: String)
    /// The files that could say whether a typed key opens the backup are damaged (which ones, and where). The key can be right.
    case keyNotChecked(String)
    // MARK: - Empty card
    /// More files on the card are not in Album than the user saw (how many there are now). Nothing was deleted.
    case moreFilesOnlyOnCard(Int)
    /// The files that are not in Album are others than the ones that the user saw the number of. Nothing was deleted.
    case otherFilesOnlyOnCard

    public var errorDescription: String? {
        switch self {
        case .unknownCard(let id): "The card \(id) is not mounted."
        case .unknownItem(let id): "The card has no file \(id)."
        case .unknownDestination(let id): "No destination has the id \(id)."
        case .invalidDestination(let detail): detail
        case .importInProgress: "An import is in progress. Wait for it to finish."
        case .keysMissing: "The encryption keys are not set up."
        case .keysAlreadySetUp: "The encryption keys are already set up."
        case .keySetupInProgress: "The encryption keys are being set up. Wait for that to finish."
        case .localCopyChanged(let name): "\(name): the local copy changed since import"
        case .keyBackupConflict:
            "A wrapped daily key was already uploaded to a destination. Album does not replace it."
        case .emptyPassphrase: "The passphrase is empty."
        case .originalMissing(let name): "The local original of \(name) is not on this Mac."
        case .stagingFileMissing(let name): "The encrypted file \(name) is missing."
        case .keyInUse(let key): "The object name \(key) is already used for other content."
        case .restoreMismatch(let name, let destination):
            "The copy of \(name) from \(destination) does not match its recorded SHA-256."
        case .noCopyAvailable(let name): "No destination has a verified copy of \(name)."
        case .ejectFailed(let detail): "The card could not be ejected: \(detail)"
        case .noPendingKeys: "No new keys wait for a confirmation. Create the keys again."
        case .pendingKeysChanged: "These keys were replaced by newer keys. Confirm the newest paper key."
        case .engineAlreadyRunning: "Another copy of Album is running."
        case .existingBackupFound:
            "This backup already has keys. Use Restore keys, or choose another folder or bucket."
        case .recoveryKeyDoesNotMatch: "This paper key does not open this backup. Check the key and try again."
        case .passphraseDoesNotMatch: "This passphrase does not open this backup. Check it and try again."
        case .recoveryKeyCannotBeChecked:
            "Album could not check your paper key, because this backup has no files yet."
        case .backupCheckFailed(let place):
            "Album could not check \(place) for an existing backup. Check the connection, then try again."
        case .removalKeyMissing: "Paste the access key and the secret key of a user that may delete."
        case .noOVHCopy: "No backup place has a delete lock."
        case .noSupportedFiles(let count):
            switch count {
            case 0: "Album found no photos or videos in what you dropped."
            case 1: "The dropped file is not a photo or video that Album imports."
            default: "None of the \(count.formatted()) dropped files is a photo or video that Album imports."
            }
        case .unreadableDrop(let count): Self.unreadableDropMessage(count)
        case .notAPicture: "The AI sent no picture. Try again."
        case .alreadyInLibrary(let name): "This picture is already in your library: \(name)."
        case .notActiveMac(let name):
            "This library is now used on \(name.map { "“\($0)”" } ?? "another Mac"). This Mac shows it, but does not change it."
        case .bothKeysNeeded: "This backup needs your passphrase and your paper key together."
        case .newerAlbumNeeded: "Update Album first. A newer version made this backup."
        case .onlyColdArchive:
            "This backup place is a cold archive, and its files take hours to come back. Connect your other backup place."
        case .nothingToRecover: "This backup has no photos yet."
        case .recoveryInProgress: "Album is bringing your library back. Wait for that to finish."
        case .findAgain: "Album has to look for your library again."
        case .uploadsNotFinished: "Some photos of this Mac are not in the backup yet. Wait until their backup is finished."
        case .libraryDataNotUploaded(let reason): "Album could not finish the backup of your library data: \(reason)"
        case .shareStorageMissing: "Set up the storage for sharing first, in the settings."
        case .shareStorageNotTested: "Test the storage for sharing first, in the settings."
        case .invalidShareStorage(let detail): detail
        case .shareStorageIsBackup:
            "Your backup is in this bucket. Shared albums need a bucket of their own, because everybody can read them."
        case .backupInShareStorage:
            "This bucket is for shared albums, and everybody can read its files. Choose another one for the backup."
        case .shareStorageInUse(let bucket):
            "Your links are in the bucket “\(bucket)”. Enter this bucket again, or stop the links first."
        case .alreadyShared(let name): "\(name) has a link already."
        case .nothingToShare(let name): "\(name) has no photos to share."
        case .unknownShare: "This link is gone."
        case .shareIsStopping: "This link is being stopped."
        case .sharedAlbumGone: "The album of this link is gone. You can only stop the link."
        case .sharePasswordRefused(let rule): rule
        case .sharingOnOtherMac: "Only the active Mac can change links."
        case .shareUnreadable(let title): "Album cannot read the link to \(title), so it shows no links. All links stay as they are."
        case .shareCannotBeForgotten: "Stop this link first. You can forget it only when that does not work."
        case .notEnoughSpace: "This Mac has too little free space for the original. Free some space, then try again."
        case .originalOutOfReach: "The original is in your backup, and the backup does not answer now."
        case .originalsOnlyThere(let count, let place):
            count == 1
                ? "1 original is only in \(place). Album brings it back to this Mac first. Wait until it is here, then change the place."
                : "\(count.formatted()) originals are only in \(place). Album brings them back to this Mac first. "
                    + "Wait until they are here, then change the place."
        case .paperKeyNotChecked(let reason): "This is the right paper key, but the check is not finished. \(reason)"
        case .newerWorkOutOfReach(let mac, let places):
            "\(mac.map { "“\($0)”" } ?? "Another Mac") saved newer work in \(places), and Album cannot read it there now. "
                + "Check the connection of \(places), then try again."
        case .keyNotChecked(let reason): "Album could not check this key. \(reason) The key can be right, so keep it."
        case .moreFilesOnlyOnCard(let count):
            (count == 1 ? "1 photo on the card is" : "\(count.formatted()) photos on the card are")
                + " not in Album now. Look at the number again."
        case .otherFilesOnlyOnCard: "The photos on the card changed. Look at the number again."
        }
    }
}

extension EngineError {
    /// "Roll cannot read 3 of the dropped items. Allow Roll in System Settings → Privacy & Security → Files and
    /// Folders, or drag them from another folder."
    public static func unreadableDropMessage(_ count: Int) -> String {
        "Album cannot read \(count.formatted()) of the dropped items. Allow Album in System Settings → Privacy & "
            + "Security → Files and Folders, or drag them from another folder."
    }
}

/// Internal hooks that tests use to replace parts of the engine.
struct EngineTestHooks: Sendable {
    /// Replaces the copier's `.partial` sink (the disk-full test).
    var copySinkFactory: (@Sendable (FileHandle) -> any FileSink)?
    /// Builds the policy from the engine's "keys present" probe. Nil uses the live probes.
    var policyFactory: (@Sendable (@escaping @Sendable () -> Bool) -> PowerNetworkPolicy)?
    var watchdog: WatchdogTimings = .standard
    /// How long an idle upload worker waits before it looks for due jobs again.
    var idlePoll: Duration = .seconds(5)
    /// How often the engine publishes progress and runs its hourly chores.
    var tick: Duration = .milliseconds(500)
    /// The scrypt work factor for the wrapped daily key. Tests lower it; the app uses 18.
    var keyWorkFactor = 18
    /// How long a moved destination that cannot be confirmed waits before it is checked again.
    var blockedRetry: Duration = .seconds(60)
    /// Runs on the local original just before it is encrypted (the changed-read test).
    var beforeEncrypt: (@Sendable (URL) -> Void)?
    // MARK: - Faces
    /// The face model. Nil scans no faces and downloads nothing (tests); the public init uses `.live`.
    var faceModel: FaceModelProvider?
    /// Whether the face scan waits for power. Nil reads the battery.
    var faceScanBatteryLow: (@Sendable () -> Bool)?
    /// Replaces Vision face detection. Nil uses `FaceDetector.detect`.
    var faceDetector: (@Sendable (CGImage) throws -> [DetectedFace])?
    /// The wait before a model download is tried again. Nil sleeps.
    var faceRetrySleep: (@Sendable (Duration) async throws -> Void)?
    /// A network change retries a failed model download at once (the public init turns it on).
    var faceWatchNetwork = false
    // MARK: - Groups
    /// The engine looks for photos that belong together (the public init turns it on).
    var looksForGroups = false
    /// Whether that waits for power. Nil reads the battery.
    var groupScanBatteryLow: (@Sendable () -> Bool)?
    /// Replaces the print of a photo. Nil uses `GroupScanner.print`.
    var photoPrint: (@Sendable (Asset, _ thumbsRoot: URL) -> PhotoLikeness.Print?)?

    init(
        copySinkFactory: (@Sendable (FileHandle) -> any FileSink)? = nil,
        policyFactory: (@Sendable (@escaping @Sendable () -> Bool) -> PowerNetworkPolicy)? = nil,
        watchdog: WatchdogTimings = .standard, idlePoll: Duration = .seconds(5), tick: Duration = .milliseconds(500),
        keyWorkFactor: Int = 18, beforeEncrypt: (@Sendable (URL) -> Void)? = nil
    ) {
        self.beforeEncrypt = beforeEncrypt
        self.keyWorkFactor = keyWorkFactor
        self.copySinkFactory = copySinkFactory
        self.policyFactory = policyFactory
        self.watchdog = watchdog
        self.idlePoll = idlePoll
        self.tick = tick
    }

    // MARK: - Pause and delete

    /// Moves a purged original to the Trash. Nil uses `FileManager.trashItem`.
    var trashItem: (@Sendable (URL) throws -> Void)?
    /// Runs in the last moment before the original of a purge leaves its place.
    var beforeTrash: (@Sendable () throws -> Void)?
    /// Runs in a purge after it read an original and before the file goes. For a long video that is the end of a long wait.
    var purgeReadFile: (@Sendable () async -> Void)?
    /// Builds the one-off OVH destination of `removeFromOVH` from the saved settings and the pasted key id and
    /// secret. Nil builds an `S3Destination`.
    var removalDestination: (@Sendable (DestinationSettings, String, String) -> any Destination)?
    /// Runs in the purge after it waited for the workers and before it claims an asset (the restore race test).
    var beforePurgeClaim: (@Sendable () async -> Void)?

    // MARK: - Keychain reads

    /// Reads a saved password by keychain account; the flag says whether macOS may ask the user. Nil uses the
    /// engine's `KeyVault` (`secret(account:)` or `secretWithoutAsking(account:)`).
    var readSecret: (@Sendable (String, Bool) throws -> String?)?
    /// Reads the daily key; the flag says whether macOS may ask the user. Nil uses the engine's `KeyVault`.
    var readDailyKey: (@Sendable (Bool) throws -> AgeIdentity?)?

    // MARK: - External drives

    /// Finds the mounted disks. Tests give folders that role.
    var volumes: any VolumeFinding = MountedVolumes()
    /// A plain folder can be a new backup place. Only for tests: the public init turns it off.
    var takesFolders = true
    /// Writes the saved state through to the disk; false when that failed.
    var flushState: @Sendable (Int32) -> Bool = EngineState.flush
    /// The time between two tries to save the state when the disk does not take it.
    var saveRetry: Duration = .seconds(10)
    /// Runs while the status waits for what the upload workers say.
    var duringStatus: (@Sendable () async -> Void)?

    // MARK: - Recovery

    /// How long this Mac was asleep since it started. Nil compares the two system clocks.
    var timeAsleep: (@Sendable () -> Duration)?
    /// How old an answer about the active Mac can be when a catalog copy is uploaded.
    var freshAnswer: Duration = .seconds(20)
    /// How long one place gets for that answer while a catalog copy holds a lane.
    var quickAnswer: Duration = .seconds(10)

    /// Which Mac this is.
    var mac: MacIdentity = .live
    /// Runs between two steps of a recovery. An error that it throws stops the recovery there.
    var recoveryStep: (@Sendable (RecoveryStep) async throws -> Void)?
    /// The free bytes of the disk with this folder. Nil asks the disk.
    var freeBytes: (@Sendable (URL) -> Int64?)?

    // MARK: - Sharing

    var sharing = ShareTestHooks()

    // MARK: - Space

    /// Makes the small copies. Nil makes none by itself (tests); the public init uses `.live`.
    var copies: CopyMaker?
    /// The build of Album that made or could not make a copy. Nil: `RollBuild.current`.
    var build: String?
    /// Whether the small copies can be made now (power, heat). Nil asks the Mac.
    var mayMakeCopies: (@Sendable () -> Bool)?
    /// Runs between two steps of a removal. An error that it throws stops the removal there, as a crash does.
    var removalStep: (@Sendable (RemovalStep) throws -> Void)?
    /// How long the answers of the places count for a removal, for an original of this size.
    var answersCount: @Sendable (Int64) -> Duration = SpaceRule.confirmed
    /// How old the library information in the places may be for a removal.
    var informationCounts: Duration = .seconds(20)

    // MARK: - Empty card

    /// Runs in `emptyCard` after the count and before each file that is not in Album goes (its path on the card).
    var beforeCardDelete: (@Sendable (String) async -> Void)?
    /// Runs before a card file is read for its content, off the engine's actor (its path on the card).
    var willReadCardFile: (@Sendable (String) -> Void)?
    /// Takes the place of the unmount in `ejectCard`: the card of a test is a folder on the disk of the Mac.
    var unmountCard: (@Sendable (URL) throws -> Void)?
}

/// A destination that can report the server's host key before it is trusted (trust on first use).
protocol HostKeyFetching: Sendable {
    func fetchHostKey() async throws -> String
}

extension SFTPDestination: HostKeyFetching {}

/// A destination that can tell whether its root exists without creating it.
protocol RootChecking: Sendable {
    func rootExists() async throws -> Bool
}

extension SFTPDestination: RootChecking {}

/// A destination that keeps connections open between two calls.
protocol ConnectionKeeping: Sendable {
    func closeIdleConnections()
}

extension SFTPDestination: ConnectionKeeping {}

/// Fans engine events out to every `events()` stream.
final class EventHub: Sendable {
    private let subscribers = Mutex<[UUID: AsyncStream<EngineEvent>.Continuation]>([:])

    func stream() -> AsyncStream<EngineEvent> {
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        let id = UUID()
        subscribers.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.subscribers.withLock { $0.removeValue(forKey: id) }
        }
        return stream
    }

    func emit(_ event: EngineEvent) {
        for continuation in subscribers.withLock({ Array($0.values) }) {
            continuation.yield(event)
        }
    }

    func finishAll() {
        for continuation in subscribers.withLock({ s in defer { s = [:] }; return Array(s.values) }) {
            continuation.finish()
        }
    }
}

/// A lock for async code. Staging work (imports, reconcile, snapshots) takes it, one at a time.
actor AsyncLock {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func lock() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func unlock() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        await lock()
        do {
            let value = try await body()
            unlock()
            return value
        } catch {
            unlock()
            throw error
        }
    }
}

/// Counts committed transactions that changed the tables the engine's status reads (assets, jobs, card
/// files, photos of a recovery), so the status, the progress and the card counts are computed again only after a change.
final class ChangeCounter: TransactionObserver, Sendable {
    private struct State {
        var changed = false
        var count: UInt64 = 0
    }
    private let state = Mutex(State())
    static let tables: Set<String> = ["asset", "uploadJob", "cardFile", "recoveryItem"]

    var value: UInt64 { state.withLock { $0.count } }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        Self.tables.contains(eventKind.tableName)
    }

    func databaseDidChange(with event: DatabaseEvent) {
        state.withLock { $0.changed = true }
    }

    func databaseDidCommit(_ db: Database) {
        state.withLock { state in
            if state.changed { state.count &+= 1 }
            state.changed = false
        }
    }

    func databaseDidRollback(_ db: Database) {
        state.withLock { $0.changed = false }
    }
}

/// The one-writer rule across processes: an exclusive, non-blocking `flock` on `<appSupport>/engine.lock`,
/// held from `Engine.init` until `Engine.stop()` or the end of the engine. The lock goes away with the
/// process, so a crash never leaves it behind.
final class EngineLock: Sendable {
    private let descriptor: Mutex<Int32>

    init(url: URL) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK { throw EngineError.engineAlreadyRunning }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        descriptor = Mutex(fd)
    }

    func release() {
        descriptor.withLock { fd in
            guard fd >= 0 else { return }
            flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
    }

    deinit { release() }
}

/// A Sendable flag that the upload policy reads without waiting for the engine actor.
final class Flag: Sendable {
    private let value: Mutex<Bool>
    init(_ value: Bool) { self.value = Mutex(value) }
    var isSet: Bool { value.withLock { $0 } }
    func set(_ newValue: Bool) { value.withLock { $0 = newValue } }
}

/// Runs its body at the first call only.
final class FirstCall: Sendable {
    private let called = Mutex(false)
    private let body: @Sendable () -> Void
    init(_ body: @escaping @Sendable () -> Void) { self.body = body }
    var wasCalled: Bool { called.withLock { $0 } }
    func callAsFunction() {
        let isFirst = called.withLock { called in
            defer { called = true }
            return !called
        }
        if isFirst { body() }
    }
}

/// Engine facts kept between launches (`engine-state.json`).
struct EngineState: Codable, Sendable {
    var lastSnapshotRun: Date?
    /// Since when uploads have been waiting without a break (nil while the queue is empty). With the last
    /// verified upload, it tells how long backups have not moved.
    var openSince: Date?
    /// `Catalog.snapshotFingerprint()` when the last snapshot was taken: the daily snapshot is skipped while
    /// it is the same.
    var snapshotFingerprint: String?
    /// Links changed, and no copy of the library data has it yet (`Engine+ShareSnapshot.swift`).
    var shareSnapshotDue: Bool?
    /// The places on a drive whose files nobody looked at since the drive was last connected. Nil when there is none.
    var uncheckedDrives: [String]?
    /// The user wants to change this place, and originals were only there. Nil in a file of an earlier version.
    var placeToChange: PlaceToChange?
    // MARK: - Recovery
    /// Keys, tests and the active Mac. Optional: a file of an earlier version has none.
    var library: LibraryState?

    /// Nil without a file that can be read: then nothing is known.
    static func load(from url: URL) -> EngineState? {
        try? JSONDecoder().decode(EngineState.self, from: Data(contentsOf: url))
    }

    @discardableResult
    func save(to url: URL) -> Bool {
        (try? JSONEncoder().encode(self).write(to: url, options: .atomic)) != nil
    }

    /// Like `save`, for what must survive a power cut: the new file is on the disk itself before it takes the place of the
    /// old one.
    func saveThrough(to url: URL, flush: (Int32) -> Bool) -> Bool {
        let new = url.appendingPathExtension("new")
        do {
            try JSONEncoder().encode(self).write(to: new)
            let file = open(new.path, O_RDONLY | O_CLOEXEC)
            guard file >= 0 else { throw POSIXError(.EIO) }
            defer { close(file) }
            guard flush(file), rename(new.path, url.path) == 0 else { throw POSIXError(.EIO) }
        } catch {
            unlink(new.path)
            return false
        }
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        if folder >= 0 {
            _ = fsync(folder)
            close(folder)
        }
        return true
    }

    static func flush(_ descriptor: Int32) -> Bool { fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 }
}

/// A backup place that the user wants to change. The originals that only it has come back to this Mac for that, and stay until
/// the change or until `until`.
struct PlaceToChange: Codable, Sendable, Equatable {
    static let waits: TimeInterval = 7 * 86_400

    var id: String
    var until: Date
}

extension DestinationSettings {
    /// True when both settings name the same storage place (kind, host, port, user, path, endpoint,
    /// region, bucket, volume). Credentials and the host key are not part of the place.
    func sameLocation(as other: DestinationSettings) -> Bool {
        kind == other.kind && host == other.host && port == other.port && username == other.username
            && path == other.path && endpoint == other.endpoint && region == other.region && bucket == other.bucket
            && volumeID == other.volumeID
    }
}

/// Removes the verified copier's stale temporary files (`<name>.<8 hex>.partial`, from a killed copy or
/// restore) under `root`. Any other file stays, also one with ".partial" in its name.
func sweepPartialFiles(under root: URL) {
    guard let enumerator = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsPackageDescendants])
    else { return }
    for case let url as URL in enumerator where VerifiedCopier.isTemporaryName(url.lastPathComponent) {
        if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
