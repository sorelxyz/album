import CryptoKit
import Foundation
import XCTest

@testable import RollCrypto

final class AgeTests: XCTestCase {
    private let daily = AgeIdentity.generate()
    private let recovery = AgeIdentity.generate()

    // MARK: - Round trips

    func testRoundTripEmptyOneByteAndMultiChunk() throws {
        for size in [0, 1, 65_535, 65_536, 65_537, 131_072, 200_000] {
            let plaintext = randomData(size)
            let encrypted = try Age.encrypt(plaintext, recipients: [daily.recipient, recovery.recipient])

            let headerLength = try XCTUnwrap(ageHeaderLength(encrypted), "size \(size)")
            XCTAssertEqual(
                encrypted.count - headerLength, expectedPayloadLength(plaintextCount: size),
                "size \(size): a full final chunk must not be followed by an empty chunk")

            XCTAssertEqual(try Age.decrypt(encrypted, identities: [daily]), plaintext, "size \(size)")
        }
    }

    func testEitherRecipientDecrypts() throws {
        let plaintext = randomData(70_000)
        let encrypted = try Age.encrypt(plaintext, recipients: [daily.recipient, recovery.recipient])

        XCTAssertEqual(try Age.decrypt(encrypted, identities: [daily]), plaintext)
        XCTAssertEqual(try Age.decrypt(encrypted, identities: [recovery]), plaintext)
        XCTAssertEqual(try Age.decrypt(encrypted, identities: [AgeIdentity.generate(), recovery]), plaintext)
    }

    func testWrongIdentityFails() throws {
        let encrypted = try Age.encrypt(randomData(10), recipients: [daily.recipient, recovery.recipient])
        XCTAssertThrowsAgeError(.noMatchingIdentity, try Age.decrypt(encrypted, identities: [AgeIdentity.generate()]))
        XCTAssertThrowsAgeError(.noMatchingIdentity, try Age.decrypt(encrypted, identities: []))
        XCTAssertThrowsAgeError(.noMatchingIdentity, try Age.decrypt(encrypted, passphrase: "not a passphrase file"))
    }

    func testBitFlipInPayloadFails() throws {
        let encrypted = try Age.encrypt(randomData(200_000), recipients: [daily.recipient])
        let headerLength = try XCTUnwrap(ageHeaderLength(encrypted))

        // Flip a bit in the payload nonce, in the first chunk, in the last chunk and in the last tag byte.
        for offset in [headerLength, headerLength + 16 + 100, encrypted.count - 200, encrypted.count - 1] {
            var tampered = encrypted
            tampered[offset] ^= 0x01
            XCTAssertThrowsAgeError(
                .payloadAuthenticationFailed, try Age.decrypt(tampered, identities: [daily]), "offset \(offset)")
        }
    }

    func testTruncationFails() throws {
        let encrypted = try Age.encrypt(randomData(200_000), recipients: [daily.recipient])
        let headerLength = try XCTUnwrap(ageHeaderLength(encrypted))

        // 200 000 bytes = 3 full chunks + a 3 392-byte final chunk (3 408 bytes on disk).
        let withoutLastChunk = encrypted.prefix(encrypted.count - (3_392 + 16))
        XCTAssertThrowsAgeError(.truncated, try Age.decrypt(Data(withoutLastChunk), identities: [daily]))

        let withoutPayload = encrypted.prefix(headerLength + 16)
        XCTAssertThrowsAgeError(.truncated, try Age.decrypt(Data(withoutPayload), identities: [daily]))

        let partialNonce = encrypted.prefix(headerLength + 7)
        XCTAssertThrowsAgeError(.truncated, try Age.decrypt(Data(partialNonce), identities: [daily]))

        let partialHeader = encrypted.prefix(headerLength - 5)
        XCTAssertThrowsAgeError(.truncated, try Age.decrypt(Data(partialHeader), identities: [daily]))

        // A cut inside the final chunk cannot be told apart from tampering.
        let cutInsideFinalChunk = encrypted.prefix(encrypted.count - 10)
        XCTAssertThrowsAgeError(
            .payloadAuthenticationFailed, try Age.decrypt(Data(cutInsideFinalChunk), identities: [daily]))
    }

    func testTrailingDataAfterFinalChunkFails() throws {
        var encrypted = try Age.encrypt(randomData(1_000), recipients: [daily.recipient])
        encrypted.append(0x00)
        XCTAssertThrowsAgeError(.payloadAuthenticationFailed, try Age.decrypt(encrypted, identities: [daily]))
    }

    // MARK: - Files

    func testFileStreamingMatchesSHA256() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let plaintext = randomData(300_000)
        let input = directory.appendingPathComponent("photo.raw")
        let output = directory.appendingPathComponent("photo.raw.age")
        let restored = directory.appendingPathComponent("restored.raw")
        try plaintext.write(to: input)

        let result = try Age.encrypt(file: input, to: output, recipients: [daily.recipient, recovery.recipient])

        let written = try Data(contentsOf: output)
        XCTAssertEqual(result.sha256Hex, sha256Hex(written))
        XCTAssertEqual(result.byteCount, Int64(written.count))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path + ".partial"))

        try Age.decrypt(file: output, to: restored, identities: [recovery])
        XCTAssertEqual(try Data(contentsOf: restored), plaintext)
        XCTAssertFalse(FileManager.default.fileExists(atPath: restored.path + ".partial"))
    }

    func testFileEncryptOfEmptyFile() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("empty")
        let output = directory.appendingPathComponent("empty.age")
        let restored = directory.appendingPathComponent("restored")
        try Data().write(to: input)

        let result = try Age.encrypt(file: input, to: output, recipients: [daily.recipient])
        XCTAssertEqual(result.sha256Hex, sha256Hex(try Data(contentsOf: output)))
        try Age.decrypt(file: output, to: restored, identities: [daily])
        XCTAssertEqual(try Data(contentsOf: restored), Data())
    }

    func testFailedFileDecryptLeavesNoOutput() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let encrypted = try Age.encrypt(randomData(200_000), recipients: [daily.recipient])
        let input = directory.appendingPathComponent("cut.age")
        let output = directory.appendingPathComponent("cut")
        try encrypted.prefix(encrypted.count - 3_408).write(to: input)

        XCTAssertThrowsAgeError(.truncated, try Age.decrypt(file: input, to: output, identities: [daily]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path + ".partial"))
    }

    func testFileEncryptDoesNotReplaceExistingOutput() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("in")
        let output = directory.appendingPathComponent("in.age")
        try randomData(10).write(to: input)
        try Data("keep me".utf8).write(to: output)

        XCTAssertThrowsError(try Age.encrypt(file: input, to: output, recipients: [daily.recipient]))
        XCTAssertEqual(try Data(contentsOf: output), Data("keep me".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path + ".partial"))
    }

    // MARK: - Passphrase

    func testPassphraseRoundTrip() throws {
        for size in [0, 5, 65_536, 70_000] {
            let plaintext = randomData(size)
            let encrypted = try Age.encrypt(plaintext, passphrase: "correct horse battery staple", workFactor: 10)

            let header = String(decoding: encrypted.prefix(try XCTUnwrap(ageHeaderLength(encrypted))), as: UTF8.self)
            let lines = header.split(separator: "\n", omittingEmptySubsequences: false)
            XCTAssertEqual(lines.count, 5, header)  // version, stanza, body, MAC, "" after final LF
            XCTAssertTrue(lines[1].hasPrefix("-> scrypt "), header)
            XCTAssertTrue(lines[1].hasSuffix(" 10"), header)
            XCTAssertEqual(lines[1].split(separator: " ")[2].count, 22, "16-byte salt, unpadded base64")
            XCTAssertEqual(lines[2].count, 43, "32-byte body")

            XCTAssertEqual(try Age.decrypt(encrypted, passphrase: "correct horse battery staple"), plaintext)
            XCTAssertThrowsAgeError(.noMatchingIdentity, try Age.decrypt(encrypted, passphrase: "wrong"))
            XCTAssertThrowsAgeError(.noMatchingIdentity, try Age.decrypt(encrypted, identities: [daily]))
        }
    }

    func testScryptWorkFactorLimits() throws {
        XCTAssertThrowsAgeError(.unsupportedStanza, try Age.encrypt(Data(), passphrase: "p", workFactor: 0))
        XCTAssertThrowsAgeError(.unsupportedStanza, try Age.encrypt(Data(), passphrase: "p", workFactor: 23))

        // A stanza asking for more than the maximum work factor is refused before scrypt runs.
        let encrypted = try Age.encrypt(Data("x".utf8), passphrase: "p", workFactor: 10)
        let header = String(decoding: encrypted.prefix(try XCTUnwrap(ageHeaderLength(encrypted))), as: UTF8.self)
        let tampered = Data(header.replacingOccurrences(of: " 10\n", with: " 23\n").utf8)
            + encrypted.suffix(from: try XCTUnwrap(ageHeaderLength(encrypted)))
        XCTAssertThrowsAgeError(.unsupportedStanza, try Age.decrypt(tampered, passphrase: "p"))

        let leadingZero = Data(header.replacingOccurrences(of: " 10\n", with: " 010\n").utf8)
            + encrypted.suffix(from: try XCTUnwrap(ageHeaderLength(encrypted)))
        XCTAssertThrowsAgeError(.invalidHeader, try Age.decrypt(leadingZero, passphrase: "p"))
    }

    func testScryptMixedWithOtherRecipientsIsRejected() throws {
        let encrypted = try Age.encrypt(Data("x".utf8), passphrase: "p", workFactor: 10)
        let headerLength = try XCTUnwrap(ageHeaderLength(encrypted))
        var header = String(decoding: encrypted.prefix(headerLength), as: UTF8.self)
        header = header.replacingOccurrences(
            of: "age-encryption.org/v1\n",
            with: "age-encryption.org/v1\n-> X25519 \(String(repeating: "A", count: 43))\n\(String(repeating: "A", count: 43))\n")
        let mixed = Data(header.utf8) + encrypted.suffix(from: headerLength)

        XCTAssertThrowsAgeError(.scryptMixedWithOtherRecipients, try Age.decrypt(mixed, passphrase: "p"))
        XCTAssertThrowsAgeError(.scryptMixedWithOtherRecipients, try Age.decrypt(mixed, identities: [daily]))
    }

    // MARK: - Header

    func testHeaderFormat() throws {
        let encrypted = try Age.encrypt(Data("hello".utf8), recipients: [daily.recipient, recovery.recipient])
        let headerLength = try XCTUnwrap(ageHeaderLength(encrypted))
        let header = String(decoding: encrypted.prefix(headerLength), as: UTF8.self)
        let lines = header.split(separator: "\n", omittingEmptySubsequences: false)

        XCTAssertEqual(lines.count, 7, header)
        XCTAssertEqual(lines[0], "age-encryption.org/v1")
        for stanza in [1, 3] {
            let arguments = lines[stanza].split(separator: " ", omittingEmptySubsequences: false)
            XCTAssertEqual(arguments.count, 3, header)
            XCTAssertEqual(arguments[0], "->")
            XCTAssertEqual(arguments[1], "X25519")
            XCTAssertEqual(arguments[2].count, 43, "32-byte ephemeral share, unpadded base64")
            XCTAssertEqual(lines[stanza + 1].count, 43, "32-byte body on one line shorter than 64 columns")
        }
        XCTAssertNotEqual(lines[1], lines[3], "each stanza has its own ephemeral share")
        XCTAssertTrue(lines[5].hasPrefix("--- "))
        XCTAssertEqual(lines[5].count, 4 + 43)
        XCTAssertEqual(lines[6], "")
        XCTAssertFalse(header.contains("="), "base64 is unpadded")
    }

    func testStanzaBodyWrapsAt64Columns() throws {
        let fileKey = SymmetricKey(size: .bits128)
        for bodySize in [0, 47, 48, 49, 96, 100] {
            let stanza = AgeStanza(type: "example.com/test", arguments: ["a", "b"], body: randomData(bodySize))
            let header = try AgeHeader(stanzas: [stanza]).encoded(fileKey: fileKey)
            let text = String(decoding: header, as: UTF8.self)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            XCTAssertEqual(lines[1], "-> example.com/test a b")
            let bodyLines = Array(lines[2..<(lines.count - 2)])
            XCTAssertTrue(bodyLines.dropLast().allSatisfy { $0.count == 64 }, text)
            XCTAssertLessThan(bodyLines.last!.count, 64, text)

            let parsed = try AgeHeader.parse(header)
            XCTAssertEqual(parsed.stanzas, [stanza])
            XCTAssertEqual(parsed.bytesBeforeMAC, header.prefix(header.count - 45))
            XCTAssertTrue(parsed.verifyMAC(fileKey: fileKey))
            XCTAssertFalse(parsed.verifyMAC(fileKey: SymmetricKey(size: .bits128)))
        }
    }

    func testUnknownStanzaIsIgnoredButCoveredByMAC() throws {
        let encrypted = try Age.encrypt(Data("hello".utf8), recipients: [daily.recipient])
        let headerLength = try XCTUnwrap(ageHeaderLength(encrypted))
        let header = String(decoding: encrypted.prefix(headerLength), as: UTF8.self)
        let extended = header.replacingOccurrences(
            of: "age-encryption.org/v1\n", with: "age-encryption.org/v1\n-> example.com/other arg\n\n")
        let tampered = Data(extended.utf8) + encrypted.suffix(from: headerLength)
        XCTAssertThrowsAgeError(.headerMACMismatch, try Age.decrypt(tampered, identities: [daily]))
    }

    func testHeaderMACMismatchFails() throws {
        var encrypted = try Age.encrypt(Data("hello".utf8), recipients: [daily.recipient])
        let headerLength = try XCTUnwrap(ageHeaderLength(encrypted))
        let firstMACCharacter = headerLength - 44
        encrypted[firstMACCharacter] = encrypted[firstMACCharacter] == UInt8(ascii: "A") ? UInt8(ascii: "B") : UInt8(ascii: "A")
        XCTAssertThrowsAgeError(.headerMACMismatch, try Age.decrypt(encrypted, identities: [daily]))
    }

    func testMalformedHeadersAreRejected() throws {
        let encrypted = try Age.encrypt(Data("hello".utf8), recipients: [daily.recipient])
        let headerLength = try XCTUnwrap(ageHeaderLength(encrypted))
        let header = String(decoding: encrypted.prefix(headerLength), as: UTF8.self)
        let payload = encrypted.suffix(from: headerLength)
        var lines = header.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        func check(_ mutate: (inout [String]) -> Void, _ name: String) {
            var copy = lines
            mutate(&copy)
            let data = Data(copy.joined(separator: "\n").utf8) + payload
            XCTAssertThrowsAgeError(.invalidHeader, try Age.decrypt(data, identities: [daily]), name)
        }

        check({ $0[0] = "age-encryption.org/v2" }, "unknown version")
        check({ $0[0] = "not an age file" }, "not age")
        check({ $0[1] += " extra" }, "X25519 stanza with three arguments")
        check({ $0[1] = "->  X25519 abc" }, "empty argument")
        check({ $0[1] = "-> X25519 " + String(repeating: "A", count: 42) }, "share not 32 bytes")
        check({ $0[2] = String($0[2].dropLast()) }, "body not 32 bytes")
        check({ $0[2] += "=" }, "padded base64")
        check(
            { line in
                // Set the two unused low bits of the last base64 character: non-canonical encoding.
                let last = line[2].last!
                let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
                let value = alphabet.firstIndex(of: last)!
                line[2] = String(line[2].dropLast()) + String(alphabet[value ^ 0x01])
            }, "non-canonical body")
        check({ $0[3] = "---" + $0[3].dropFirst(4) }, "MAC line without space")
        check({ $0[3] += "A" }, "MAC too long")
        check({ $0.remove(at: 1); $0.remove(at: 1) }, "no stanzas")
        check({ $0[2] = String(repeating: "A", count: 65) }, "body line longer than 64 columns")
        lines[1] = lines[1].replacingOccurrences(of: "X25519", with: "X25519\r")
        check({ _ in }, "control character in argument")
    }

    // MARK: - Keys

    func testSpecX25519KeyVector() throws {
        // From the age v1 specification (C2SP age.md, "The X25519 recipient type").
        let identity = try AgeIdentity(bech32: "AGE-SECRET-KEY-1GFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPQ4EGAEX")
        XCTAssertEqual(identity.recipient.bech32, "age1zvkyg2lqzraa2lnjvqej32nkuu0ues2s82hzrye869xeexvn73equnujwj")
        XCTAssertEqual(identity.bech32, "AGE-SECRET-KEY-1GFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPQ4EGAEX")

        let recipient = try AgeRecipient(bech32: "age1zvkyg2lqzraa2lnjvqej32nkuu0ues2s82hzrye869xeexvn73equnujwj")
        XCTAssertEqual(recipient, identity.recipient)
    }

    func testGeneratedKeysRoundTripThroughBech32() throws {
        let identity = AgeIdentity.generate()
        XCTAssertTrue(identity.bech32.hasPrefix("AGE-SECRET-KEY-1"))
        XCTAssertEqual(identity.bech32.count, 74)
        XCTAssertTrue(identity.recipient.bech32.hasPrefix("age1"))
        XCTAssertEqual(identity.recipient.bech32.count, 62)

        let reparsed = try AgeIdentity(bech32: identity.bech32)
        XCTAssertEqual(reparsed.bech32, identity.bech32)
        XCTAssertEqual(reparsed.recipient, identity.recipient)
        XCTAssertEqual(try AgeRecipient(bech32: identity.recipient.bech32), identity.recipient)
        XCTAssertNotEqual(AgeIdentity.generate().bech32, identity.bech32)
    }

    func testIdentityDescriptionDoesNotLeakSecret() {
        let identity = AgeIdentity.generate()
        XCTAssertFalse(String(describing: identity).contains("AGE-SECRET-KEY"))
        XCTAssertFalse(String(reflecting: identity).contains("AGE-SECRET-KEY"))
        var dumped = ""
        dump(identity, to: &dumped)
        XCTAssertFalse(dumped.contains("AGE-SECRET-KEY"))
    }

    func testInvalidBech32IsRejected() {
        let valid = "age1zvkyg2lqzraa2lnjvqej32nkuu0ues2s82hzrye869xeexvn73equnujwj"
        let cases = [
            "",
            "age1",
            String(valid.dropLast()) + "k",  // bad checksum
            "Age1zvkyg2lqzraa2lnjvqej32nkuu0ues2s82hzrye869xeexvn73equnujwj",  // mixed case
            "age1zvkyg2lqzraa2lnjvqej32nkuu0ues2s82hzrye869xeexvn73equnujwb",  // 'b' is not in the charset
            "AGE-SECRET-KEY-1GFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPYYSJZGFPQ4EGAEX",  // wrong HRP
            " " + valid,
        ]
        for value in cases {
            XCTAssertThrowsAgeError(.invalidBech32, try AgeRecipient(bech32: value), value)
        }
        XCTAssertThrowsAgeError(.invalidBech32, try AgeIdentity(bech32: valid))
        XCTAssertThrowsAgeError(
            .invalidBech32,
            try AgeIdentity(bech32: "AGE-SECRET-KEY-PQ-1XX76JRALNLXDMEW0CRK45QMCCH4X06SE84UN3VPM33W6HWDX0H3SK3ZQFR"))
    }

    func testBech32ReferenceVectors() throws {
        // Valid checksums from BIP 173.
        for valid in ["A12UEL5L", "a12uel5l", "abcdef1qpzry9x8gf2tvdw0s3jn54khce6mua7lmqqqxw", "split1checkupstagehandshakeupstreamerranterredcaperred2y9e3w"] {
            XCTAssertNoThrow(try Bech32.decode(valid), valid)
        }
        // Invalid strings from BIP 173.
        for invalid in ["pzry9x0s0muk", "1pzry9x0s0muk", "x1b4n0q5v", "li1dgmt3", "A1G7SGD8", "10a06t8", "1qzzfhee"] {
            XCTAssertThrowsError(try Bech32.decode(invalid), invalid)
        }
        let encoded = Bech32.encode(hrp: "age", data: Data(repeating: 0xAB, count: 32))
        let decoded = try Bech32.decode(encoded)
        XCTAssertEqual(decoded.hrp, "age")
        XCTAssertEqual(decoded.data, Data(repeating: 0xAB, count: 32))
    }

    func testLowOrderRecipientIsRejected() {
        // The all-zero point is a low-order point: X25519 with it gives an all-zero shared secret.
        let zero = Bech32.encode(hrp: "age", data: Data(count: 32))
        XCTAssertThrowsAgeError(.invalidBech32, try AgeRecipient(bech32: zero))
    }
}
