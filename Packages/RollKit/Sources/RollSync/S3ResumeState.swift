import Foundation

/// Resume state of a multipart upload. Saved after every completed part.
///
/// On resume the destination calls `ListParts`; the listing, not this state, decides which parts are done.
/// The state carries the upload id forward, records progress for diagnostics, and can ask for a restart.
public struct S3ResumeState: Codable, Sendable, Hashable {
    public var uploadID: String
    /// Part number → ETag of every part this process saw complete.
    public var parts: [Int: String]
    /// Set when S3 refused `CompleteMultipartUpload` for `uploadID` with a definite error. The next attempt
    /// aborts `uploadID` and starts a new multipart upload. Missing in older saved states means `false`.
    public var restartRequired: Bool
    /// The upload began without checksum headers, and its parts must not bring one. Missing means `false`.
    public var withoutChecksums: Bool

    public init(uploadID: String, parts: [Int: String], restartRequired: Bool = false, withoutChecksums: Bool = false) {
        self.uploadID = uploadID
        self.parts = parts
        self.restartRequired = restartRequired
        self.withoutChecksums = withoutChecksums
    }

    private enum CodingKeys: String, CodingKey {
        case uploadID, parts, restartRequired, withoutChecksums
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        uploadID = try container.decode(String.self, forKey: .uploadID)
        parts = try container.decode([Int: String].self, forKey: .parts)
        restartRequired = try container.decodeIfPresent(Bool.self, forKey: .restartRequired) ?? false
        withoutChecksums = try container.decodeIfPresent(Bool.self, forKey: .withoutChecksums) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uploadID, forKey: .uploadID)
        try container.encode(parts, forKey: .parts)
        if restartRequired { try container.encode(true, forKey: .restartRequired) }
        if withoutChecksums { try container.encode(true, forKey: .withoutChecksums) }
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> S3ResumeState {
        try JSONDecoder().decode(S3ResumeState.self, from: data)
    }
}

/// How a file is cut into multipart parts. Part numbers start at 1.
struct S3PartPlan: Sendable, Hashable {
    static let minPartSize = 5 << 20
    static let maxPartSize = 5 << 30
    static let maxParts = 10_000

    let byteCount: Int64
    let partSize: Int64
    let count: Int

    init(byteCount: Int64, partSize: Int) throws {
        guard (Self.minPartSize...Self.maxPartSize).contains(partSize) else {
            throw DestinationError.misconfigured("The S3 part size must be between 5 MiB and 5 GiB.")
        }
        guard byteCount > 0 else { throw DestinationError.misconfigured("A multipart upload needs at least one byte.") }
        let partSize = Int64(partSize)
        let count = (byteCount + partSize - 1) / partSize
        guard count <= Int64(Self.maxParts) else {
            throw DestinationError.misconfigured(
                "The file needs \(count) parts; S3 allows \(Self.maxParts). Use a larger part size.")
        }
        self.byteCount = byteCount
        self.partSize = partSize
        self.count = Int(count)
    }

    func range(of partNumber: Int) -> Range<Int64> {
        precondition((1...count).contains(partNumber), "part \(partNumber) is outside 1...\(count)")
        let start = Int64(partNumber - 1) * partSize
        return start..<min(start + partSize, byteCount)
    }

    /// Keeps the listed parts that belong to this plan and have the expected size and an ETag.
    /// A part with another size (for example from a different part size setting) is uploaded again.
    func usableParts(_ listed: [S3ListedPart]) -> [Int: S3ListedPart] {
        var usable: [Int: S3ListedPart] = [:]
        for part in listed where (1...count).contains(part.partNumber) && !part.eTag.isEmpty {
            guard part.size == Int64(range(of: part.partNumber).count) else { continue }
            usable[part.partNumber] = part
        }
        return usable
    }

    func missingParts(given usable: [Int: S3ListedPart]) -> [Int] {
        (1...count).filter { usable[$0] == nil }
    }
}

/// A part as `ListParts` (or a finished `UploadPart`) reports it.
struct S3ListedPart: Sendable, Hashable {
    var partNumber: Int
    var eTag: String
    var size: Int64
    var checksumCRC64NVME: String?
}
