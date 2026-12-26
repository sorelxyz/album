import Foundation
import XCTest
@testable import RollSync

final class CRC64Tests: XCTestCase {
    func testCheckValue() {
        XCTAssertEqual(CRC64NVME.checksum(Data("123456789".utf8)), 0xAE8B14860A799888)
    }

    func testEmptyInputIsZero() {
        XCTAssertEqual(CRC64NVME.checksum(Data()), 0)
    }

    func testStreamingEqualsOneShot() throws {
        let data = TestFiles.randomData(count: 1_000_003)
        let oneShot = CRC64NVME.checksum(data)

        // Uneven splits, including 1-byte and empty pieces, must give the same result.
        var crc: UInt64 = 0
        var offset = 0
        for size in [0, 1, 7, 8, 9, 4096, 65_537, 300_000] {
            let piece = data[offset..<(offset + size)]
            crc = piece.withUnsafeBytes { CRC64NVME.update(crc, $0) }
            offset += size
        }
        crc = data[offset...].withUnsafeBytes { CRC64NVME.update(crc, $0) }
        XCTAssertEqual(crc, oneShot)

        let directory = try TestFiles.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("data.bin")
        try data.write(to: file)
        XCTAssertEqual(try CRC64NVME.checksum(file: file), oneShot)
    }

    func testBase64BigEndianEncoding() {
        // x-amz-checksum-crc64nvme carries the big-endian 8-byte value in base64.
        XCTAssertEqual(CRC64NVME.base64(0xAE8B14860A799888), "rosUhgp5mIg=")
    }
}
