import CryptoKit
import Foundation

/// One recipient stanza: `-> type arguments…` followed by the base64 body wrapped at 64 columns.
struct AgeStanza: Equatable, Sendable {
    var type: String
    /// The arguments after the type.
    var arguments: [String]
    var body: Data
}

/// The textual age v1 header (C2SP age.md, "Header").
struct AgeHeader {
    static let versionLine = Array("age-encryption.org/v1\n".utf8)
    static let maxLength = 1 << 20

    var stanzas: [AgeStanza]

    /// Serializes the header and appends the MAC line computed with `fileKey`.
    func encoded(fileKey: SymmetricKey) throws -> Data {
        guard !stanzas.isEmpty else { throw AgeError.invalidHeader }
        var header = Data(Self.versionLine)
        for stanza in stanzas {
            let words = [stanza.type] + stanza.arguments
            guard words.allSatisfy(Self.isValidArgument) else { throw AgeError.invalidHeader }
            header.append(contentsOf: Array("-> \(words.joined(separator: " "))\n".utf8))

            let body = Array(Base64Raw.encode(stanza.body).utf8)
            var start = 0
            while body.count - start >= 64 {
                header.append(contentsOf: body[start..<(start + 64)])
                header.append(0x0A)
                start += 64
            }
            // The body always ends with a line shorter than 64 columns, possibly empty.
            header.append(contentsOf: body[start...])
            header.append(0x0A)
        }
        header.append(contentsOf: Array("---".utf8))
        let mac = Self.mac(header, fileKey: fileKey)
        header.append(contentsOf: Array(" \(Base64Raw.encode(mac))\n".utf8))
        return header
    }

    /// Parses a complete header held in memory. The bytes after the header are ignored.
    static func parse(_ data: Data) throws -> ParsedHeader {
        var reader = BufferedReader(DataSource(data))
        return try read(from: &reader)
    }

    /// Reads the header from `reader`, leaving the reader at the first byte of the payload.
    static func read<Source: ByteSource>(from reader: inout BufferedReader<Source>) throws -> ParsedHeader {
        var raw = Data()

        let version = try reader.readLine(maxLength: versionLine.count)
        guard version == versionLine else {
            if version.last != 0x0A, versionLine.starts(with: version) { throw AgeError.truncated }
            throw AgeError.invalidHeader
        }
        raw.append(contentsOf: version)

        var stanzas: [AgeStanza] = []
        while true {
            let line = try readHeaderLine(&reader, raw: raw)

            if line.starts(with: Array("---".utf8)) {
                // "--- " 43base64char LF
                guard line.count == 4 + 43 + 1, line[3] == UInt8(ascii: " "),
                    let mac = try? Base64Raw.decode(line[4..<47]), mac.count == 32
                else { throw AgeError.invalidHeader }
                guard !stanzas.isEmpty else { throw AgeError.invalidHeader }
                raw.append(contentsOf: Array("---".utf8))
                return ParsedHeader(stanzas: stanzas, bytesBeforeMAC: raw, mac: mac)
            }

            guard line.starts(with: Array("-> ".utf8)) else { throw AgeError.invalidHeader }
            raw.append(contentsOf: line)
            let words = line[3..<(line.count - 1)]
                .split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
            guard !words.isEmpty, words.allSatisfy(isValidArgument) else { throw AgeError.invalidHeader }

            var body = Data()
            while true {
                let bodyLine = try readHeaderLine(&reader, raw: raw)
                raw.append(contentsOf: bodyLine)
                let text = bodyLine.dropLast()
                guard text.count <= 64 else { throw AgeError.invalidHeader }
                body.append(try Base64Raw.decode(text))
                if text.count < 64 { break }
            }
            stanzas.append(AgeStanza(type: words[0], arguments: Array(words.dropFirst()), body: body))
        }
    }

    private static func readHeaderLine<Source: ByteSource>(
        _ reader: inout BufferedReader<Source>, raw: Data
    ) throws -> [UInt8] {
        let remaining = maxLength - raw.count
        guard remaining > 0 else { throw AgeError.invalidHeader }
        let line = try reader.readLine(maxLength: remaining)
        guard line.last == 0x0A else { throw AgeError.truncated }
        return line
    }

    /// `argument = 1*VCHAR`
    static func isValidArgument(_ argument: String) -> Bool {
        !argument.isEmpty && argument.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }

    static func mac(_ headerUpToDashes: Data, fileKey: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: headerUpToDashes, using: macKey(fileKey)))
    }

    static func macKey(_ fileKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: fileKey, salt: Data(), info: Data("header".utf8), outputByteCount: 32)
    }
}

struct ParsedHeader {
    var stanzas: [AgeStanza]
    /// The header bytes up to and including `---`, which the MAC covers.
    var bytesBeforeMAC: Data
    var mac: Data

    func verifyMAC(fileKey: SymmetricKey) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: bytesBeforeMAC, using: AgeHeader.macKey(fileKey))
    }
}

/// Standard base64 (RFC 4648 section 4) without padding. The decoder accepts only canonical encodings.
enum Base64Raw {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)

    private static let reverse: [Int8] = {
        var table = [Int8](repeating: -1, count: 256)
        for (index, character) in alphabet.enumerated() { table[Int(character)] = Int8(index) }
        return table
    }()

    static func encode(_ data: Data) -> String {
        var output: [UInt8] = []
        output.reserveCapacity((data.count * 4 + 2) / 3)
        let bytes = Array(data)
        var index = 0
        while index + 3 <= bytes.count {
            let value = UInt32(bytes[index]) << 16 | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2])
            output += [18, 12, 6, 0].map { alphabet[Int((value >> $0) & 63)] }
            index += 3
        }
        switch bytes.count - index {
        case 1:
            let value = UInt32(bytes[index]) << 16
            output += [18, 12].map { alphabet[Int((value >> $0) & 63)] }
        case 2:
            let value = UInt32(bytes[index]) << 16 | UInt32(bytes[index + 1]) << 8
            output += [18, 12, 6].map { alphabet[Int((value >> $0) & 63)] }
        default:
            break
        }
        return String(decoding: output, as: UTF8.self)
    }

    static func decode<Bytes: Collection>(_ text: Bytes) throws -> Data where Bytes.Element == UInt8 {
        var values: [UInt32] = []
        values.reserveCapacity(text.count)
        for character in text {
            let value = reverse[Int(character)]
            guard value >= 0 else { throw AgeError.invalidHeader }
            values.append(UInt32(value))
        }
        guard values.count % 4 != 1 else { throw AgeError.invalidHeader }

        var output = Data()
        output.reserveCapacity(values.count * 3 / 4)
        var index = 0
        while index + 4 <= values.count {
            let value = values[index] << 18 | values[index + 1] << 12 | values[index + 2] << 6 | values[index + 3]
            output.append(contentsOf: [UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)])
            index += 4
        }
        switch values.count - index {
        case 2:
            // 12 bits for one byte: the low 4 bits must be zero.
            guard values[index + 1] & 0x0f == 0 else { throw AgeError.invalidHeader }
            output.append(UInt8((values[index] << 2 | values[index + 1] >> 4) & 0xff))
        case 3:
            // 18 bits for two bytes: the low 2 bits must be zero.
            guard values[index + 2] & 0x03 == 0 else { throw AgeError.invalidHeader }
            let value = values[index] << 18 | values[index + 1] << 12 | values[index + 2] << 6
            output.append(contentsOf: [UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff)])
        default:
            break
        }
        return output
    }
}
