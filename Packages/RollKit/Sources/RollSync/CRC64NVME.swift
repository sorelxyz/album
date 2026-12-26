import Foundation

/// CRC-64/NVME: reflected, polynomial `0x9A6C9329AC4BC9B5`, init and xorout `0xFFFFFFFFFFFFFFFF`.
/// The check value for `"123456789"` is `0xAE8B14860A799888`. This is the checksum S3 calls `CRC64NVME`.
///
/// `update` follows the zlib `crc32` convention: it takes and returns a finished checksum, so
/// `update(update(0, a), b) == checksum(a + b)` and `update(0, x) == checksum(x)`.
public enum CRC64NVME {
    static let reflectedPolynomial: UInt64 = 0x9A6C9329AC4BC9B5

    /// Slicing-by-8 tables, flattened: entry `slice * 256 + byte`. Slice 0 is the classic byte-wise table.
    private static let table: [UInt64] = {
        var table = Array(repeating: UInt64(0), count: 8 * 256)
        for byte in 0..<256 {
            var crc = UInt64(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ reflectedPolynomial : crc >> 1
            }
            table[byte] = crc
        }
        for byte in 0..<256 {
            var crc = table[byte]
            for slice in 1..<8 {
                crc = table[Int(crc & 0xFF)] ^ (crc >> 8)
                table[slice * 256 + byte] = crc
            }
        }
        return table
    }()

    public static func update(_ crc: UInt64, _ bytes: UnsafeRawBufferPointer) -> UInt64 {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return crc }
        let count = bytes.count
        var crc = ~crc
        var index = 0
        table.withUnsafeBufferPointer { t in
            while count - index >= 8 {
                let word = UInt64(littleEndian: base.loadUnaligned(fromByteOffset: index, as: UInt64.self)) ^ crc
                var next: UInt64 = t[7 &* 256 &+ Int(truncatingIfNeeded: word & 0xFF)]
                next ^= t[6 &* 256 &+ Int(truncatingIfNeeded: (word >> 8) & 0xFF)]
                next ^= t[5 &* 256 &+ Int(truncatingIfNeeded: (word >> 16) & 0xFF)]
                next ^= t[4 &* 256 &+ Int(truncatingIfNeeded: (word >> 24) & 0xFF)]
                next ^= t[3 &* 256 &+ Int(truncatingIfNeeded: (word >> 32) & 0xFF)]
                next ^= t[2 &* 256 &+ Int(truncatingIfNeeded: (word >> 40) & 0xFF)]
                next ^= t[256 &+ Int(truncatingIfNeeded: (word >> 48) & 0xFF)]
                next ^= t[Int(truncatingIfNeeded: word >> 56)]
                crc = next
                index += 8
            }
            while index < count {
                let byte = base.load(fromByteOffset: index, as: UInt8.self)
                crc = t[Int((crc ^ UInt64(byte)) & 0xFF)] ^ (crc >> 8)
                index += 1
            }
        }
        return ~crc
    }

    public static func checksum(_ data: Data) -> UInt64 {
        data.withUnsafeBytes { update(0, $0) }
    }

    public static func checksum(file: URL) throws -> UInt64 {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var crc: UInt64 = 0
        while let block = try handle.read(upToCount: 4 << 20), !block.isEmpty {
            crc = block.withUnsafeBytes { update(crc, $0) }
        }
        return crc
    }

    /// The value S3 expects in `x-amz-checksum-crc64nvme`: base64 of the big-endian 8-byte checksum.
    public static func base64(_ crc: UInt64) -> String {
        withUnsafeBytes(of: crc.bigEndian) { Data($0) }.base64EncodedString()
    }
}
