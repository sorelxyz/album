import Foundation

/// The names of the files of a share, relative to its folder `s/<share id>/`:
///
///     index.html and its parts   the page (`SharePage.files`)
///     share.json                 the only readable file (`ShareOpenFile`)
///     list                       the encrypted list (`ShareManifest.stored(secret:)`)
///     files/<file id>            every picture, video and RAW file (`ShareCipher`)
///
/// The first three can be written again under the same name, so a browser must ask for them every time
/// (`Cache-Control: no-cache`). A file with an id never changes.
public enum ShareFiles {
    public static let openFile = "share.json"
    public static let list = "list"

    public static func path(_ fileID: String) -> String { "files/\(fileID)" }

    /// A new file id: 128 random bits, 32 small hex digits. It is the name of the file and it is in its key.
    ///
    /// **One id names one content, forever.** The key and the nonces of a file follow from its id, so other bytes
    /// under a used id would give both files away. A changed photo gets a new id.
    public static func newFileID() -> String { randomHexID() }

    static func isFileID(_ text: String) -> Bool {
        text.utf8.count == 32 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    static func randomHexID() -> String { hexString(randomBytes(16)) }

    static func hexString(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// The link of a share: `<public address>/s/<share id>/index.html#<link key>`.
public enum ShareLink {
    /// A new share id: 128 random bits, 32 small hex digits.
    public static func newShareID() -> String { ShareFiles.randomHexID() }

    /// The folder of a share in the bucket, with a slash at the end.
    public static func folder(_ shareID: String) -> String { "s/\(shareID)/" }

    /// The whole link, with the key. Never log it.
    public static func url(publicAddress: URL, shareID: String, secret: ShareSecret) -> URL {
        var base = publicAddress.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        // The parts are an address that already is a URL, hex digits and base64url: nothing needs escaping.
        return URL(string: "\(base)/\(folder(shareID))index.html#\(secret.fragment)")!
    }
}

/// `share.json`: what the page needs before it has a key. It says nothing about the album.
public struct ShareOpenFile: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let salt: Data
    public let needsPassword: Bool
    public let iterations: Int

    public init(secret: ShareSecret) {
        version = Self.currentVersion
        salt = secret.salt
        needsPassword = secret.hasPassword
        iterations = ShareSecret.iterations
    }

    private enum CodingKeys: String, CodingKey { case version, salt, needsPassword, iterations }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        guard let salt = Base64URL.decode(try values.decode(String.self, forKey: .salt)) else {
            throw DecodingError.dataCorruptedError(forKey: .salt, in: values, debugDescription: "not base64url")
        }
        self.salt = salt
        needsPassword = try values.decode(Bool.self, forKey: .needsPassword)
        iterations = try values.decode(Int.self, forKey: .iterations)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(Base64URL.encode(salt), forKey: .salt)
        try values.encode(needsPassword, forKey: .needsPassword)
        try values.encode(iterations, forKey: .iterations)
    }

    public func data() throws -> Data { try JSONEncoder.share.encode(self) }
}

extension JSONEncoder {
    static var share: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var share: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
