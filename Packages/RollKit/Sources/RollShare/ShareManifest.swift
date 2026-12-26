import Foundation

/// The encrypted list of a share: the title, and every photo and video with the ids of its files.
///
/// The list is the one file that is written again under the same name ("Update link"). The same key with the same nonces
/// for two versions would give both away, so every write takes 16 new random bytes, the edition:
///
///     stored = edition || ShareCipher(JSON, file id "list.<edition as hex>")
public struct ShareManifest: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    static let editionSize = 16

    public let version: Int
    public let title: String
    public let createdAt: Date
    public let updatedAt: Date
    public let allowsRAW: Bool
    public let items: [Item]

    public struct Item: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case photo, video }

        public let kind: Kind
        /// The file name that people see and that "Download JPG" saves.
        public let name: String
        /// The pixels of the full picture with its edits, or of the video. The page takes the shape from them.
        public let width: Int
        public let height: Int
        public let date: ShareDate?
        /// The file id of the 2048 px JPEG, or of the poster of a video.
        public let preview: String
        /// The file ids of the full JPEG, the RAW file and the H.264 video.
        public let jpg: String?
        public let raw: String?
        public let video: String?
        /// The file name that "Download RAW" saves.
        public let rawName: String?
        /// The pixels of `preview`.
        public let posterSize: Size
        public let bytes: Bytes

        public init(
            kind: Kind, name: String, width: Int, height: Int, date: ShareDate?, preview: String, jpg: String? = nil,
            raw: String? = nil, rawName: String? = nil, video: String? = nil, posterSize: Size, bytes: Bytes
        ) {
            self.kind = kind
            self.name = name
            self.width = width
            self.height = height
            self.date = date
            self.preview = preview
            self.jpg = jpg
            self.raw = raw
            self.rawName = rawName
            self.video = video
            self.posterSize = posterSize
            self.bytes = bytes
        }

        fileprivate var withoutRAW: Item {
            Item(
                kind: kind, name: name, width: width, height: height, date: date, preview: preview, jpg: jpg, video: video,
                posterSize: posterSize, bytes: Bytes(preview: bytes.preview, jpg: bytes.jpg, video: bytes.video))
        }
    }

    public struct Size: Codable, Equatable, Sendable {
        public let width: Int
        public let height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    /// The sizes of the files before the encryption, for the progress of a download.
    public struct Bytes: Codable, Equatable, Sendable {
        public let preview: Int64
        public let jpg: Int64?
        public let raw: Int64?
        public let video: Int64?

        public init(preview: Int64, jpg: Int64? = nil, raw: Int64? = nil, video: Int64? = nil) {
            self.preview = preview
            self.jpg = jpg
            self.raw = raw
            self.video = video
        }
    }

    /// Without `allowsRAW` the items lose every trace of their RAW files here, whatever the caller passed.
    public init(title: String, createdAt: Date, updatedAt: Date, allowsRAW: Bool, items: [Item]) {
        version = Self.currentVersion
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.allowsRAW = allowsRAW
        self.items = allowsRAW ? items : items.map(\.withoutRAW)
    }

    // MARK: - Encryption

    /// The bytes of the file `list`, different for every call.
    public func stored(secret: ShareSecret) throws -> Data {
        let ids = items.flatMap { [$0.preview, $0.jpg, $0.raw, $0.video].compactMap { $0 } }
        guard ids.allSatisfy(ShareFiles.isFileID) else { throw ShareError.invalidFileID }
        return try Self.seal(json(), edition: randomBytes(Self.editionSize), secret: secret)
    }

    /// Opens the bytes of the file `list`.
    public init(stored: Data, secret: ShareSecret) throws {
        guard stored.count > Self.editionSize else { throw ShareError.damaged }
        let key = ShareCipher.listKey(edition: Array(stored.prefix(Self.editionSize)), secret: secret)
        let json = try ShareCipher.decrypt(stored.dropFirst(Self.editionSize), key: key)
        // The version comes first: a newer list may have other fields.
        struct Head: Decodable { var version: Int }
        guard try JSONDecoder.share.decode(Head.self, from: json).version == Self.currentVersion else {
            throw ShareError.unsupportedVersion
        }
        self = try JSONDecoder.share.decode(ShareManifest.self, from: json)
    }

    func json() throws -> Data { try JSONEncoder.share.encode(self) }

    static func seal(_ json: Data, edition: [UInt8], secret: ShareSecret) throws -> Data {
        try Data(edition) + ShareCipher.encrypt(json, key: ShareCipher.listKey(edition: edition, secret: secret))
    }
}

/// The moment of a capture and the time zone of the camera, as one text: "2026-12-19T14:03:22+02:00". The page shows the
/// clock of the camera, wherever the visitor is.
public struct ShareDate: Codable, Equatable, Sendable {
    public let date: Date
    /// Seconds from GMT, in whole minutes.
    public let offsetSeconds: Int

    public init(_ date: Date, offsetSeconds: Int) {
        // The text has whole seconds.
        self.date = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        self.offsetSeconds = offsetSeconds / 60 * 60
    }

    init?(text: String) {
        guard let date = try? Date(text, strategy: Self.style(offsetSeconds: 0)) else { return nil }
        var offset = 0
        if let zone = text.wholeMatch(of: /.+([+-])(\d\d):(\d\d)/), let hours = Int(zone.2), let minutes = Int(zone.3) {
            offset = (zone.1 == "-" ? -1 : 1) * (hours * 3600 + minutes * 60)
        }
        self.init(date, offsetSeconds: offset)
    }

    var text: String { date.formatted(Self.style(offsetSeconds: offsetSeconds)) }

    private static func style(offsetSeconds: Int) -> Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: TimeZone(secondsFromGMT: offsetSeconds) ?? .gmt)
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard let date = ShareDate(text: try value.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "not an ISO 8601 date with a time zone")
        }
        self = date
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(text)
    }
}
