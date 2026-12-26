import CryptoKit
import Foundation
import XCTest

@testable import RollCrypto

func randomData(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func hexBytes(_ hex: String) -> [UInt8] {
    let digits = hex.filter { !$0.isWhitespace }
    var bytes: [UInt8] = []
    var index = digits.startIndex
    while index < digits.endIndex {
        let next = digits.index(index, offsetBy: 2)
        bytes.append(UInt8(digits[index..<next], radix: 16)!)
        index = next
    }
    return bytes
}

/// Byte length of the textual age header, up to and including the MAC line's LF.
func ageHeaderLength(_ file: Data) -> Int? {
    let marker = Data("\n--- ".utf8)
    guard let range = file.range(of: marker) else { return nil }
    guard let newline = file[range.upperBound...].firstIndex(of: 0x0A) else { return nil }
    return newline - file.startIndex + 1
}

/// Expected age payload size (nonce + STREAM chunks) for a plaintext of `count` bytes.
func expectedPayloadLength(plaintextCount count: Int) -> Int {
    let chunks = max(1, (count + 65_535) / 65_536)
    return 16 + count + 16 * chunks
}

func XCTAssertThrowsAgeError<T>(
    _ expected: AgeError,
    _ expression: @autoclosure () throws -> T,
    _ message: String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        _ = try expression()
        XCTFail("expected \(expected), nothing thrown. \(message)", file: file, line: line)
    } catch let error as AgeError {
        XCTAssertEqual(error, expected, message, file: file, line: line)
    } catch {
        XCTFail("expected \(expected), got \(error). \(message)", file: file, line: line)
    }
}

func makeTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("RollCryptoTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
