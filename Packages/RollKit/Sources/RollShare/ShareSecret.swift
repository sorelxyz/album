import CommonCrypto
import CryptoKit
import Foundation

public enum ShareError: Error, Equatable {
    /// The link key or the salt does not have 32 bytes, or a saved share key has the wrong size.
    case invalidSecret
    case passwordRefused(SharePasswordRules.Problem)
    /// PBKDF2 failed. It never does with valid arguments.
    case keyDerivationFailed
    /// A file id that `ShareFiles.newFileID()` did not make.
    case invalidFileID
    /// A stored file was changed, cut, reordered or swapped, or the key or the password is wrong.
    case damaged
    /// The list was written by a newer version of Album.
    case unsupportedVersion
}

/// The keys of one share. The link carries `linkKey` after the `#`; `share.json` carries `salt` in the open.
///
///     ikm      = linkKey, or with a password linkKey || PBKDF2-HMAC-SHA256(password, salt, 600 000, 32)
///     shareKey = HKDF-SHA256(ikm, salt, "album-share-v1")
///
/// The password itself is never kept: the catalog saves `linkKey`, `salt`, `shareKey` and `hasPassword`.
public struct ShareSecret: Sendable, Equatable {
    static let keySize = 32
    static let iterations = 600_000
    private static let shareInfo = Data("album-share-v1".utf8)

    public let linkKey: Data
    public let salt: Data
    public let shareKey: SymmetricKey
    public let hasPassword: Bool

    /// New keys for a new share. The password must pass `SharePasswordRules`; nil makes a share without one.
    public static func make(password: String?) throws -> ShareSecret {
        if let password, let problem = SharePasswordRules.check(password) {
            throw ShareError.passwordRefused(problem)
        }
        return try ShareSecret(
            linkKey: Data(randomBytes(keySize)), salt: Data(randomBytes(keySize)), password: password)
    }

    /// Derives the keys of a share that exists.
    public init(linkKey: Data, salt: Data, password: String?) throws {
        guard linkKey.count == Self.keySize, salt.count == Self.keySize else { throw ShareError.invalidSecret }
        var material = linkKey
        if let password { material += try Self.stretch(password, salt: salt) }
        let shareKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: material), salt: salt, info: Self.shareInfo,
            outputByteCount: Self.keySize)
        try self.init(linkKey: linkKey, salt: salt, shareKey: shareKey, hasPassword: password != nil)
    }

    /// The saved parts of a share.
    public init(linkKey: Data, salt: Data, shareKey: SymmetricKey, hasPassword: Bool) throws {
        guard linkKey.count == Self.keySize, salt.count == Self.keySize, shareKey.bitCount == Self.keySize * 8
        else { throw ShareError.invalidSecret }
        self.linkKey = linkKey
        self.salt = salt
        self.shareKey = shareKey
        self.hasPassword = hasPassword
    }

    /// The link key as base64url, for the part of the link after the `#`. 32 bytes leave two zero bits in the last of the
    /// 43 characters, so it is always a letter or a digit: an app that finds links in a text never cuts it off.
    public var fragment: String { Base64URL.encode(linkKey) }

    /// The link key of a fragment, exactly as `fragment` writes it.
    static func linkKey(fragment: String) -> Data? {
        guard let key = Base64URL.decode(fragment), key.count == keySize else { return nil }
        return key
    }

    /// PBKDF2-HMAC-SHA256 over the password as NFC UTF-8, so every keyboard gives the same key for the same letters.
    private static func stretch(_ password: String, salt: Data) throws -> Data {
        let password = Array(password.precomposedStringWithCanonicalMapping.utf8)
        var key = [UInt8](repeating: 0, count: keySize)
        let status = password.withUnsafeBytes { password in
            CCKeyDerivationPBKDF(
                CCPBKDFAlgorithm(kCCPBKDF2), password.bindMemory(to: CChar.self).baseAddress, password.count,
                Array(salt), salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &key, key.count)
        }
        guard status == kCCSuccess else { throw ShareError.keyDerivationFailed }
        return Data(key)
    }
}

/// A secret never prints its keys, also not through `dump` or a failed test.
extension ShareSecret: CustomStringConvertible, CustomReflectable {
    public var description: String { "ShareSecret(hasPassword: \(hasPassword))" }
    public var customMirror: Mirror { Mirror(self, children: ["hasPassword": hasPassword]) }
}

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Nil unless `text` is exactly what `encode` writes for some bytes.
    static func decode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64), encode(data) == text else { return nil }
        return data
    }
}

func randomBytes(_ count: Int) -> [UInt8] {
    SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Array($0) }
}
