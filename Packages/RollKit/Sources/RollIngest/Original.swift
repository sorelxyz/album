import CryptoKit
import Foundation

/// The file is not the one the catalog knows: it is cut or changed, or it is another photo or video. Nothing that stands
/// in for an original may be made from it.
public struct OriginalDamagedError: Error, Sendable, Equatable {
    public let path: String

    public init(path: String) { self.path = path }
}

/// Reads an original and proves that it is the one with this content hash (the catalog's: SHA-256, lowercase hex).
///
/// Only the hash can tell. The decoders make a whole picture of half a file and report no error, and they do it in the
/// same way each time, so no comparison of two decodes finds it.
enum Original {
    /// The whole file, read once. What is made from these bytes is made from what was hashed, whatever happens to the
    /// file or its disk afterwards.
    static func bytes(of url: URL, contentHash: String) throws -> Data {
        // Never mapped: a mapped file is read when the decoder asks for it, not now.
        let bytes = try Data(contentsOf: url, options: [])
        guard VerifiedCopier.hex(SHA256.hash(data: bytes)) == contentHash
        else { throw OriginalDamagedError(path: url.path) }
        return bytes
    }

    /// For a file that is too large for the memory: it is read once for the hash, and again by whoever uses it.
    static func check(_ url: URL, contentHash: String) throws {
        guard try VerifiedCopier.sha256(of: url, isCancelled: { Task.isCancelled }).0 == contentHash
        else { throw OriginalDamagedError(path: url.path) }
    }
}
