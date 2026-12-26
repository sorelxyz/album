import Foundation
import GRDB

/// Which library a catalog belongs to, and which Mac wrote it. One row per catalog, so every catalog copy says which Mac
/// made it.
public struct LibraryRow: Codable, Sendable, Hashable {
    /// Always 1: a catalog holds one library.
    public private(set) var id: Int64 = 1
    public var libraryID: String
    /// A random id of this Mac for this catalog.
    public var macID: String
    public var macName: String?
    /// A digest of `macID` and the hardware: a catalog that was moved to another Mac does not match there. Nil when the
    /// hardware could not be read.
    public var hardware: String?
    public var createdAt: Date
    /// When a recovery put this catalog in place; nil for a library that was made on this Mac.
    public var recoveredAt: Date?
    /// The keys (`age1…`) of a recovered library. The engine takes them over when it stopped before it saved its settings.
    public var dailyRecipient: String?
    public var recoveryRecipient: String?
    /// False after only the keys were restored: the catalog does not hold the library of the backup.
    public var isLoaded: Bool
    /// This Mac must still write the library information that names it as the active Mac.
    public var mustClaim: Bool
    /// The library information that this Mac wrote and has not seen in a cloud yet (`<number>-<suffix>`).
    public var claimName: String?
    /// The newest library information in a cloud that named this Mac as the active one. It tells a recovery which catalog
    /// copy is the newer one when the library moved between Macs: their clocks do not.
    public var informationName: String?
    /// The newest `remoteDeletion.id` that a catalog copy in a cloud knows from before this row was made.
    public var knownDeletionID: Int64
    /// Files in the backup that the recovery could not read the details of.
    public var unknownFiles: Int
    /// The newest catalog copy and the library information (`<number>-<suffix>`) that the recovery saw in the clouds, and the
    /// information under which that copy was made. A newer one means that another Mac went on with the library.
    public var seenCopy: String?
    public var seenCopyTurn: String?
    public var seenInformation: String?
    /// A digest of the library as the recovery put it in place: it tells whether the user changed something since.
    public var loadedDigest: String?

    public init(
        libraryID: String, macID: String, macName: String?, hardware: String?, createdAt: Date, recoveredAt: Date? = nil,
        dailyRecipient: String? = nil, recoveryRecipient: String? = nil, isLoaded: Bool = true, mustClaim: Bool = false,
        claimName: String? = nil, informationName: String? = nil, knownDeletionID: Int64 = 0, unknownFiles: Int = 0,
        seenCopy: String? = nil, seenCopyTurn: String? = nil, seenInformation: String? = nil, loadedDigest: String? = nil
    ) {
        self.libraryID = libraryID
        self.macID = macID
        self.macName = macName
        self.hardware = hardware
        self.createdAt = createdAt
        self.recoveredAt = recoveredAt
        self.dailyRecipient = dailyRecipient
        self.recoveryRecipient = recoveryRecipient
        self.isLoaded = isLoaded
        self.mustClaim = mustClaim
        self.claimName = claimName
        self.informationName = informationName
        self.knownDeletionID = knownDeletionID
        self.unknownFiles = unknownFiles
        self.seenCopy = seenCopy
        self.seenCopyTurn = seenCopyTurn
        self.seenInformation = seenInformation
        self.loadedDigest = loadedDigest
    }
}

extension LibraryRow: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "libraryInfo"
}

/// A photo that a recovery still works on.
public struct RecoveryItem: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable {
        /// Its original is in a cloud and must come to this Mac.
        case fill
        /// Its picture is here; its objects in the clouds are not checked yet.
        case check
        /// Finished. The row stays until the whole recovery is finished, so that its progress can be counted.
        case done
        /// Its original is in no cloud that Album can read: it waits for its file.
        case waiting
    }

    public enum Reason: String, Codable, Sendable {
        /// The catalog copy never saw it in a cloud.
        case neverUploaded
        /// It was in a cloud, and no cloud has it now.
        case missing
        /// It was in a cloud copy that is not connected or did not answer.
        case otherCopy
        /// It is only in a place whose storage class takes hours to read.
        case archived
    }

    public var assetID: Int64
    public var state: State
    public var reason: Reason?
    /// A file on this Mac that can be the original. Its content is checked before it counts.
    public var localCandidate: String?
    /// The thumbnails on this Mac already show the photo with its edit.
    public var keepsThumbnails: Bool
    /// It waits for its file, and the objects that a listing found for it are not checked yet.
    public var needsCheck: Bool
    /// It waits for more room on this Mac: to keep its original, or to download what it needs next.
    public var needsSpace: Bool
    /// When the user last asked for this photo: it goes to the front.
    public var wantedAt: Date?
    public var attempts: Int
    public var nextAttemptAt: Date?
    public var lastError: String?
    /// Its editing copy and its thumbnails are on this Mac; only its original is not yet.
    public var hasCopy: Bool

    public init(
        assetID: Int64, state: State, reason: Reason? = nil, localCandidate: String? = nil, keepsThumbnails: Bool = false,
        needsCheck: Bool = false, needsSpace: Bool = false, wantedAt: Date? = nil, attempts: Int = 0, nextAttemptAt: Date? = nil,
        lastError: String? = nil, hasCopy: Bool = false
    ) {
        self.assetID = assetID
        self.state = state
        self.reason = reason
        self.localCandidate = localCandidate
        self.keepsThumbnails = keepsThumbnails
        self.needsCheck = needsCheck
        self.needsSpace = needsSpace
        self.wantedAt = wantedAt
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.lastError = lastError
        self.hasCopy = hasCopy
    }
}

extension RecoveryItem: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "recoveryItem"
}

/// A photo that comes into a catalog from a details file or from another catalog.
public struct RecoveredPhoto: Sendable {
    public struct StoredEdit: Sendable, Hashable {
        /// The recipe as the catalog stores it (JSON).
        public var recipe: String
        public var updatedAt: Date

        public init(recipe: String, updatedAt: Date) {
            self.recipe = recipe
            self.updatedAt = updatedAt
        }
    }

    /// What the user did by hand with the group of a photo.
    public enum GroupByHand: Sendable, Hashable {
        /// Taken out of its group.
        case alone
        /// `of` is the number of the group in the catalog that this comes from: the same one for photos that belong together.
        case member(of: Int64, isTop: Bool)
    }

    /// What the user did with the photo.
    public struct Extras: Sendable {
        public var collections: [String]
        public var cardFiles: [CardFile]
        public var edit: StoredEdit?
        public var isFavourite: Bool
        /// For a photo without a location.
        public var place: String?
        /// Nil when the user did nothing with its group.
        public var group: GroupByHand?

        public init(
            collections: [String] = [], cardFiles: [CardFile] = [], edit: StoredEdit? = nil, isFavourite: Bool = false
        ) {
            self.collections = collections
            self.cardFiles = cardFiles
            self.edit = edit
            self.isFavourite = isFavourite
        }
    }

    public var asset: Asset
    public var subjects: [(label: String, confidence: Double)]
    public var extras: Extras
    public var jobs: [UploadJob]
    /// Its `assetID` is set when the asset has its id.
    public var item: RecoveryItem?
    /// The original of an AI edit, by the name of its remote object or by its content.
    public var aiSourceRemoteID: String?
    public var aiSourceHash: String?

    public init(
        asset: Asset, subjects: [(label: String, confidence: Double)] = [], extras: Extras = Extras(),
        jobs: [UploadJob] = [], item: RecoveryItem? = nil, aiSourceRemoteID: String? = nil, aiSourceHash: String? = nil
    ) {
        self.asset = asset
        self.subjects = subjects
        self.extras = extras
        self.jobs = jobs
        self.item = item
        self.aiSourceRemoteID = aiSourceRemoteID
        self.aiSourceHash = aiSourceHash
    }
}

/// The changes of `Catalog.apply(_:now:)`.
public struct RecoveryChanges: Sendable {
    public var photos: [RecoveredPhoto] = []
    /// For assets that the catalog has.
    public var extras: [(assetID: Int64, extras: RecoveredPhoto.Extras)] = []
    /// One whose id the catalog has is left out.
    public var presets: [StoredPreset] = []
    public var newJobs: [UploadJob] = []
    public var changedJobs: [UploadJob] = []
    public var items: [RecoveryItem] = []
    /// Assets whose recovery row goes.
    public var finishedItems: [Int64] = []
    /// Places whose listing is part of these changes: they do not wait for one any more.
    public var listedPlaces: [String] = []

    public init() {}

    public var isEmpty: Bool {
        photos.isEmpty && extras.isEmpty && newJobs.isEmpty && changedJobs.isEmpty && items.isEmpty
            && finishedItems.isEmpty && listedPlaces.isEmpty && presets.isEmpty
    }
}
