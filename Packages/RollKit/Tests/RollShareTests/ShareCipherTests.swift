import CryptoKit
import Foundation
import XCTest

@testable import RollShare

final class ShareCipherTests: ShareTestCase {
    private static let chunk = ShareCipher.chunkSize
    private static let stored = ShareCipher.chunkSize + ShareCipher.tagSize
    private let id = "0123456789abcdef0123456789abcdef"

    // MARK: - Vectors

    func testKeysMatchTheVectors() throws {
        for vector in try ShareVectors.load().secrets {
            let secret = try vector.make()
            XCTAssertEqual(secret.shareKey.hexString, vector.shareKey, vector.name)
            XCTAssertEqual(secret.fragment, vector.fragment, vector.name)
            XCTAssertEqual(ShareSecret.iterations, vector.iterations, vector.name)
            XCTAssertEqual(secret.hasPassword, vector.password != nil, vector.name)
        }
    }

    func testFilesMatchTheVectorsInBothDirections() throws {
        let vectors = try ShareVectors.load()
        for vector in vectors.files {
            let secret = try vectors.secret(vector.secret)
            XCTAssertEqual(try ShareCipher.fileKey(vector.fileID, secret: secret).hexString, vector.fileKey)

            let plain = pattern(vector.plainBytes)
            let sealed = try ShareCipher.encrypt(data: plain, fileID: vector.fileID, secret: secret)
            XCTAssertEqual(sealed.count, vector.storedBytes)
            XCTAssertEqual(sha256Hex(sealed), vector.storedSHA256, "\(vector.plainBytes) bytes")
            if let stored = vector.stored {
                let stored = Data(hexBytes(stored))
                XCTAssertEqual(try ShareCipher.decrypt(data: stored, fileID: vector.fileID, secret: secret), plain)
            }
        }
    }

    // MARK: - Files

    func testFileAndDataGiveTheSameBytesAtEveryEdge() throws {
        let secret = try ShareSecret.make(password: nil)
        for size in [0, 1, Self.chunk - 1, Self.chunk, Self.chunk + 1, 2 * Self.chunk, 2 * Self.chunk + 77] {
            let plain = randomData(size)
            let input = try write(plain, "plain-\(size)")
            let sealed = directory.appendingPathComponent("sealed-\(size)")
            let opened = directory.appendingPathComponent("opened-\(size)")
            try ShareCipher.encrypt(file: input, to: sealed, fileID: id, secret: secret)
            try ShareCipher.decrypt(file: sealed, to: opened, fileID: id, secret: secret)
            XCTAssertEqual(try Data(contentsOf: opened), plain, "\(size)")

            let bytes = try Data(contentsOf: sealed)
            XCTAssertEqual(bytes, try ShareCipher.encrypt(data: plain, fileID: id, secret: secret), "\(size)")
            XCTAssertEqual(bytes.count, size + 16 * max(1, (size + Self.chunk - 1) / Self.chunk), "\(size)")
            XCTAssertEqual(ShareCipher.storedSize(of: Int64(size)), Int64(bytes.count), "\(size)")
        }
    }

    func testDataSlicesKeepTheirBytes() throws {
        let secret = try ShareSecret.make(password: nil)
        let slice = (Data([1, 2, 3]) + randomData(100)).dropFirst(3)
        let sealed = Data([9]) + (try ShareCipher.encrypt(data: slice, fileID: id, secret: secret))
        XCTAssertEqual(try ShareCipher.decrypt(data: sealed.dropFirst(), fileID: id, secret: secret), Data(slice))
    }

    func testAFileThatFailsLeavesNothingBehind() throws {
        let secret = try ShareSecret.make(password: nil)
        var sealed = try ShareCipher.encrypt(data: randomData(Self.chunk + 10), fileID: id, secret: secret)
        // Only the last chunk is bad: the first one was already written when the check fails.
        sealed[sealed.count - 1] ^= 1
        let input = try write(sealed, "bad")
        XCTAssertThrowsShareError(
            .damaged,
            try ShareCipher.decrypt(
                file: input, to: directory.appendingPathComponent("out"), fileID: id, secret: secret))
        XCTAssertThrowsError(
            try ShareCipher.encrypt(
                file: directory.appendingPathComponent("not there"), to: directory.appendingPathComponent("out"),
                fileID: id, secret: secret))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["bad"])
    }

    func testAnExistingFileIsNeverReplaced() throws {
        let secret = try ShareSecret.make(password: nil)
        let input = try write(randomData(10), "in")
        let output = try write(Data("keep".utf8), "out")
        XCTAssertThrowsError(try ShareCipher.encrypt(file: input, to: output, fileID: id, secret: secret)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .EEXIST)
        }
        XCTAssertEqual(try Data(contentsOf: output), Data("keep".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path + ".partial"))
    }

    // MARK: - Tampering

    func testEveryChangeOfTheStoredBytesFails() throws {
        let secret = try ShareSecret.make(password: nil)
        let plain = randomData(3 * Self.chunk + 100)
        let sealed = try ShareCipher.encrypt(data: plain, fileID: id, secret: secret)
        let chunks = stride(from: 0, to: sealed.count, by: Self.stored).map {
            Data(sealed[$0..<min($0 + Self.stored, sealed.count)])
        }
        XCTAssertEqual(chunks.count, 4)
        let other = try ShareCipher.encrypt(
            data: plain, fileID: "fedcba9876543210fedcba9876543210", secret: secret)

        var damaged: [String: Data] = [
            "empty": Data(),
            "shorter than a tag": sealed.prefix(15),
            "cut inside the last chunk": sealed.dropLast(),
            "cut to the tag of the last chunk": sealed.prefix(3 * Self.stored + 16),
            "without the last chunk": sealed.prefix(3 * Self.stored),
            "only the first chunk": chunks[0],
            "only the last chunk": chunks[3],
            "one byte more": sealed + [0],
            "the last chunk twice": sealed + chunks[3],
            "two chunks in the wrong order": chunks[1] + chunks[0] + chunks[2] + chunks[3],
            "a chunk twice": chunks[0] + chunks[0] + chunks[2] + chunks[3],
            "a chunk left out": chunks[0] + chunks[2] + chunks[3],
            "a chunk of another file": Data(other.prefix(Self.stored)) + chunks[1] + chunks[2] + chunks[3],
            "another file": other,
        ]
        for position in [0, Self.chunk, Self.stored - 1, Self.stored, 2 * Self.stored + 5, sealed.count - 17, sealed.count - 1] {
            var changed = sealed
            changed[position] ^= 0x40
            damaged["byte \(position) changed"] = changed
        }
        for (name, bytes) in damaged {
            XCTAssertThrowsShareError(
                .damaged, try ShareCipher.decrypt(data: bytes, fileID: id, secret: secret), name)
        }
        XCTAssertEqual(try ShareCipher.decrypt(data: sealed, fileID: id, secret: secret), plain)
    }

    /// A writer that ends a full file with an extra empty chunk is not this format, even with the right key.
    func testAnEmptyLastChunkIsOnlyForAnEmptyFile() throws {
        let secret = try ShareSecret.make(password: nil)
        let key = try ShareCipher.fileKey(id, secret: secret)
        let full = try AES.GCM.seal(
            randomData(Self.chunk), using: key, nonce: ShareCipher.nonce(counter: 0, last: false))
        let empty = try AES.GCM.seal(Data(), using: key, nonce: ShareCipher.nonce(counter: 1, last: true))
        XCTAssertThrowsShareError(
            .damaged,
            try ShareCipher.decrypt(data: full.ciphertext + full.tag + empty.tag, fileID: id, secret: secret))
    }

    func testAnotherKeyOrSaltOrPasswordOpensNothing() throws {
        let secret = try ShareSecret.make(password: "kanu-tobi-lise")
        let sealed = try ShareCipher.encrypt(data: randomData(50), fileID: id, secret: secret)
        let same = try ShareSecret(linkKey: secret.linkKey, salt: secret.salt, password: "kanu-tobi-lise")
        XCTAssertNoThrow(try ShareCipher.decrypt(data: sealed, fileID: id, secret: same))
        for wrong in [
            try ShareSecret(linkKey: secret.linkKey, salt: secret.salt, password: "kanu-tobi-lisa"),
            try ShareSecret(linkKey: secret.linkKey, salt: secret.salt, password: nil),
            try ShareSecret(linkKey: secret.linkKey, salt: randomData(32), password: "kanu-tobi-lise"),
            try ShareSecret(linkKey: randomData(32), salt: secret.salt, password: "kanu-tobi-lise"),
        ] {
            XCTAssertThrowsShareError(.damaged, try ShareCipher.decrypt(data: sealed, fileID: id, secret: wrong))
        }
    }

    func testTheNonceIsTheCounterAndTheMarkOfTheLastChunk() {
        XCTAssertEqual(hex(ShareCipher.nonce(counter: 0, last: false)), "000000000000000000000000")
        XCTAssertEqual(hex(ShareCipher.nonce(counter: 0, last: true)), "000000000000000000000001")
        XCTAssertEqual(hex(ShareCipher.nonce(counter: 0x0102_0304, last: false)), "000000000000000102030400")
    }

    func testAFileIDMustBeOneThatTheAppMade() throws {
        let secret = try ShareSecret.make(password: nil)
        for wrong in ["", "list", "../index.html", id.uppercased(), String(id.dropLast()), id + "0"] {
            XCTAssertThrowsShareError(
                .invalidFileID, try ShareCipher.encrypt(data: Data(), fileID: wrong, secret: secret), wrong)
        }
        let ids = (0..<100).map { _ in ShareFiles.newFileID() }
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.allSatisfy(ShareFiles.isFileID))
    }
}
