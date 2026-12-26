import CryptoKit
import Foundation
import XCTest

@testable import RollCrypto

/// `Age.encrypt(file:to:recipients:expecting:ciphertext:)`: the plaintext is hashed while it is read for the
/// encryption, and the output is kept only when it matches (final review I2).
final class VerifiedEncryptTests: XCTestCase {
    private let daily = AgeIdentity.generate()
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("VerifiedEncrypt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Reads from a file and changes one byte of what it returns, like a disk that returns other bytes.
    private final class ChangingSource: ByteSource {
        let inner: FileSource
        let offset: Int
        private var position = 0
        init(url: URL, offset: Int) throws {
            inner = try FileSource(url: url)
            self.offset = offset
        }
        func read(upTo count: Int) throws -> [UInt8] {
            var bytes = try inner.read(upTo: count)
            if offset >= position, offset < position + bytes.count { bytes[offset - position] ^= 0x01 }
            position += bytes.count
            return bytes
        }
    }

    func testMatchingPlaintextIsEncryptedWithItsChecksums() throws {
        let plain = randomData(200_000)
        let input = folder.appendingPathComponent("plain")
        try plain.write(to: input)
        let output = folder.appendingPathComponent("out.age")
        var observed = Data()

        let result = try Age.encrypt(
            file: input, to: output, recipients: [daily.recipient],
            expecting: ExpectedPlaintext(sha256Hex: sha256Hex(plain), byteCount: Int64(plain.count))
        ) { bytes in observed.append(contentsOf: bytes) }

        let written = try Data(contentsOf: output)
        XCTAssertEqual(result.sha256Hex, sha256Hex(written))
        XCTAssertEqual(result.byteCount, Int64(written.count))
        XCTAssertEqual(observed, written, "the observer sees every ciphertext byte, in order")
        XCTAssertEqual(try Age.decrypt(written, identities: [daily]), plain)
    }

    func testAChangedReadIsRefusedAndLeavesNothing() throws {
        let plain = randomData(200_000)
        let input = folder.appendingPathComponent("plain")
        try plain.write(to: input)
        let output = folder.appendingPathComponent("out.age")

        XCTAssertThrowsAgeError(.plaintextMismatch, try Age.encrypt(
            source: ChangingSource(url: input, offset: 150_000), to: output, recipients: [daily.recipient],
            expecting: ExpectedPlaintext(sha256Hex: sha256Hex(plain), byteCount: Int64(plain.count)), ciphertext: nil))

        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path + ".partial"))
    }

    func testAShorterFileIsRefused() throws {
        let plain = randomData(1_000)
        let input = folder.appendingPathComponent("plain")
        try plain.prefix(999).write(to: input)
        let output = folder.appendingPathComponent("out.age")

        XCTAssertThrowsAgeError(.plaintextMismatch, try Age.encrypt(
            file: input, to: output, recipients: [daily.recipient],
            expecting: ExpectedPlaintext(sha256Hex: sha256Hex(plain), byteCount: Int64(plain.count))))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path + ".partial"))
    }
}
