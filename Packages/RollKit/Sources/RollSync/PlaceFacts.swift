import CryptoKit
import Foundation

/// What a connection test learns about a place. Nil: the place gave no clear answer, so nothing changes.
public struct PlaceFacts: Sendable, Hashable {
    /// The bucket has Object Lock.
    public var deleteLock: Bool?
    /// The place makes no checksums, so each file is read back and compared.
    public var verifiesByReading: Bool?
    /// The server refuses an upload that brings its checksum along.
    public var refusesChecksums: Bool?
    /// The server let the login in, but a command got no useful answer. This proves nothing (it can be a passing error),
    /// so the app keeps asking, and the user can choose to read files back.
    public var answersNoCommands: Bool

    public init(
        deleteLock: Bool? = nil, verifiesByReading: Bool? = nil, refusesChecksums: Bool? = nil,
        answersNoCommands: Bool = false
    ) {
        self.deleteLock = deleteLock
        self.verifiesByReading = verifiesByReading
        self.refusesChecksums = refusesChecksums
        self.answersNoCommands = answersNoCommands
    }
}

/// A place whose connection test can also say what it supports. It never throws and leaves nothing behind at the place.
public protocol FactFinding: Sendable {
    /// `deleteLock`: what is saved about the place. A place that has a delete lock, or may have one, gets no file for a
    /// try: nobody could remove it.
    func facts(deleteLock: Bool?) async -> PlaceFacts
    /// What the uploads showed without a test.
    func learned() -> PlaceFacts
}

extension FactFinding {
    public func learned() -> PlaceFacts { PlaceFacts() }
}

/// A server that can say the full path of a folder: `roll` and `/home/u/roll` can be one.
public protocol PathResolving: Sendable {
    /// Nil when the server does not say one. Never makes a folder.
    func realPath(of root: String) async throws -> String?
}

/// Where the wrapped key of every backup lies: the one kind of file that is always there and always small.
let probePrefix = "keys/"

/// SHA-256 of pieces that arrive out of order.
struct OrderedHash {
    private var hasher = SHA256()
    private var waiting: [Int64: Data] = [:]
    private(set) var hashed: Int64 = 0

    mutating func add(_ data: Data, at offset: Int64) {
        waiting[offset] = data
        while let next = waiting.removeValue(forKey: hashed) {
            hasher.update(data: next)
            hashed += Int64(next.count)
        }
    }

    func hex() -> String { Data(hasher.finalize()).lowercaseHex }
}
