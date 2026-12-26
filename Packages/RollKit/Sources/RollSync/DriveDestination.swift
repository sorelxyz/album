import Foundation
import Synchronization

/// A destination in a folder on an external drive, known by the UUID of its volume.
///
/// Every call first looks for the volume with that UUID, works only in the folder below its mount point, and looks again
/// afterwards. While the volume is not there, every call throws `DestinationError.notConnected`: also when a folder or
/// another disk is at the place where the drive was. Nothing is ever made outside the volume, and no answer such as
/// "the file is missing" is given for a drive that went away meanwhile.
///
/// `LocalFolderDestination` does the work. A file counts as stored when its bytes, read from the disk and not from the
/// memory of the Mac, have the right SHA-256.
public final class DriveDestination: Destination {
    public let id: String
    public let volumeID: String
    /// The name of the drive when it was chosen, for "Connect Photos".
    public let volumeName: String
    /// The folder below the volume's root, e.g. `Album Backup`.
    public let folder: String
    private let volumes: any VolumeFinding
    /// Test hook, see `LocalFolderDestination`.
    private let failAfterBytes: Int64?

    public convenience init(
        id: String, volumeID: String, volumeName: String, folder: String, volumes: any VolumeFinding = MountedVolumes()
    ) {
        self.init(id: id, volumeID: volumeID, volumeName: volumeName, folder: folder, volumes: volumes, failAfterBytes: nil)
    }

    init(
        id: String, volumeID: String, volumeName: String, folder: String, volumes: any VolumeFinding, failAfterBytes: Int64?
    ) {
        self.id = id
        self.volumeID = volumeID
        self.volumeName = volumeName
        self.folder = folder
        self.volumes = volumes
        self.failAfterBytes = failAfterBytes
    }

    /// True while the drive is mounted.
    public var isConnected: Bool { lookUp() != nil }

    // MARK: - Visits

    /// One time that the drive is connected. While it is away, or before the app was open, anything can happen to its
    /// files, so what is known of them counts again only after a look at them.
    private struct Visit {
        var number = 0
        var isConnected = false
        var isUnchecked = false

        mutating func start() {
            number += 1
            isConnected = true
            isUnchecked = true
        }
    }
    private let current = Mutex(Visit())

    /// Counts the times that the drive was connected.
    public var visit: Int { current.withLock { $0.number } }

    /// True from the moment that the drive is seen until `checked`. A drive that was taken out before that stays
    /// unchecked. One that is away since its last check is as it was left.
    public var needsCheck: Bool {
        _ = lookUp()
        return current.withLock { $0.isUnchecked }
    }

    /// The drive was mounted, or the user asks: look at its files again. (Between two lookups it can go and come back.)
    public func startVisit() {
        guard lookUp() != nil else { return }
        current.withLock { $0.start() }
    }

    /// Everything that should be there is there, or is known to be missing. Counts only for the visit that was looked at.
    public func checked(visit: Int) {
        current.withLock { if $0.number == visit { $0.isUnchecked = false } }
    }

    /// Nobody looked at the files before the app quit, and the drive can be away now: it stays unchecked until a look.
    public func leaveUnchecked() {
        current.withLock { $0.isUnchecked = true }
    }

    /// Every lookup goes through here, so that no visit is missed.
    private func lookUp() -> DriveVolume? {
        let volume = volumes.volume(id: volumeID)
        current.withLock { visit in
            if volume == nil {
                visit.isConnected = false
            } else if !visit.isConnected {
                visit.start()
            }
        }
        return volume
    }

    // MARK: - Destination

    public func upload(
        _ r: UploadRequest,
        resume: Data?,
        saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try await onDrive { try await $0.upload(r, resume: resume, saveResume: saveResume, progress: progress) }
    }

    public func verify(_ r: UploadRequest) async throws -> Bool {
        try await verify(r, progress: { _ in })
    }

    public func verify(_ r: UploadRequest, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> Bool {
        try await onDrive { try await $0.verify(r, progress: progress) }
    }

    public func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await onDrive { try await $0.download(key: key, to: url, progress: progress) }
    }

    public func list(prefix: String) async throws -> [RemoteObject] {
        try await onDrive { try await $0.list(prefix: prefix) }
    }

    /// Never makes the folder: `makeFolder` does, when the user chooses the drive.
    public func checkConnection() async throws {
        let name = volumeName
        try await onDrive { local in
            guard FileManager.default.isWritableFile(atPath: local.root.path) else {
                throw DestinationError.misconfigured("Album cannot write to \(name). Check that the drive is not read-only.")
            }
        }
    }

    public func delete(key: String) async throws {
        try await onDrive { try await $0.delete(key: key) }
    }

    // MARK: - The folder

    /// Makes the backup folder on the drive, for a drive that the user has just chosen. Returns false when it was there.
    @discardableResult
    public func makeFolder() async throws -> Bool {
        let (volume, root) = try find()
        let wasThere = FileManager.default.fileExists(atPath: root.path)
        do {
            try LocalFolderDestination(id: id, root: volume.url, failAfterBytes: nil, driveName: volumeName)
                .makeFolders(to: root)
        } catch {
            guard isStill(volume) else { throw DestinationError.notConnected(name: volumeName) }
            throw error
        }
        return !wasThere
    }

    /// Whether the folder is on the drive. Never makes it.
    public func hasFolder() async throws -> Bool {
        let (volume, root) = try find()
        var isFolder: ObjCBool = false
        let isThere = FileManager.default.fileExists(atPath: root.path, isDirectory: &isFolder) && isFolder.boolValue
        guard isStill(volume) else { throw DestinationError.notConnected(name: volumeName) }
        return isThere
    }

    /// Runs `body` in the folder on the drive. An answer from a drive that is not there any more is no answer.
    private func onDrive<T>(_ body: (LocalFolderDestination) async throws -> T) async throws -> T {
        let (volume, root) = try find()
        let local = LocalFolderDestination(id: id, root: root, failAfterBytes: failAfterBytes, driveName: volumeName)
        do {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isFolder), isFolder.boolValue else {
                throw DestinationError.unreachable("The folder “\(folder)” is not on \(volumeName) any more.")
            }
            let result = try await body(local)
            guard isStill(volume) else { throw DestinationError.notConnected(name: volumeName) }
            return result
        } catch let error as CancellationError {
            throw error
        } catch {
            guard isStill(volume) else { throw DestinationError.notConnected(name: volumeName) }
            throw error
        }
    }

    private func find() throws -> (DriveVolume, URL) {
        try Self.validate(folder: folder)
        guard let volume = lookUp() else { throw DestinationError.notConnected(name: volumeName) }
        let root = volume.url.appendingPathComponent(folder, isDirectory: true)
        // A link in the folder's path can lead to another disk.
        guard volumes.volume(containing: root)?.id == volumeID else {
            guard isStill(volume) else { throw DestinationError.notConnected(name: volumeName) }
            throw DestinationError.unreachable("The folder “\(folder)” is not on \(volumeName) any more.")
        }
        return (volume, root)
    }

    private func isStill(_ volume: DriveVolume) -> Bool {
        lookUp()?.url == volume.url
    }

    /// The folder is a path below the volume's root, and never leaves it.
    public static func validate(folder: String) throws {
        let parts = folder.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw DestinationError.misconfigured("Choose a folder on the drive.")
        }
    }
}
