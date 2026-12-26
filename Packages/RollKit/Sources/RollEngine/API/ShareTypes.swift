import Foundation

/// A link to an album. It holds the key of the link: never log it.
public struct ShareSummary: Sendable, Codable, Hashable, Identifiable {
    public enum State: Sendable, Codable, Hashable {
        /// Files go up: the photos and videos that are done, of all of them.
        case preparing(done: Int, total: Int)
        case ready
        /// The files are being deleted. Until this link is gone from `shares()`, people can still open it.
        case stopping
        /// The last try did not work, for this reason. Album tries again by itself.
        case failed(String)
    }

    public var id: String
    /// The name of the album; nil when the album is gone.
    public var collection: String?
    /// What people read above the photos.
    public var title: String
    public var url: URL
    public var hasPassword: Bool
    public var allowsRAW: Bool
    public var state: State
    /// Photos and videos that were added, removed or edited since the link was made or updated.
    public var changesSince: Int
    /// The names of what the link leaves out: videos that are too large, and files that macOS cannot read.
    public var leftOut: [String]
    /// The names of the videos that it leaves out because Album or the Mac stopped each time while they were made. Only
    /// `retryShareVideos` tries them again. Nil: none.
    public var interrupted: [String]?
    /// People can open the link: its first upload is complete.
    public var isOpen: Bool
    /// Nobody knows whether people can open it: the storage did not answer to the last file, or the link comes from another
    /// Mac that went on after the last copy of the library data. False when `isOpen` is true.
    public var mayBeOpen: Bool
    /// People can download RAW files: the user allows it, and the album has some.
    public var hasRAW: Bool { rawFiles ?? 0 > 0 }
    /// How many of its photos have their RAW file in the link.
    public var rawFiles: Int?
    /// While it stops: why the last try to delete the files did not work.
    public var problem: String?
    /// Why nothing goes on now. No failure.
    public var waits: ShareWait?
    /// Where its files are. The settings can have lost it: a new Mac knows the links, and not their storage.
    public var bucket: ShareBucket?

    public init(
        id: String, collection: String?, title: String, url: URL, hasPassword: Bool, allowsRAW: Bool, state: State,
        changesSince: Int = 0, leftOut: [String] = [], isOpen: Bool = false, problem: String? = nil,
        waits: ShareWait? = nil, bucket: ShareBucket? = nil, rawFiles: Int? = nil, mayBeOpen: Bool = false,
        interrupted: [String]? = nil
    ) {
        self.id = id
        self.collection = collection
        self.title = title
        self.url = url
        self.hasPassword = hasPassword
        self.allowsRAW = allowsRAW
        self.state = state
        self.changesSince = changesSince
        self.leftOut = leftOut
        self.isOpen = isOpen
        self.problem = problem
        self.waits = waits
        self.bucket = bucket
        self.rawFiles = rawFiles
        self.mayBeOpen = mayBeOpen
        self.interrupted = interrupted
    }
}

extension ShareSummary: CustomStringConvertible {
    public var description: String { "share \(id) (\(state))" }
}

/// What the files of a link wait for.
public enum ShareWait: Sendable, Codable, Hashable {
    /// The same reasons as for the backup: "Pause uploads", the network, the battery, the keys.
    case paused(PauseReason)
    /// An import, or files that have no backup yet.
    case backup
    /// Nothing goes on before the user updates the link or stops it.
    case user
    /// Only videos are left to make, and this Mac is hot or in Low Power Mode.
    case videos
    /// No backup place said yet that this is still the active Mac: another one can have changed or stopped the link.
    case backupPlace
    /// This Mac had the link before the library moved, and the other Mac can have stopped it: Album looks in the storage first.
    case look
    /// The files of a photo that leaves the link go at once. But no backup place answers, so the list of the link cannot change yet.
    case listOfPhotos
}

/// The bucket that has the files of a link.
public struct ShareBucket: Sendable, Codable, Hashable {
    public var endpoint: String
    public var region: String
    public var bucket: String
    /// Only an address of the user's own, not the one of the bucket.
    public var publicAddress: String?

    public init(endpoint: String, region: String, bucket: String, publicAddress: String? = nil) {
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.publicAddress = publicAddress
    }
}

/// What a link to an album would hold, before anybody makes it.
public struct SharePlan: Sendable, Codable, Hashable {
    public var collection: String
    public var photos: Int
    public var videos: Int
    /// How many of the photos have a RAW file.
    public var rawFiles: Int
    /// About how much goes up without the RAW files.
    public var bytes: Int64
    /// How much the RAW files add.
    public var rawBytes: Int64
    /// The names of the videos that are too large for a link.
    public var leftOut: [String]

    public init(
        collection: String, photos: Int, videos: Int, rawFiles: Int, bytes: Int64, rawBytes: Int64, leftOut: [String]
    ) {
        self.collection = collection
        self.photos = photos
        self.videos = videos
        self.rawFiles = rawFiles
        self.bytes = bytes
        self.rawBytes = rawBytes
        self.leftOut = leftOut
    }
}

/// The public bucket that shared albums are read from. Its secret key is in the keychain.
public struct ShareStorageSettings: Sendable, Codable, Hashable {
    public var endpoint: String
    public var region: String
    public var bucket: String
    public var accessKeyID: String
    /// Where people read the files, when it is not the address of the bucket (a domain of your own, for example).
    public var publicAddress: String?
    /// "Test sharing" worked with these settings. The engine sets it.
    public var isTested: Bool

    public init(
        endpoint: String, region: String, bucket: String, accessKeyID: String, publicAddress: String? = nil,
        isTested: Bool = false
    ) {
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.accessKeyID = accessKeyID
        self.publicAddress = publicAddress
        self.isTested = isTested
    }

    /// Why sharing refuses a place in a Local Zone.
    public static let localZoneProblem = "Sharing does not work in a Local Zone, so make the bucket in another region."

    /// OVHcloud's Local Zones (`s3.us-east-lz-nyc-a.cloud.ovh.us`) take no public files, and every key of a project opens
    /// every bucket there.
    public var isInLocalZone: Bool {
        let host = URLComponents(string: endpoint.contains("://") ? endpoint : "https://" + endpoint)?.host ?? endpoint
        let labels = host.lowercased().split(separator: ".")
        // Only the name of the place: the domain can be the user's own.
        let place = labels.first == "s3" ? labels.dropFirst().first.map(String.init) ?? "" : ""
        return [place, region.lowercased()].contains { $0.contains("-lz-") }
    }

    /// Fields added after the first release decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        endpoint = try c.decode(String.self, forKey: .endpoint)
        region = try c.decode(String.self, forKey: .region)
        bucket = try c.decode(String.self, forKey: .bucket)
        accessKeyID = try c.decode(String.self, forKey: .accessKeyID)
        publicAddress = try c.decodeIfPresent(String.self, forKey: .publicAddress)
        isTested = try c.decodeIfPresent(Bool.self, forKey: .isTested) ?? false
    }
}
