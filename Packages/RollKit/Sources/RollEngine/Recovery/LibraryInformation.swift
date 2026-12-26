import CryptoKit
import Foundation
import RollCrypto

/// The library information, `library/<number>-<suffix>.json.age`: which library a backup holds, its public keys, and
/// which Mac is the active one. A new state is a new object with the next number; no object is ever changed.
///
/// The file is encrypted to both keys, but anybody who knows the public keys can encrypt. So it also carries an
/// authentication code made with a key that comes from the daily key. Its number is inside the protected text: an old
/// object with a new name does not count either.
struct LibraryInformation: Codable, Hashable, Sendable {
    static let prefix = "library/"
    /// The format that this version writes, and the newest one it can use.
    static let currentFormat = 1

    struct Mac: Codable, Hashable, Sendable {
        var id: String
        var name: String?
    }

    var format = LibraryInformation.currentFormat
    /// The lowest format that an app must know to use the library.
    var requiredFormat = 1
    var number: Int
    var suffix: String
    var libraryID: String
    var dailyRecipient: String
    var recoveryRecipient: String
    var activeMac: Mac
    var date: Date
    var appVersion: String

    var name: String { Self.name(number: number, suffix: suffix) }
    var remoteKey: String { Self.remoteKey(name: name) }

    static func name(number: Int, suffix: String) -> String { String(format: "%06d", number) + "-" + suffix }
    static func remoteKey(name: String) -> String { "\(prefix)\(name).json.age" }

    /// The number and the random part in a remote key; nil for a key that is no library information.
    static func parse(remoteKey: String) -> (number: Int, suffix: String)? {
        guard let match = remoteKey.wholeMatch(of: /library\/([0-9]{6})-([0-9a-z]{4})\.json\.age/),
              let number = Int(match.1), number > 0
        else { return nil }
        return (number, String(match.2))
    }

    static func parse(name: String) -> (number: Int, suffix: String)? { parse(remoteKey: remoteKey(name: name)) }

    /// The order in which two of them count: the higher number, then (two Macs wrote the same number) the smaller random
    /// part. Every Mac comes to the same answer.
    static func counts(_ a: (number: Int, suffix: String), before b: (number: Int, suffix: String)) -> Bool {
        a.number != b.number ? a.number > b.number : a.suffix < b.suffix
    }

    /// `counts` for two catalog copies, by the library information that they were made under. A copy from before there was
    /// any counts last.
    static func counts(_ a: (number: Int, suffix: String)?, beforeOptional b: (number: Int, suffix: String)?) -> Bool {
        guard let a else { return false }
        return b.map { counts(a, before: $0) } ?? true
    }

    static func current(_ all: some Sequence<LibraryInformation>) -> LibraryInformation? {
        all.min { counts(($0.number, $0.suffix), before: ($1.number, $1.suffix)) }
    }

    // MARK: - The file

    /// `information` is the protected text, exactly as it was written: a field that this version does not know stays
    /// under the code.
    private struct Envelope: Codable {
        var information: String
        var code: String
    }

    enum ReadError: Error, Equatable {
        /// It does not open, or its code or name is wrong: somebody without the keys made or moved it.
        case notValid
    }

    func sealed(daily: AgeIdentity) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let text = String(decoding: try encoder.encode(self), as: UTF8.self)
        let code = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: Self.codeKey(daily))
        let envelope = Envelope(information: text, code: Self.hex(code))
        return try Age.encrypt(
            encoder.encode(envelope),
            recipients: [AgeRecipient(bech32: dailyRecipient), AgeRecipient(bech32: recoveryRecipient)])
    }

    /// Reads the object stored as `remoteKey`. Throws `ReadError.notValid` unless it was made with the daily key, for
    /// this name.
    static func open(_ data: Data, remoteKey: String, daily: AgeIdentity) throws -> LibraryInformation {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let named = parse(remoteKey: remoteKey), let plain = try? Age.decrypt(data, identities: [daily]),
              let envelope = try? decoder.decode(Envelope.self, from: plain), let code = bytes(hex: envelope.code),
              HMAC<SHA256>.isValidAuthenticationCode(
                  code, authenticating: Data(envelope.information.utf8), using: codeKey(daily)),
              let information = try? decoder.decode(LibraryInformation.self, from: Data(envelope.information.utf8)),
              information.number == named.number, information.suffix == named.suffix,
              information.dailyRecipient == daily.recipient.bech32
        else { throw ReadError.notValid }
        return information
    }

    private static func codeKey(_ daily: AgeIdentity) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(daily.bech32.utf8)),
            salt: Data("app.roll.library".utf8), info: Data("library information code 1".utf8), outputByteCount: 32)
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func bytes(hex: String) -> Data? {
        let digits = Array(hex)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var data = Data()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(digits[index...index + 1]), radix: 16) else { return nil }
            data.append(byte)
        }
        return data
    }
}
