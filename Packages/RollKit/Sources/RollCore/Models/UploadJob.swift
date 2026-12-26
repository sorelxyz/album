import Foundation
import GRDB

public enum UploadStatus: String, Codable, Sendable {
    case pending, uploading, uploaded, verified, failed
    /// The job will never run again (its destination moved and the object is not at the new place). The
    /// row stays so that its `remoteKey` is never used for other content; the object is staged again under
    /// a new key. `dueJobs` never returns it and it never counts as verified.
    case retired
    // MARK: - Pause and delete
    /// The asset is in Recently Deleted: the job does not run (`dueJobs` never returns it, an upload in flight
    /// stops at its next durable step and never marks it verified) and it never counts as open or verified.
    /// Restore makes it `pending` again; the purge retires it.
    case cancelled
    // MARK: - Recovery
    /// A recovery found the object in a listing, or in the catalog copy of a place that is not listed yet, and its
    /// checksum was not checked on this Mac. It never counts as verified and never as an open upload: the recovery
    /// checks it (`RecoveryItem`). An unknown checksum is an empty `sha256Hex`.
    case unchecked
}

/// What a remote object holds. `snapshot`, `key` and `library` objects belong to no asset.
public enum ObjectRole: String, Codable, Sendable {
    case original, sidecar, snapshot, key
    /// The library information (`library/`): which library the backup holds and which Mac is active.
    case library
    /// The small copy of a photo for viewing and editing (`<remoteID>.edit.age`). It never counts for "safe".
    case editing
}

/// One object to upload to one destination. Unique on `destinationID` + `remoteKey`.
public struct UploadJob: Codable, Sendable, Hashable {
    public var id: Int64?
    /// Nil for `snapshot` and `key` jobs.
    public var assetID: Int64?
    public var role: ObjectRole
    public var destinationID: String
    public var remoteKey: String
    public var localFile: String
    public var byteCount: Int64
    public var sha256Hex: String
    /// The CRC-64 checksum stored as the bit pattern of a `UInt64` (SQLite has no unsigned
    /// 64-bit integer). Use `crc64Unsigned` to read or write the checksum value.
    public var crc64: Int64
    public var status: UploadStatus
    public var attempts: Int
    public var nextAttemptAt: Date?
    public var lastError: String?
    public var resumeState: Data?
    public var updatedAt: Date

    public init(
        id: Int64? = nil,
        assetID: Int64?,
        role: ObjectRole,
        destinationID: String,
        remoteKey: String,
        localFile: String,
        byteCount: Int64,
        sha256Hex: String,
        crc64: Int64,
        status: UploadStatus = .pending,
        attempts: Int = 0,
        nextAttemptAt: Date? = nil,
        lastError: String? = nil,
        resumeState: Data? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.assetID = assetID
        self.role = role
        self.destinationID = destinationID
        self.remoteKey = remoteKey
        self.localFile = localFile
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.crc64 = crc64
        self.status = status
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.lastError = lastError
        self.resumeState = resumeState
        self.updatedAt = updatedAt
    }

    /// The CRC-64 checksum as an unsigned value.
    public var crc64Unsigned: UInt64 {
        get { UInt64(bitPattern: crc64) }
        set { crc64 = Int64(bitPattern: newValue) }
    }
}

extension UploadJob: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "uploadJob"

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
