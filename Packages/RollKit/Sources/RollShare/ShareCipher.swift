import CryptoKit
import Darwin
import Foundation

/// The encryption of the files of a share. The page undoes it with WebCrypto (`Resources/format.js`), so there is nothing
/// here that a browser does not have.
///
///     fileKey = HKDF-SHA256(shareKey, salt: file id as UTF-8, info: "album-share-file-v1")
///     stored  = AES-256-GCM of each 1 MiB chunk (the last one is shorter), each followed by its 16-byte tag
///     nonce   = 11-byte big-endian chunk counter from 0 || 1 for the last chunk, 0 for all others
///
/// The file has no header. Its id is in the key and its end is in the last nonce, so a file that was changed, cut,
/// reordered or swapped fails. An empty file is one empty last chunk; no other file has an empty chunk.
public enum ShareCipher {
    static let chunkSize = 1 << 20
    static let tagSize = 16
    private static let fileInfo = Data("album-share-file-v1".utf8)

    /// The size of a file of `plain` bytes after the encryption.
    public static func storedSize(of plain: Int64) -> Int64 {
        let chunk = Int64(chunkSize)
        return plain + Int64(tagSize) * max(1, (plain + chunk - 1) / chunk)
    }

    // MARK: - Files

    /// Encrypts `file` to `output`, one chunk at a time. Writes `<output>.partial` and renames it when it is complete.
    /// Throws `EEXIST` and leaves `output` as it is when it already exists. `fileID` comes from
    /// `ShareFiles.newFileID()` and is used for these bytes only.
    public static func encrypt(file: URL, to output: URL, fileID: String, secret: ShareSecret) throws {
        let key = try fileKey(fileID, secret: secret)
        try transform(file, to: output) { read, write in try encrypt(from: read, to: write, key: key) }
    }

    /// Decrypts `file` to `output`. Nothing is left at `output` or `<output>.partial` when a check fails.
    public static func decrypt(file: URL, to output: URL, fileID: String, secret: ShareSecret) throws {
        let key = try fileKey(fileID, secret: secret)
        try transform(file, to: output) { read, write in try decrypt(from: read, to: write, key: key) }
    }

    // MARK: - In memory

    public static func encrypt(data: Data, fileID: String, secret: ShareSecret) throws -> Data {
        try encrypt(data, key: fileKey(fileID, secret: secret))
    }

    public static func decrypt(data: Data, fileID: String, secret: ShareSecret) throws -> Data {
        try decrypt(data, key: fileKey(fileID, secret: secret))
    }

    static func encrypt(_ data: Data, key: SymmetricKey) throws -> Data {
        var output = Data(capacity: Int(storedSize(of: Int64(data.count))))
        try encrypt(from: reader(of: data), to: { output.append($0) }, key: key)
        return output
    }

    static func decrypt(_ data: Data, key: SymmetricKey) throws -> Data {
        var output = Data(capacity: data.count)
        try decrypt(from: reader(of: data), to: { output.append($0) }, key: key)
        return output
    }

    // MARK: - Keys

    static func fileKey(_ fileID: String, secret: ShareSecret) throws -> SymmetricKey {
        guard ShareFiles.isFileID(fileID) else { throw ShareError.invalidFileID }
        return key(for: fileID, secret: secret)
    }

    /// The key of the list. `edition` is new for every write (see `ShareManifest`).
    static func listKey(edition: [UInt8], secret: ShareSecret) -> SymmetricKey {
        key(for: "list.\(ShareFiles.hexString(edition))", secret: secret)
    }

    private static func key(for id: String, secret: ShareSecret) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: secret.shareKey, salt: Data(id.utf8), info: fileInfo, outputByteCount: 32)
    }

    static func nonce(counter: UInt64, last: Bool) -> AES.GCM.Nonce {
        // Bytes 0...2 are the high bytes of the 11-byte counter and stay zero.
        var bytes = [UInt8](repeating: 0, count: 12)
        for index in 0..<8 {
            bytes[3 + index] = UInt8(truncatingIfNeeded: counter >> UInt64(8 * (7 - index)))
        }
        bytes[11] = last ? 1 : 0
        return try! AES.GCM.Nonce(data: bytes)
    }

    // MARK: - Chunks

    /// Returns exactly the asked number of bytes; fewer only at the end of the input.
    private typealias Reader = (Int) throws -> Data
    private typealias Writer = (Data) throws -> Void

    private static func encrypt(from read: Reader, to write: Writer, key: SymmetricKey) throws {
        var counter: UInt64 = 0
        try eachChunk(of: chunkSize, from: read) { chunk, last in
            let box = try AES.GCM.seal(chunk, using: key, nonce: nonce(counter: counter, last: last))
            try write(box.ciphertext)
            try write(box.tag)
            counter += 1
        }
    }

    private static func decrypt(from read: Reader, to write: Writer, key: SymmetricKey) throws {
        var counter: UInt64 = 0
        try eachChunk(of: chunkSize + tagSize, from: read) { chunk, last in
            // An empty chunk is right only when the whole file is empty.
            guard chunk.count > tagSize || (chunk.count == tagSize && counter == 0),
                let box = try? AES.GCM.SealedBox(
                    nonce: nonce(counter: counter, last: last), ciphertext: chunk.dropLast(tagSize),
                    tag: chunk.suffix(tagSize)),
                let plain = try? AES.GCM.open(box, using: key)
            else { throw ShareError.damaged }
            try write(plain)
            counter += 1
        }
    }

    /// Calls `body` for every chunk of `size` bytes and says which one is the last. An empty input is one empty last chunk.
    private static func eachChunk(of size: Int, from read: Reader, _ body: (Data, _ last: Bool) throws -> Void) throws {
        var chunk = try read(size)
        while true {
            // Without the pool, the chunks of a long video would stay in memory until the end.
            let next = try autoreleasepool {
                let next = chunk.count < size ? Data() : try read(size)
                try body(chunk, next.isEmpty)
                return next
            }
            if next.isEmpty { return }
            chunk = next
        }
    }

    private static func reader(of data: Data) -> Reader {
        var rest = data[...]
        return { count in
            defer { rest = rest.dropFirst(count) }
            return rest.prefix(count)
        }
    }

    // MARK: - Atomic files

    private static func transform(_ file: URL, to output: URL, _ body: (Reader, Writer) throws -> Void) throws {
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        let partial = URL(fileURLWithPath: output.path + ".partial")
        do {
            // Replaces a leftover of a run that was stopped.
            guard FileManager.default.createFile(atPath: partial.path, contents: nil) else { throw POSIXError(.EIO) }
            let sink = try FileHandle(forWritingTo: partial)
            defer { try? sink.close() }
            try body({ try source.readFully($0) }, { try sink.write(contentsOf: $0) })
            // No sync to the disk: if the Mac stops before the upload, the file is made again with a new file id.
            guard renamex_np(partial.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            unlink(partial.path)
            throw error
        }
    }
}

extension FileHandle {
    /// Reads `count` bytes; fewer only at the end of the file.
    fileprivate func readFully(_ count: Int) throws -> Data {
        var data = Data()
        while data.count < count, let more = try read(upToCount: count - data.count), !more.isEmpty { data += more }
        return data
    }
}
