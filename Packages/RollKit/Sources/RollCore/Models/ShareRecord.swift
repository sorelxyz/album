import Foundation
import GRDB

/// A link to an album, with everything that is needed to change it or to stop it. It holds keys: never log it.
public struct ShareRecord: Codable, Sendable, Hashable, Identifiable {
    public enum State: String, Codable, Sendable {
        /// The files for the last request go up. A link that people have already keeps working meanwhile.
        case working
        case ready
        /// Its files are being deleted. It stays in the catalog until the storage has none of them.
        case stopping
        /// It came from another Mac in the middle of an upload. It waits for the user: an update, or a stop.
        case held
    }

    /// What is known of the list in the storage while `published` is nil.
    public enum ListMark: String, Codable, Sendable {
        /// It can be there: it was sent and nothing answered, or another Mac could send it after this catalog was copied.
        case maybe
        /// The storage showed it to a visitor. This Mac does not know what is in it.
        case there
        /// It can be there. But only this Mac had the link when the library came back, so the user can also have stopped it on
        /// the other Mac. Nothing goes up before the storage said which of the two is true.
        case kept
    }

    /// The name of its folder in the storage.
    public var id: String
    /// Nil when the album is gone.
    public var collectionID: Int64?
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var allowsRAW: Bool
    public var hasPassword: Bool
    public var linkKey: Data
    public var salt: Data
    public var shareKey: Data
    /// Where its files are, so that a link can be stopped after the settings changed.
    public var endpoint: String
    public var region: String
    public var bucket: String
    public var publicAddress: String
    public var state: State
    public var revision: Int
    /// The list that visitors see, as this Mac sent it.
    public var published: Data?
    public var listMark: ListMark?
    /// Why the last try did not work, in words for the user.
    public var problem: String?

    public init(
        id: String, collectionID: Int64?, title: String, createdAt: Date, allowsRAW: Bool, hasPassword: Bool,
        linkKey: Data, salt: Data, shareKey: Data, endpoint: String, region: String, bucket: String, publicAddress: String
    ) {
        self.id = id
        self.collectionID = collectionID
        self.title = title
        self.createdAt = createdAt
        updatedAt = createdAt
        self.allowsRAW = allowsRAW
        self.hasPassword = hasPassword
        self.linkKey = linkKey
        self.salt = salt
        self.shareKey = shareKey
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.publicAddress = publicAddress
        state = .working
        revision = 1
    }
}

extension ShareRecord {
    /// People can open the link.
    public var isOpen: Bool { published != nil || listMark == .there }
    /// Nobody knows whether they can.
    public var mayBeOpen: Bool { !isOpen && listMark != nil }
}

extension ShareRecord: FetchableRecord, PersistableRecord, CustomStringConvertible {
    public static let databaseTableName = "share"
    public var description: String { "share \(id) (\(state.rawValue))" }
}

/// A photo or video of a link, as it was when the link was made or updated.
public struct ShareItemRecord: Codable, Sendable, Hashable {
    public enum LeftOut: String, Codable, Sendable {
        /// The video is too large for a link.
        case size
        /// macOS cannot read the file.
        case unreadable
        /// Album or the Mac stopped each time while the video was made. Only the user tries it again.
        case interrupted
    }

    public var shareID: String
    public var assetID: Int64
    public var position: Int
    public var source: String
    public var leftOut: LeftOut?

    public init(shareID: String, assetID: Int64, position: Int, source: String, leftOut: LeftOut? = nil) {
        self.shareID = shareID
        self.assetID = assetID
        self.position = position
        self.source = source
        self.leftOut = leftOut
    }
}

extension ShareItemRecord: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "shareItem"
}

/// One encrypted file of a link. Its id names one content forever: a file that is made again gets a new id.
public struct ShareFileRecord: Codable, Sendable, Hashable, Identifiable {
    public enum Role: String, Codable, Sendable { case preview, jpg, raw, video }

    public var id: String
    public var shareID: String
    public var assetID: Int64
    public var role: Role
    public var source: String
    public var width: Int
    public var height: Int
    /// Before the encryption.
    public var bytes: Int64
    /// The storage has all of it. False: maybe a part, or nothing.
    public var isStored: Bool

    public init(
        id: String, shareID: String, assetID: Int64, role: Role, source: String, width: Int, height: Int, bytes: Int64,
        isStored: Bool = false
    ) {
        self.id = id
        self.shareID = shareID
        self.assetID = assetID
        self.role = role
        self.source = source
        self.width = width
        self.height = height
        self.bytes = bytes
        self.isStored = isStored
    }
}

extension ShareFileRecord: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "shareFile"
}

/// A photo or video that is in an album now, with its edits.
public struct AlbumItem: Sendable, Hashable {
    public var asset: Asset
    /// The recipe as the catalog has it (JSON).
    public var recipe: String?

    public init(asset: Asset, recipe: String?) {
        self.asset = asset
        self.recipe = recipe
    }
}
