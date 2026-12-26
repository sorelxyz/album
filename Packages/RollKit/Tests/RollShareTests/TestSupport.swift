import CryptoKit
import Foundation
import XCTest

@testable import RollShare

/// The fixed vectors that the page's JavaScript is checked against too (`web-tests/unit/format.test.mjs`).
struct ShareVectors: Decodable {
    struct Secret: Decodable {
        var name, linkKey, fragment, salt, shareKey: String
        var password: String?
        var iterations: Int

        func make() throws -> ShareSecret {
            try ShareSecret(linkKey: Data(hexBytes(linkKey)), salt: Data(hexBytes(salt)), password: password)
        }
    }

    struct File: Decodable {
        var secret, fileID, fileKey, storedSHA256: String
        var plainBytes, storedBytes: Int
        var stored: String?
    }

    struct List: Decodable {
        var secret, edition, json, stored: String
    }

    var secrets: [Secret]
    var files: [File]
    var list: List

    static func load() throws -> ShareVectors {
        let url = testDirectory.appendingPathComponent("share-vectors.json")
        return try JSONDecoder().decode(ShareVectors.self, from: Data(contentsOf: url))
    }

    func secret(_ name: String) throws -> ShareSecret {
        try XCTUnwrap(secrets.first { $0.name == name }).make()
    }
}

let testDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

/// The plaintext of the vectors: byte i of the pattern in `make-vectors.mjs`.
func pattern(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 * 31 + ($0 >> 8) * 7 + ($0 >> 16)) })
}

func randomData(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
}

func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
    bytes.map { String(format: "%02x", $0) }.joined()
}

func hexBytes(_ hex: String) -> [UInt8] {
    var bytes: [UInt8] = []
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        bytes.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return bytes
}

func sha256Hex(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

extension SymmetricKey {
    var hexString: String { withUnsafeBytes { hex($0) } }
}

func XCTAssertThrowsShareError<T>(
    _ expected: ShareError, _ expression: @autoclosure () throws -> T, _ message: String = "",
    file: StaticString = #filePath, line: UInt = #line
) {
    XCTAssertThrowsError(try expression(), message, file: file, line: line) {
        XCTAssertEqual($0 as? ShareError, expected, message, file: file, line: line)
    }
}

/// A test case with its own temporary folder.
class ShareTestCase: XCTestCase {
    var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RollShareTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func write(_ data: Data, _ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
}
