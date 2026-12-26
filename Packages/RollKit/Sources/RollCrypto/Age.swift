import CryptoKit
import Darwin
import Foundation

public enum AgeError: Error, Equatable {
    /// A key string is not valid Bech32, has the wrong prefix or length, or is a low-order point.
    case invalidBech32
    /// The header is malformed, or a recognized stanza breaks the spec's rules. Also thrown when asked
    /// to build a header with no recipients.
    case invalidHeader
    /// An scrypt stanza asks for a work factor outside `1...Age.maxScryptWorkFactor`.
    case unsupportedStanza
    /// No identity (or passphrase) unwraps the file key.
    case noMatchingIdentity
    case headerMACMismatch
    /// A payload chunk failed authentication: the file was modified, or cut inside its final chunk.
    case payloadAuthenticationFailed
    /// The input ended before the header or the final payload chunk was complete.
    case truncated
    /// An scrypt stanza appears together with other stanzas, which the spec forbids.
    case scryptMixedWithOtherRecipients
    /// The plaintext read for an encryption does not have the expected size and SHA-256.
    case plaintextMismatch
}

/// The size and SHA-256 that the plaintext of an encryption must have.
public struct ExpectedPlaintext: Sendable, Hashable {
    /// Lowercase hex SHA-256.
    public let sha256Hex: String
    public let byteCount: Int64

    public init(sha256Hex: String, byteCount: Int64) {
        self.sha256Hex = sha256Hex
        self.byteCount = byteCount
    }
}

/// Result of encrypting a file: size and SHA-256 of the ciphertext written to disk.
public struct EncryptResult: Sendable, Hashable {
    public let byteCount: Int64
    /// Lowercase hex SHA-256 of the ciphertext.
    public let sha256Hex: String

    public init(byteCount: Int64, sha256Hex: String) {
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
    }
}

/// age v1 encryption (C2SP age.md) with X25519 recipients and scrypt passphrases.
public enum Age {
    /// The largest scrypt work factor (log2 N) this implementation writes or reads, as in the age CLI.
    public static let maxScryptWorkFactor = 22

    static let x25519Label = "X25519"
    static let x25519Info = Data("age-encryption.org/v1/X25519".utf8)
    static let scryptLabel = "scrypt"
    static let scryptSaltLabel = Array("age-encryption.org/v1/scrypt".utf8)
    private static let zeroNonce = try! ChaChaPoly.Nonce(data: [UInt8](repeating: 0, count: 12))

    // MARK: - Files

    /// Encrypts `file` to `output`, streaming 64 KiB at a time. Writes `<output>.partial`, runs
    /// `F_FULLFSYNC`, then renames it to `output`. Throws `EEXIST` and leaves `output` untouched if it
    /// already exists. Returns the size and SHA-256 of the ciphertext, computed while writing.
    public static func encrypt(file: URL, to output: URL, recipients: [AgeRecipient]) throws -> EncryptResult {
        guard !recipients.isEmpty else { throw AgeError.invalidHeader }
        var reader = BufferedReader(try FileSource(url: file))
        return try writeAtomically(to: output) { sink in
            var hashing = HashingSink(sink)
            try encrypt(from: &reader, to: &hashing) { fileKey in
                try recipients.map { try wrapX25519(fileKey: fileKey, to: $0) }
            }
            let digest = hashing.hasher.finalize()
            return EncryptResult(
                byteCount: hashing.byteCount, sha256Hex: digest.map { String(format: "%02x", $0) }.joined())
        }
    }

    /// Encrypts `file` to `output` like `encrypt(file:to:recipients:)`, and checks the plaintext in the same
    /// read: the file is read without the cache (`F_NOCACHE`) and hashed as it is encrypted. The output is
    /// renamed into place only when the bytes read have the `expected` size and SHA-256; otherwise this throws
    /// `AgeError.plaintextMismatch` and leaves nothing at `output` or `<output>.partial`. `ciphertext` sees
    /// every byte written, in order (for another checksum of the output).
    public static func encrypt(
        file: URL, to output: URL, recipients: [AgeRecipient], expecting expected: ExpectedPlaintext,
        ciphertext: ((UnsafeRawBufferPointer) -> Void)? = nil
    ) throws -> EncryptResult {
        try encrypt(
            source: try FileSource(url: file, uncached: true), to: output, recipients: recipients, expecting: expected,
            ciphertext: ciphertext)
    }

    static func encrypt<Source: ByteSource>(
        source: Source, to output: URL, recipients: [AgeRecipient], expecting expected: ExpectedPlaintext,
        ciphertext: ((UnsafeRawBufferPointer) -> Void)?
    ) throws -> EncryptResult {
        guard !recipients.isEmpty else { throw AgeError.invalidHeader }
        var reader = BufferedReader(HashingSource(source))
        return try writeAtomically(to: output) { sink in
            var hashing = HashingSink(sink)
            hashing.observer = ciphertext
            try encrypt(from: &reader, to: &hashing) { fileKey in
                try recipients.map { try wrapX25519(fileKey: fileKey, to: $0) }
            }
            // Thrown before the rename: the partial file is removed and `output` never appears.
            let plain = reader.source
            guard plain.byteCount == expected.byteCount, plain.hex() == expected.sha256Hex.lowercased() else {
                throw AgeError.plaintextMismatch
            }
            let digest = hashing.hasher.finalize()
            return EncryptResult(
                byteCount: hashing.byteCount, sha256Hex: digest.map { String(format: "%02x", $0) }.joined())
        }
    }

    /// Decrypts `file` to `output` through `<output>.partial`. Nothing is left at `output` or
    /// `<output>.partial` when decryption fails. Throws `EEXIST` if `output` already exists.
    public static func decrypt(file: URL, to output: URL, identities: [AgeIdentity]) throws {
        var reader = BufferedReader(try FileSource(url: file))
        try writeAtomically(to: output) { sink in
            var sink = sink
            try decrypt(from: &reader, to: &sink) { try unwrapX25519($0, identities: identities) }
        }
    }

    // MARK: - In memory

    public static func encrypt(_ data: Data, recipients: [AgeRecipient]) throws -> Data {
        guard !recipients.isEmpty else { throw AgeError.invalidHeader }
        var reader = BufferedReader(DataSource(data))
        var sink = DataSink()
        try encrypt(from: &reader, to: &sink) { fileKey in
            try recipients.map { try wrapX25519(fileKey: fileKey, to: $0) }
        }
        return sink.data
    }

    public static func decrypt(_ data: Data, identities: [AgeIdentity]) throws -> Data {
        var reader = BufferedReader(DataSource(data))
        var sink = DataSink()
        try decrypt(from: &reader, to: &sink) { try unwrapX25519($0, identities: identities) }
        return sink.data
    }

    /// True when one of `identities` opens the file key in the header at the start of `data` and the header
    /// MAC holds. Nothing of the payload is read or decrypted, so `data` may be only the first bytes of a file.
    public static func opensHeader(of data: Data, identities: [AgeIdentity]) -> Bool {
        var reader = BufferedReader(DataSource(data))
        guard let header = try? AgeHeader.read(from: &reader),
              let fileKey = try? unwrapX25519(header.stanzas, identities: identities)
        else { return false }
        return header.verifyMAC(fileKey: fileKey)
    }

    /// True when `data` starts with a complete header. An empty file and one that was cut in its header have none, so they say nothing
    /// about a key.
    public static func hasHeader(_ data: Data) -> Bool {
        var reader = BufferedReader(DataSource(data))
        return (try? AgeHeader.read(from: &reader)) != nil
    }

    /// Encrypts with a passphrase. `workFactor` is log2 of the scrypt N parameter, `1...maxScryptWorkFactor`.
    public static func encrypt(_ data: Data, passphrase: String, workFactor: Int = 18) throws -> Data {
        guard (1...maxScryptWorkFactor).contains(workFactor) else { throw AgeError.unsupportedStanza }
        var reader = BufferedReader(DataSource(data))
        var sink = DataSink()
        try encrypt(from: &reader, to: &sink) { fileKey in
            [try wrapScrypt(fileKey: fileKey, passphrase: passphrase, workFactor: workFactor)]
        }
        return sink.data
    }

    public static func decrypt(_ data: Data, passphrase: String) throws -> Data {
        var reader = BufferedReader(DataSource(data))
        var sink = DataSink()
        try decrypt(from: &reader, to: &sink) { try unwrapScrypt($0, passphrase: passphrase) }
        return sink.data
    }

    // MARK: - Pipeline

    private static func encrypt<Source: ByteSource, Sink: ByteSink>(
        from reader: inout BufferedReader<Source>, to sink: inout Sink,
        wrap: (SymmetricKey) throws -> [AgeStanza]
    ) throws {
        // The file key is 16 bytes of CSPRNG output, new for every file.
        let fileKey = SymmetricKey(size: .bits128)
        let header = try AgeHeader(stanzas: wrap(fileKey)).encoded(fileKey: fileKey)
        try sink.write(header)
        try AgeStream.encrypt(from: &reader, to: &sink, fileKey: fileKey)
    }

    private static func decrypt<Source: ByteSource, Sink: ByteSink>(
        from reader: inout BufferedReader<Source>, to sink: inout Sink,
        unwrap: ([AgeStanza]) throws -> SymmetricKey
    ) throws {
        let header = try AgeHeader.read(from: &reader)
        if header.stanzas.contains(where: { $0.type == scryptLabel }), header.stanzas.count != 1 {
            throw AgeError.scryptMixedWithOtherRecipients
        }
        let fileKey = try unwrap(header.stanzas)
        guard header.verifyMAC(fileKey: fileKey) else { throw AgeError.headerMACMismatch }
        try AgeStream.decrypt(from: &reader, to: &sink, fileKey: fileKey)
    }

    /// Runs `body` with a sink on `<output>.partial`, then syncs and renames it to `output` without
    /// replacing an existing file. Removes the partial file on any error.
    private static func writeAtomically<T>(to output: URL, _ body: (FileSink) throws -> T) throws -> T {
        let partial = URL(fileURLWithPath: output.path + ".partial")
        do {
            let sink = try FileSink(creating: partial)
            let result = try body(sink)
            try sink.finish()
            guard renamex_np(partial.path, output.path, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError.current }
            syncDirectory(of: output)
            return result
        } catch {
            unlink(partial.path)
            throw error
        }
    }

    private static func syncDirectory(of url: URL) {
        let descriptor = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        _ = fsync(descriptor)
        close(descriptor)
    }

    // MARK: - X25519 stanza

    static func wrapX25519(fileKey: SymmetricKey, to recipient: AgeRecipient) throws -> AgeStanza {
        // A new ephemeral secret for every stanza and every file.
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let share = ephemeral.publicKey.rawRepresentation
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: recipient.publicKey)
        guard !shared.isAllZero else { throw AgeError.invalidBech32 }
        let wrapKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: share + recipient.rawRepresentation, sharedInfo: x25519Info, outputByteCount: 32)
        return AgeStanza(type: x25519Label, arguments: [Base64Raw.encode(share)], body: try seal(fileKey, with: wrapKey))
    }

    static func unwrapX25519(_ stanzas: [AgeStanza], identities: [AgeIdentity]) throws -> SymmetricKey {
        for stanza in stanzas where stanza.type == x25519Label {
            guard stanza.arguments.count == 1,
                let share = try? Base64Raw.decode(Array(stanza.arguments[0].utf8)), share.count == 32,
                stanza.body.count == 32
            else { throw AgeError.invalidHeader }

            let ephemeral: Curve25519.KeyAgreement.PublicKey
            do {
                ephemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: share)
            } catch {
                throw AgeError.invalidHeader
            }

            for identity in identities {
                let shared: SharedSecret
                do {
                    shared = try identity.privateKey.sharedSecretFromKeyAgreement(with: ephemeral)
                } catch {
                    throw AgeError.invalidHeader
                }
                // An all-zero shared secret means a low-order share: abort, as the spec requires.
                guard !shared.isAllZero else { throw AgeError.invalidHeader }
                let wrapKey = shared.hkdfDerivedSymmetricKey(
                    using: SHA256.self, salt: share + identity.recipient.rawRepresentation, sharedInfo: x25519Info,
                    outputByteCount: 32)
                if let fileKey = open(stanza.body, with: wrapKey) { return fileKey }
            }
        }
        throw AgeError.noMatchingIdentity
    }

    // MARK: - scrypt stanza

    static func wrapScrypt(fileKey: SymmetricKey, passphrase: String, workFactor: Int) throws -> AgeStanza {
        // A new salt for every stanza and every file.
        let salt = randomBytes(16)
        let wrapKey = try scryptKey(passphrase: passphrase, salt: salt, workFactor: workFactor)
        return AgeStanza(
            type: scryptLabel, arguments: [Base64Raw.encode(Data(salt)), String(workFactor)],
            body: try seal(fileKey, with: wrapKey))
    }

    static func unwrapScrypt(_ stanzas: [AgeStanza], passphrase: String) throws -> SymmetricKey {
        guard let stanza = stanzas.first(where: { $0.type == scryptLabel }) else { throw AgeError.noMatchingIdentity }
        guard stanza.arguments.count == 2,
            let salt = try? Base64Raw.decode(Array(stanza.arguments[0].utf8)), salt.count == 16
        else { throw AgeError.invalidHeader }

        // ^[1-9][0-9]*$
        let digits = Array(stanza.arguments[1].utf8)
        guard let first = digits.first, first >= UInt8(ascii: "1"), first <= UInt8(ascii: "9"),
            digits.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") })
        else { throw AgeError.invalidHeader }
        guard let workFactor = Int(stanza.arguments[1]), workFactor <= maxScryptWorkFactor else {
            throw AgeError.unsupportedStanza
        }
        guard stanza.body.count == 32 else { throw AgeError.invalidHeader }

        let wrapKey = try scryptKey(passphrase: passphrase, salt: Array(salt), workFactor: workFactor)
        guard let fileKey = open(stanza.body, with: wrapKey) else { throw AgeError.noMatchingIdentity }
        return fileKey
    }

    private static func scryptKey(passphrase: String, salt: [UInt8], workFactor: Int) throws -> SymmetricKey {
        let key = try Scrypt.deriveKey(
            password: Array(passphrase.utf8), salt: scryptSaltLabel + salt, n: 1 << workFactor, r: 8, p: 1, length: 32)
        return SymmetricKey(data: key)
    }

    // MARK: - File key wrapping

    /// ChaCha20-Poly1305 with a zero nonce: 16-byte file key → 32-byte body.
    private static func seal(_ fileKey: SymmetricKey, with wrapKey: SymmetricKey) throws -> Data {
        let box = try fileKey.withUnsafeBytes { try ChaChaPoly.seal($0, using: wrapKey, nonce: zeroNonce) }
        return box.ciphertext + box.tag
    }

    private static func open(_ body: Data, with wrapKey: SymmetricKey) -> SymmetricKey? {
        guard body.count == 32,
            let box = try? ChaChaPoly.SealedBox(nonce: zeroNonce, ciphertext: body.prefix(16), tag: body.suffix(16)),
            let fileKey = try? ChaChaPoly.open(box, using: wrapKey)
        else { return nil }
        return SymmetricKey(data: fileKey)
    }
}
