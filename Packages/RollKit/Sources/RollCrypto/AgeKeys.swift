import CryptoKit
import Foundation

/// An age X25519 recipient (public key), `age1…`.
public struct AgeRecipient: Sendable, Hashable {
    static let hrp = "age"

    /// The 32-byte X25519 public key.
    let rawRepresentation: Data

    /// Parses an `age1…` recipient. Rejects other recipient types (such as `age1pq1…`) and low-order points.
    public init(bech32: String) throws {
        let decoded = try Bech32.decode(bech32)
        guard decoded.hrp == Self.hrp, decoded.data.count == 32 else { throw AgeError.invalidBech32 }
        try self.init(rawRepresentation: decoded.data)
    }

    init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == 32 else { throw AgeError.invalidBech32 }
        // A low-order point gives an all-zero shared secret for every scalar; age refuses to wrap to it.
        let publicKey = try Self.publicKey(rawRepresentation)
        let probe = Curve25519.KeyAgreement.PrivateKey()
        guard let shared = try? probe.sharedSecretFromKeyAgreement(with: publicKey), !shared.isAllZero else {
            throw AgeError.invalidBech32
        }
        self.rawRepresentation = Data(rawRepresentation)
    }

    public var bech32: String {
        Bech32.encode(hrp: Self.hrp, data: rawRepresentation)
    }

    var publicKey: Curve25519.KeyAgreement.PublicKey {
        // Validated in init.
        try! Self.publicKey(rawRepresentation)
    }

    private static func publicKey(_ raw: Data) throws -> Curve25519.KeyAgreement.PublicKey {
        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
        } catch {
            throw AgeError.invalidBech32
        }
    }
}

/// An age X25519 identity (secret key), `AGE-SECRET-KEY-1…`.
///
/// `description`, `debugDescription` and the reflection mirror show only the recipient,
/// so an identity printed by mistake does not put the secret key in a log.
public struct AgeIdentity: Sendable {
    static let hrp = "age-secret-key-"

    let privateKey: Curve25519.KeyAgreement.PrivateKey
    public let recipient: AgeRecipient

    /// Generates a new identity from 32 bytes of CSPRNG output.
    public static func generate() -> AgeIdentity {
        let key = Curve25519.KeyAgreement.PrivateKey()
        // A freshly generated key always has a valid public key.
        return try! AgeIdentity(privateKey: key)
    }

    /// Parses an `AGE-SECRET-KEY-1…` identity (either all uppercase or all lowercase).
    public init(bech32: String) throws {
        let decoded = try Bech32.decode(bech32)
        guard decoded.hrp == Self.hrp, decoded.data.count == 32 else { throw AgeError.invalidBech32 }
        let key: Curve25519.KeyAgreement.PrivateKey
        do {
            key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: decoded.data)
        } catch {
            throw AgeError.invalidBech32
        }
        try self.init(privateKey: key)
    }

    private init(privateKey: Curve25519.KeyAgreement.PrivateKey) throws {
        self.privateKey = privateKey
        self.recipient = try AgeRecipient(rawRepresentation: privateKey.publicKey.rawRepresentation)
    }

    /// The secret key, `AGE-SECRET-KEY-1…` in uppercase as age writes it.
    public var bech32: String {
        Bech32.encode(hrp: Self.hrp, data: privateKey.rawRepresentation).uppercased()
    }
}

extension AgeIdentity: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "AgeIdentity(recipient: \(recipient.bech32))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["recipient": recipient.bech32]) }
}

extension SharedSecret {
    var isAllZero: Bool {
        withUnsafeBytes { bytes in bytes.reduce(0, |) == 0 }
    }
}
