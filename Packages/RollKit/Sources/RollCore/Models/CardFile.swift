import Foundation
import GRDB

/// A file seen on a camera card. Unique on `cameraSerial` + `quickKey`, so the same file is
/// recognised without hashing it again.
public struct CardFile: Codable, Sendable, Hashable {
    public var id: Int64?
    public var cameraSerial: String
    public var quickKey: String
    public var relativePath: String
    public var contentHash: String?
    public var assetID: Int64?
    public var firstSeenAt: Date
    /// When Album deleted the file from its card; nil while it can still be there.
    public var cleanedAt: Date?

    public init(
        id: Int64? = nil,
        cameraSerial: String,
        quickKey: String,
        relativePath: String,
        contentHash: String? = nil,
        assetID: Int64? = nil,
        firstSeenAt: Date = Date(),
        cleanedAt: Date? = nil
    ) {
        self.id = id
        self.cameraSerial = cameraSerial
        self.quickKey = quickKey
        self.relativePath = relativePath
        self.contentHash = contentHash
        self.assetID = assetID
        self.firstSeenAt = firstSeenAt
        self.cleanedAt = cleanedAt
    }
}

extension CardFile: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "cardFile"

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
