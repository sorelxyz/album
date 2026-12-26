import Foundation
import GRDB

/// One photo or video in the library. `contentHash` (SHA-256 of the original) is unique.
public struct Asset: Codable, Sendable, Identifiable, Hashable {
    public var id: Int64?
    public var contentHash: String
    public var originalName: String
    public var kind: MediaKind
    public var captureDate: Date
    public var timeZoneOffsetSeconds: Int?
    public var byteSize: Int64
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var durationSeconds: Double?
    public var cameraModel: String?
    public var cameraSerial: String?
    public var lensModel: String?
    public var focalLength: Double?
    public var aperture: Double?
    public var shutterSeconds: Double?
    public var iso: Int?
    public var place: String?
    public var remoteID: String
    public var localPath: String?
    public var localVerified: Bool
    public var pinned: Bool
    public var importedAt: Date
    // MARK: - Pause and delete
    /// When the asset went to Recently Deleted; nil while it is in the library. Its row stays forever (a
    /// tombstone), so a card file of it is never imported again.
    public var deletedAt: Date?
    /// When the purge moved the local original to the Trash and removed the hot copy; nil before.
    public var purgedAt: Date?
    // MARK: - Favourites and AI edits
    public var isFavourite: Bool
    /// The photo that this AI edit was made from: always the first original, never another AI edit. The row of a purged
    /// original stays, so this stays too.
    public var aiSourceID: Int64?
    /// What the user asked for; nil for every asset that is no AI edit.
    public var aiPrompt: String?
    /// The backup of this AI edit has not started yet (`Catalog.releaseAIEdits`): it has no upload jobs.
    public var aiHeld: Bool
    // MARK: - Space
    /// When the user last opened, edited or exported it (`Catalog.noteUse`); nil when never. The import counts too, and is
    /// in `importedAt`.
    public var lastUsedAt: Date?

    public init(
        id: Int64? = nil,
        contentHash: String,
        originalName: String,
        kind: MediaKind,
        captureDate: Date,
        timeZoneOffsetSeconds: Int? = nil,
        byteSize: Int64,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        durationSeconds: Double? = nil,
        cameraModel: String? = nil,
        cameraSerial: String? = nil,
        lensModel: String? = nil,
        focalLength: Double? = nil,
        aperture: Double? = nil,
        shutterSeconds: Double? = nil,
        iso: Int? = nil,
        place: String? = nil,
        remoteID: String,
        localPath: String? = nil,
        localVerified: Bool = false,
        pinned: Bool = false,
        importedAt: Date = Date(),
        deletedAt: Date? = nil,
        purgedAt: Date? = nil,
        isFavourite: Bool = false,
        aiSourceID: Int64? = nil,
        aiPrompt: String? = nil,
        aiHeld: Bool = false,
        lastUsedAt: Date? = nil
    ) {
        self.id = id
        self.contentHash = contentHash
        self.originalName = originalName
        self.kind = kind
        self.captureDate = captureDate
        self.timeZoneOffsetSeconds = timeZoneOffsetSeconds
        self.byteSize = byteSize
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.cameraModel = cameraModel
        self.cameraSerial = cameraSerial
        self.lensModel = lensModel
        self.focalLength = focalLength
        self.aperture = aperture
        self.shutterSeconds = shutterSeconds
        self.iso = iso
        self.place = place
        self.remoteID = remoteID
        self.localPath = localPath
        self.localVerified = localVerified
        self.pinned = pinned
        self.importedAt = importedAt
        self.deletedAt = deletedAt
        self.purgedAt = purgedAt
        self.isFavourite = isFavourite
        self.aiSourceID = aiSourceID
        self.aiPrompt = aiPrompt
        self.aiHeld = aiHeld
        self.lastUsedAt = lastUsedAt
    }
}

extension Asset {
    /// `originalName` as the name of one file. The name can come from a cloud, where it can be anything, also a path: the
    /// rule is the one of `restore.sh`.
    public var fileName: String { Self.fileName(originalName, id: remoteID) }

    public static func fileName(_ name: String, id: String) -> String {
        let name = String(name.map { $0 == "/" || $0 == "\0" ? "_" : $0 })
        return ["", ".", ".."].contains(name) ? PathPart.safe(id) : name
    }
}

extension Asset: FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "asset"

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
