import CryptoKit
import Darwin
import Foundation

// MARK: - Byte sources and sinks

protocol ByteSource {
    /// Reads up to `count` bytes. Returns an empty array only at the end of the input.
    mutating func read(upTo count: Int) throws -> [UInt8]
}

protocol ByteSink {
    mutating func write<Bytes: DataProtocol>(_ bytes: Bytes) throws
}

struct DataSource: ByteSource {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    mutating func read(upTo count: Int) throws -> [UInt8] {
        let end = min(offset + count, data.endIndex)
        defer { offset = end }
        return Array(data[offset..<end])
    }
}

struct DataSink: ByteSink {
    var data = Data()

    mutating func write<Bytes: DataProtocol>(_ bytes: Bytes) throws {
        data.append(contentsOf: bytes)
    }
}

/// Reads a file with POSIX `read(2)`; closes the descriptor on deinit.
final class FileSource: ByteSource {
    private let descriptor: Int32

    /// `uncached`: reads bypass the cache (`F_NOCACHE`), so the bytes come from the device.
    init(url: URL, uncached: Bool = false) throws {
        descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError.current }
        if uncached { _ = fcntl(descriptor, F_NOCACHE, 1) }
    }

    deinit { close(descriptor) }

    func read(upTo count: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        while true {
            let result = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, count) }
            if result >= 0 {
                buffer.removeSubrange(result...)
                return buffer
            }
            if errno != EINTR { throw POSIXError.current }
        }
    }
}

/// Writes a new file with POSIX `write(2)`. `finish()` runs `F_FULLFSYNC` and closes it.
final class FileSink: ByteSink {
    private var descriptor: Int32

    /// Creates `url`, replacing a leftover file at that path.
    init(creating url: URL) throws {
        descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw POSIXError.current }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    func write<Bytes: DataProtocol>(_ bytes: Bytes) throws {
        for region in bytes.regions {
            try region.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let result = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                    if result < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError.current
                    }
                    offset += result
                }
            }
        }
    }

    func finish() throws {
        guard fcntl(descriptor, F_FULLFSYNC) == 0 else { throw POSIXError.current }
        let result = close(descriptor)
        descriptor = -1
        guard result == 0 else { throw POSIXError.current }
    }
}

/// Passes bytes through to another sink and hashes and counts them.
struct HashingSink<Inner: ByteSink>: ByteSink {
    var inner: Inner
    private(set) var hasher = SHA256()
    private(set) var byteCount: Int64 = 0
    /// Sees every byte written, after the inner sink took it.
    var observer: ((UnsafeRawBufferPointer) -> Void)?

    init(_ inner: Inner) { self.inner = inner }

    mutating func write<Bytes: DataProtocol>(_ bytes: Bytes) throws {
        try inner.write(bytes)
        hasher.update(data: bytes)
        byteCount += Int64(bytes.count)
        if let observer {
            for region in bytes.regions { region.withUnsafeBytes(observer) }
        }
    }
}

/// Passes reads through from another source and hashes and counts the bytes read.
struct HashingSource<Inner: ByteSource>: ByteSource {
    var inner: Inner
    private(set) var hasher = SHA256()
    private(set) var byteCount: Int64 = 0

    init(_ inner: Inner) { self.inner = inner }

    mutating func read(upTo count: Int) throws -> [UInt8] {
        let bytes = try inner.read(upTo: count)
        hasher.update(data: bytes)
        byteCount += Int64(bytes.count)
        return bytes
    }

    /// Lowercase hex SHA-256 of every byte read so far.
    func hex() -> String {
        hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension POSIXError {
    static var current: POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

// MARK: - Buffered reader

/// Buffers a `ByteSource` so the header can be read line by line and the payload chunk by chunk,
/// with one-chunk lookahead to find the final chunk.
struct BufferedReader<Source: ByteSource> {
    private(set) var source: Source
    private var buffer: [UInt8] = []
    private var position = 0
    private var reachedEnd = false
    private static var readSize: Int { 128 * 1024 }

    init(_ source: Source) {
        self.source = source
    }

    private var available: Int { buffer.count - position }

    /// Fills the buffer until it holds `count` bytes or the source ends.
    private mutating func fill(atLeast count: Int) throws {
        guard available < count, !reachedEnd else { return }
        if position > 0 {
            buffer.removeSubrange(..<position)
            position = 0
        }
        while buffer.count < count, !reachedEnd {
            let bytes = try source.read(upTo: max(Self.readSize, count - buffer.count))
            if bytes.isEmpty { reachedEnd = true } else { buffer += bytes }
        }
    }

    /// Returns up to `count` bytes; fewer only at the end of the input.
    mutating func read(upTo count: Int) throws -> [UInt8] {
        try fill(atLeast: count)
        let end = position + min(count, available)
        defer { position = end }
        return Array(buffer[position..<end])
    }

    /// True when no bytes remain.
    mutating func isAtEnd() throws -> Bool {
        try fill(atLeast: 1)
        return available == 0
    }

    /// Returns the bytes up to and including the next LF. At the end of the input it returns the
    /// remaining bytes without LF. Throws `invalidHeader` when no LF comes within `maxLength` bytes.
    mutating func readLine(maxLength: Int) throws -> [UInt8] {
        var scanned = 0
        while true {
            if let newline = buffer[(position + scanned)...].firstIndex(of: 0x0A) {
                let length = newline - position + 1
                guard length <= maxLength else { throw AgeError.invalidHeader }
                defer { position = newline + 1 }
                return Array(buffer[position...newline])
            }
            scanned = available
            guard scanned < maxLength else { throw AgeError.invalidHeader }
            if reachedEnd {
                defer { position = buffer.count }
                return Array(buffer[position...])
            }
            try fill(atLeast: available + 1)
        }
    }
}

// MARK: - STREAM payload

/// The age v1 payload: a 16-byte nonce, then 64 KiB plaintext chunks sealed with ChaCha20-Poly1305
/// under HKDF-SHA-256(ikm = file key, salt = nonce, info = "payload"). The 12-byte chunk nonce is an
/// 11-byte big-endian counter followed by 0x01 for the final chunk and 0x00 for all others.
enum AgeStream {
    static let chunkSize = 64 * 1024
    static let tagSize = 16
    static let encryptedChunkSize = chunkSize + tagSize
    static let nonceSize = 16

    static func payloadKey(fileKey: SymmetricKey, nonce: [UInt8]) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: fileKey, salt: Data(nonce), info: Data("payload".utf8), outputByteCount: 32)
    }

    static func chunkNonce(counter: UInt64, last: Bool) -> ChaChaPoly.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        // Bytes 0...2 are the high bytes of the 11-byte counter and stay zero.
        for index in 0..<8 {
            bytes[3 + index] = UInt8(truncatingIfNeeded: counter >> UInt64(8 * (7 - index)))
        }
        bytes[11] = last ? 0x01 : 0x00
        return try! ChaChaPoly.Nonce(data: bytes)
    }

    static func encrypt<Source: ByteSource, Sink: ByteSink>(
        from reader: inout BufferedReader<Source>, to sink: inout Sink, fileKey: SymmetricKey
    ) throws {
        let nonce = randomBytes(nonceSize)
        try sink.write(nonce)
        let key = payloadKey(fileKey: fileKey, nonce: nonce)

        var counter: UInt64 = 0
        var chunk = try reader.read(upTo: chunkSize)
        while true {
            // A short chunk is final. A full chunk is final when nothing follows it, so a payload that
            // is a multiple of 64 KiB ends with a full final chunk, never an empty one.
            var last = chunk.count < chunkSize
            if !last { last = try reader.isAtEnd() }
            let sealed = try ChaChaPoly.seal(chunk, using: key, nonce: chunkNonce(counter: counter, last: last))
            try sink.write(sealed.ciphertext)
            try sink.write(sealed.tag)
            if last { return }
            counter += 1
            chunk = try reader.read(upTo: chunkSize)
        }
    }

    static func decrypt<Source: ByteSource, Sink: ByteSink>(
        from reader: inout BufferedReader<Source>, to sink: inout Sink, fileKey: SymmetricKey
    ) throws {
        let nonce = try reader.read(upTo: nonceSize)
        guard nonce.count == nonceSize else { throw AgeError.truncated }
        let key = payloadKey(fileKey: fileKey, nonce: nonce)

        var counter: UInt64 = 0
        while true {
            let chunk = try reader.read(upTo: encryptedChunkSize)
            let more = try !reader.isAtEnd()

            // No final chunk before the end of the input.
            guard chunk.count >= tagSize else { throw AgeError.truncated }

            if more {
                // `read(upTo:)` returns a short chunk only at the end of the input, so this one is full.
                guard let plaintext = open(chunk, key: key, counter: counter, last: false) else {
                    throw AgeError.payloadAuthenticationFailed
                }
                try sink.write(plaintext)
                counter += 1
                continue
            }

            // The final chunk may be full-size, but it is empty only when the whole payload is empty.
            guard chunk.count > tagSize || counter == 0 else { throw AgeError.payloadAuthenticationFailed }
            if let plaintext = open(chunk, key: key, counter: counter, last: true) {
                try sink.write(plaintext)
                return
            }
            // A full chunk that is valid only as a non-final chunk: the rest of the file is missing.
            if chunk.count == encryptedChunkSize, open(chunk, key: key, counter: counter, last: false) != nil {
                throw AgeError.truncated
            }
            throw AgeError.payloadAuthenticationFailed
        }
    }

    private static func open(_ chunk: [UInt8], key: SymmetricKey, counter: UInt64, last: Bool) -> Data? {
        let split = chunk.count - tagSize
        guard
            let box = try? ChaChaPoly.SealedBox(
                nonce: chunkNonce(counter: counter, last: last), ciphertext: chunk[..<split], tag: chunk[split...])
        else { return nil }
        return try? ChaChaPoly.open(box, using: key)
    }
}

func randomBytes(_ count: Int) -> [UInt8] {
    SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Array($0) }
}
