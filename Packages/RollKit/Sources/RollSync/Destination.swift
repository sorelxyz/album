import Foundation

/// One object to store on a destination: a local file, the key to store it under, and its known checksums.
public struct UploadRequest: Sendable, Hashable {
    public var localFile: URL
    public var key: String
    public var byteCount: Int64
    /// Lowercase hex SHA-256 of the whole file.
    public var sha256Hex: String
    /// CRC-64/NVME of the whole file (see `CRC64NVME`).
    public var crc64: UInt64

    public init(localFile: URL, key: String, byteCount: Int64, sha256Hex: String, crc64: UInt64) {
        self.localFile = localFile
        self.key = key
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.crc64 = crc64
    }
}

public struct TransferProgress: Sendable, Hashable {
    public var bytesDone: Int64
    public var bytesTotal: Int64

    public init(bytesDone: Int64, bytesTotal: Int64) {
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
    }
}

public struct RemoteObject: Sendable, Hashable {
    public var key: String
    public var size: Int64

    public init(key: String, size: Int64) {
        self.key = key
        self.size = size
    }
}

/// A place that keeps copies of encrypted objects.
///
/// `delete(key:)` exists only for assets the user deleted: the engine calls it after Recently Deleted
/// (30 days or "Delete now"), and for the OVH copy only with a key the user pastes for that one action.
public protocol Destination: Sendable {
    var id: String { get }

    /// Stores `r.localFile` under `r.key`.
    ///
    /// - `resume`: the last data this destination passed to `saveResume` for the same request, or `nil`.
    /// - `saveResume`: called with opaque resume data whenever more of the upload is durable. Persist it and pass
    ///   it back as `resume` after a crash or an error.
    ///
    /// Uploading an object that is already stored with the same content is a no-op. An existing object with
    /// other content under the same key is never overwritten: the call throws `DestinationError.remoteFileChanged`.
    func upload(
        _ r: UploadRequest,
        resume: Data?,
        saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws

    /// Asks the destination to check the stored object against `r`. Returns `false` when the object is missing
    /// or its size or checksum differs.
    func verify(_ r: UploadRequest) async throws -> Bool

    /// `verify(_:)` that reports how much was read, for a place that has to read the object back.
    func verify(_ r: UploadRequest, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> Bool

    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws

    /// Lists stored objects whose key starts with `prefix`. Unfinished uploads are not listed.
    func list(prefix: String) async throws -> [RemoteObject]

    func checkConnection() async throws

    // MARK: - Pause and delete

    /// Deletes the object stored under `key`: every version of it where the destination keeps versions, and
    /// an unfinished upload of it that this destination owns. A missing object is success.
    ///
    /// - Throws: `DestinationError.locked(until:)` when an Object Lock retention refuses the delete (the
    ///   other versions are still tried); `DestinationError.accessDenied` when the credentials may not delete.
    func delete(key: String) async throws
}

extension Destination {
    /// Most places make the checksum themselves and have nothing to report.
    public func verify(
        _ r: UploadRequest, progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> Bool {
        try await verify(r)
    }

    /// Destinations that cannot delete (test doubles) refuse every delete.
    public func delete(key: String) async throws {
        throw DestinationError.misconfigured("This destination cannot delete objects.")
    }
}

public enum DestinationError: Error, Equatable {
    case unreachable(String)
    case authenticationFailed
    case verificationMismatch
    case remoteFileChanged
    case misconfigured(String)
    // MARK: - Pause and delete
    /// An Object Lock retention refused the delete. `until` is the retain-until date when the server told it.
    case locked(until: Date?)
    /// The credentials may not delete (HTTP 403 or a refused key).
    case accessDenied
    // MARK: - External drives
    /// The drive with this name is not connected. Not an error of the backup: it waits for the drive.
    case notConnected(name: String)
    /// The drive is full or read-only, in one sentence for the user. No file fits there until they change that.
    case takesNoFiles(String)
    // MARK: - Trusted servers
    /// The user did not trust the key of this server yet. No user name and no password went to it.
    case serverNotTrusted
    /// The server shows another key than the one that the user trusted. No user name and no password went to it.
    case serverKeyChanged
}

extension DestinationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unreachable(let detail): "The destination is not reachable: \(detail)"
        case .authenticationFailed: "The destination refused the user name or password."
        case .verificationMismatch: "The destination's checksum does not match the local file."
        case .remoteFileChanged: "Another file is already stored under this name; it was not replaced."
        case .misconfigured(let detail): detail
        case .locked: "The place still keeps this file locked."
        case .accessDenied: "The saved key may not delete files."
        case .notConnected(let name): "Connect \(name)."
        case .takesNoFiles(let detail): detail
        case .serverNotTrusted: "Test the connection and trust the server's key first."
        case .serverKeyChanged:
            "The server shows another key than the one that you trusted, so Album did not send the password. "
                + "Ask who runs the server before you go on."
        }
    }
}

/// Rules for object keys that every destination enforces.
///
/// Keys look like `2026/12/<remoteID>.age` or `catalog/roll-20261220-101500.sqlite.age`. Only ASCII letters,
/// digits, `.`, `_` and `-` are allowed in a path component, so a key is safe in a file system path, an SFTP
/// path and an unquoted SSH command argument (Hetzner's restricted shell has no quoting guarantees).
enum ObjectKey {
    /// Suffix of an unfinished upload on file-based destinations.
    static let partialSuffix = ".partial"
    /// Hetzner Storage Box (and most file systems) limit a file name to 255 bytes; the `.partial` name must fit.
    static let maxComponentBytes = 255 - partialSuffix.utf8.count

    static func validate(_ key: String) throws {
        let components = key.split(separator: "/", omittingEmptySubsequences: false)
        guard !key.isEmpty, !components.isEmpty else { throw DestinationError.misconfigured("The object key is empty.") }
        for component in components {
            try validateComponent(component, in: key)
        }
    }

    /// Validates a configured root path such as `roll` or `/home/roll`. A leading `/` is allowed.
    static func validateRoot(_ path: String) throws {
        var trimmed = Substring(path)
        if trimmed.hasPrefix("/") { trimmed = trimmed.dropFirst() }
        while trimmed.hasSuffix("/") { trimmed = trimmed.dropLast() }
        if trimmed.isEmpty { return }
        for component in trimmed.split(separator: "/", omittingEmptySubsequences: false) {
            try validateComponent(component, in: path)
        }
    }

    private static func validateComponent(_ component: Substring, in key: String) throws {
        guard !component.isEmpty, component != ".", component != ".." else {
            throw DestinationError.misconfigured("The path \"\(key)\" has an empty, \".\" or \"..\" component.")
        }
        guard component.utf8.count <= maxComponentBytes else {
            throw DestinationError.misconfigured("A name in \"\(key)\" is longer than \(maxComponentBytes) bytes.")
        }
        guard component.first != "-",
              component.unicodeScalars.allSatisfy({ $0.isASCII && (allowed.contains($0)) })
        else {
            throw DestinationError.misconfigured("The path \"\(key)\" contains a character that is not allowed.")
        }
    }

    private static let allowed: Set<Unicode.Scalar> = {
        var set = Set<Unicode.Scalar>("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".unicodeScalars)
        set.formUnion("._-".unicodeScalars)
        return set
    }()

    /// Joins a root path and a key with exactly one `/`.
    static func join(_ root: String, _ key: String) -> String {
        var root = root
        while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
        if root.isEmpty { return key }
        if root == "/" { return "/" + key }
        return root + "/" + key
    }
}

extension Data {
    var lowercaseHex: String { map { String(format: "%02x", $0) }.joined() }
}
