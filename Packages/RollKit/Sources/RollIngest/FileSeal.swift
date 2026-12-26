import CryptoKit
import Foundation

/// The box at the end of the files that stand in for an original. It says what the file is, and a checksum shows every
/// cut or changed byte. A HEIC and an MP4 stay valid with it: other programs skip a `uuid` box (ISO 14496-12).
///
///     UInt32 size | "uuid" | 16 bytes `identifier` | payload | 32 bytes SHA-256 | UInt32 size
///
/// The checksum covers every byte before it. The size comes again at the end, so a reader finds the box from there. All
/// numbers are big-endian.
struct FileSeal {
    /// The kind of file: 16 bytes.
    let identifier: [UInt8]

    static let head = 24, tail = 36
    /// One read while the checksum is made.
    private static let step = 4 << 20

    /// The box for a file whose bytes `file` has already seen.
    func box(_ payload: Data, after file: SHA256) -> Data {
        let size = withUnsafeBytes(of: UInt32(Self.head + payload.count + Self.tail).bigEndian) { Data($0) }
        var box = size + Data("uuid".utf8) + Data(identifier) + payload
        var hash = file
        hash.update(data: box)
        box.append(contentsOf: hash.finalize())
        return box + size
    }

    /// Adds the box to a finished file.
    func close(_ url: URL, payload: Data) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let part = try autoreleasepool(invoking: { try file.read(upToCount: Self.step) }), !part.isEmpty {
            try Task.checkCancellation()
            hash.update(data: part)
        }
        try file.write(contentsOf: box(payload, after: hash))
    }

    /// The payload, when a box of this kind is at the end and the checksum is right; nil otherwise. `read` gives the bytes
    /// of a range of the file.
    func payload(length: Int, read: (Range<Int>) throws -> Data) throws -> Data? {
        func number(_ data: Data) -> Int { data.reduce(0) { $0 << 8 | Int($1) } }
        guard length > Self.head + Self.tail else { return nil }
        let size = try number(read((length - 4)..<length))
        guard size > Self.head + Self.tail, size < length else { return nil }
        let start = length - size, end = length - Self.tail
        let head = try read(start..<(start + Self.head))
        guard number(head.prefix(4)) == size, head.dropFirst(4).prefix(4).elementsEqual("uuid".utf8),
              head.dropFirst(8).elementsEqual(identifier)
        else { return nil }
        var hash = SHA256(), place = 0
        while place < end {
            let next = min(place + Self.step, end)
            try autoreleasepool { hash.update(data: try read(place..<next)) }
            place = next
        }
        guard try read(end..<(length - 4)).elementsEqual(hash.finalize()) else { return nil }
        return try read((start + Self.head)..<end)
    }

    /// The same for a file that is too large to be in memory at once.
    func payload(of url: URL) throws -> Data? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try payload(length: Int(file.seekToEnd())) { range in
            try Task.checkCancellation()
            try file.seek(toOffset: UInt64(range.lowerBound))
            let part = try file.read(upToCount: range.count) ?? Data()
            guard part.count == range.count else { throw CocoaError(.fileReadCorruptFile) }
            return part
        }
    }
}
