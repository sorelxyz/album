import Foundation

/// Bech32 (BIP 173) as used by age: no length limit on the data part, all-uppercase or
/// all-lowercase strings only, and the checksum always computed over the lowercase string.
enum Bech32 {
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l".utf8)
    private static let generator: [UInt32] = [0x3b6a_57b2, 0x2650_8e6d, 0x1ea1_19fa, 0x3d42_33dd, 0x2a14_62b3]

    private static let reverseCharset: [Int8] = {
        var table = [Int8](repeating: -1, count: 128)
        for (index, character) in charset.enumerated() { table[Int(character)] = Int8(index) }
        return table
    }()

    /// Encodes 8-bit `data` with the human-readable part `hrp`. The result is lowercase.
    static func encode(hrp: String, data: Data) -> String {
        let hrpBytes = Array(hrp.lowercased().utf8)
        let values = convertBitsForEncoding(Array(data))
        let checksum = createChecksum(hrp: hrpBytes, values: values)
        var output = hrpBytes
        output.append(UInt8(ascii: "1"))
        for value in values + checksum { output.append(charset[Int(value)]) }
        return String(decoding: output, as: UTF8.self)
    }

    /// Decodes a Bech32 string. Returns the human-readable part in lowercase and the 8-bit data.
    static func decode(_ string: String) throws -> (hrp: String, data: Data) {
        let bytes = Array(string.utf8)
        guard !bytes.isEmpty else { throw AgeError.invalidBech32 }

        var hasLower = false
        var hasUpper = false
        for byte in bytes {
            guard byte >= 33, byte <= 126 else { throw AgeError.invalidBech32 }
            if byte >= UInt8(ascii: "a"), byte <= UInt8(ascii: "z") { hasLower = true }
            if byte >= UInt8(ascii: "A"), byte <= UInt8(ascii: "Z") { hasUpper = true }
        }
        guard !(hasLower && hasUpper) else { throw AgeError.invalidBech32 }

        let lower = bytes.map { $0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z") ? $0 + 32 : $0 }
        guard let separator = lower.lastIndex(of: UInt8(ascii: "1")),
            separator >= 1,
            lower.count - separator - 1 >= 6
        else { throw AgeError.invalidBech32 }

        let hrp = Array(lower[..<separator])
        var values: [UInt8] = []
        values.reserveCapacity(lower.count - separator - 1)
        for character in lower[(separator + 1)...] {
            let value = reverseCharset[Int(character)]
            guard value >= 0 else { throw AgeError.invalidBech32 }
            values.append(UInt8(value))
        }
        guard polymod(hrpExpand(hrp) + values) == 1 else { throw AgeError.invalidBech32 }

        let data = try convertBitsForDecoding(Array(values.dropLast(6)))
        return (String(decoding: hrp, as: UTF8.self), Data(data))
    }

    private static func polymod(_ values: [UInt8]) -> UInt32 {
        var checksum: UInt32 = 1
        for value in values {
            let top = checksum >> 25
            checksum = (checksum & 0x1ff_ffff) << 5 ^ UInt32(value)
            for index in 0..<5 where (top >> UInt32(index)) & 1 == 1 {
                checksum ^= generator[index]
            }
        }
        return checksum
    }

    private static func hrpExpand(_ hrp: [UInt8]) -> [UInt8] {
        hrp.map { $0 >> 5 } + [0] + hrp.map { $0 & 31 }
    }

    private static func createChecksum(hrp: [UInt8], values: [UInt8]) -> [UInt8] {
        let mod = polymod(hrpExpand(hrp) + values + [0, 0, 0, 0, 0, 0]) ^ 1
        return (0..<6).map { UInt8((mod >> UInt32(5 * (5 - $0))) & 31) }
    }

    /// 8-bit groups to 5-bit groups, zero-padding the last group.
    private static func convertBitsForEncoding(_ data: [UInt8]) -> [UInt8] {
        var accumulator: UInt32 = 0
        var bits = 0
        var output: [UInt8] = []
        for byte in data {
            accumulator = accumulator << 8 | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                output.append(UInt8((accumulator >> UInt32(bits)) & 31))
            }
        }
        if bits > 0 { output.append(UInt8((accumulator << UInt32(5 - bits)) & 31)) }
        return output
    }

    /// 5-bit groups to 8-bit groups. Rejects more than 4 padding bits and non-zero padding.
    private static func convertBitsForDecoding(_ values: [UInt8]) throws -> [UInt8] {
        var accumulator: UInt32 = 0
        var bits = 0
        var output: [UInt8] = []
        for value in values {
            accumulator = (accumulator << 5 | UInt32(value)) & 0xfff
            bits += 5
            if bits >= 8 {
                bits -= 8
                output.append(UInt8((accumulator >> UInt32(bits)) & 0xff))
            }
        }
        guard bits < 5, (accumulator << UInt32(8 - bits)) & 0xff == 0 else { throw AgeError.invalidBech32 }
        return output
    }
}
