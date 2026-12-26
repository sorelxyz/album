import Foundation
import GRDB

/// One remote object of a purged asset that must be deleted from one destination. The hot copy is deleted
/// during the purge with the stored login; the OVH copy only with a key the user pastes, once its Object
/// Lock retention ended (`eligibleAt`).
public struct RemoteDeletion: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable {
        case pending, done
    }

    public var id: Int64?
    public var assetID: Int64
    public var destinationID: String
    public var remoteKey: String
    public var status: Status
    /// Not tried before this time (the end of the Object Lock retention, as far as Roll knows).
    public var eligibleAt: Date
    public var lastError: String?
    public var updatedAt: Date

    public init(
        id: Int64? = nil, assetID: Int64, destinationID: String, remoteKey: String, status: Status = .pending,
        eligibleAt: Date, lastError: String? = nil, updatedAt: Date
    ) {
        self.id = id
        self.assetID = assetID
        self.destinationID = destinationID
        self.remoteKey = remoteKey
        self.status = status
        self.eligibleAt = eligibleAt
        self.lastError = lastError
        self.updatedAt = updatedAt
    }
}

extension RemoteDeletion: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "remoteDeletion"

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
