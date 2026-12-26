import CryptoKit
import Darwin
import Foundation

/// The outcome of a verified copy.
public struct CopyResult: Sendable, Hashable {
    /// The final file. It is fully written, flushed to stable storage and verified.
    public var destination: URL
    /// Lowercase hex SHA-256 of the bytes (source, written and read back are equal).
    public var sha256Hex: String
    public var byteCount: Int64
    /// This copy made the file. False: the same bytes were there already under this name, as this disk reads names.
    public var moved: Bool

    public init(destination: URL, sha256Hex: String, byteCount: Int64, moved: Bool) {
        self.destination = destination
        self.sha256Hex = sha256Hex
        self.byteCount = byteCount
        self.moved = moved
    }
}

/// Where the copier writes the bytes of the `.partial` file. Tests inject failing sinks.
public protocol FileSink {
    /// Writes all of `data` or throws.
    func write(_ data: UnsafeRawBufferPointer) throws
}

public enum VerifiedCopierError: Error, Sendable, Equatable {
    /// The bytes read back from the `.partial` do not match the bytes read from the source.
    case verificationFailed(expected: String, actual: String)
    /// The source was removed, replaced, truncated or grew while it was copied
    /// (for example the card was pulled out).
    case sourceChanged(path: String)
    /// No free `name (n).ext` slot was found.
    case noAvailableName(fileName: String)
}

/// Copies one file with end-to-end verification:
/// source → `.partial` (hashing on the way) → `F_FULLFSYNC` → read back with `F_NOCACHE`
/// and compare SHA-256 → `renamex_np(RENAME_EXCL)` → fsync the directory.
///
/// Any error removes the `.partial` and rethrows the original error. An existing file with the
/// same content is returned as is; a different file with the same name makes the copy use
/// `name (2).ext`, `name (3).ext`, and so on.
public enum VerifiedCopier {
    public static let blockSize = 8 * 1024 * 1024
    static let maxCollisionIndex = 9_999

    /// `isCancelled` is asked before each block and before the rename: when it returns true, the copy stops,
    /// removes its `.partial` and throws `CancellationError` (an import the user cancelled).
    public static func copy(
        from source: URL,
        toDirectory directory: URL,
        fileName: String,
        progress: (Int64) -> Void,
        sinkFactory: ((FileHandle) -> any FileSink)? = nil,
        isCancelled: () -> Bool = { false }
    ) throws -> CopyResult {
        try copy(from: source, toDirectory: directory, fileName: fileName, progress: progress,
                 sinkFactory: sinkFactory, beforeVerify: { _ in }, isCancelled: isCancelled)
    }

    /// The SHA-256 (lowercase hex) and byte count of a file, read with `F_NOCACHE`. `isCancelled` is asked
    /// before each block; when it returns true, this throws `CancellationError`.
    public static func sha256(of url: URL, isCancelled: () -> Bool = { false }) throws -> (String, Int64) {
        try hashFile(at: url, isCancelled: isCancelled)
    }

    /// The copier's temporary file: `<fileName>.<8 lowercase hex>.partial`.
    static func temporaryName(for fileName: String) -> String {
        "\(fileName).\(UUID().uuidString.prefix(8).lowercased()).partial"
    }

    /// True for a name the copier gives its temporary files (`temporaryName(for:)`), and for nothing else:
    /// a user's `x.partial.jpg` or `holiday.partial` is not one.
    public static func isTemporaryName(_ name: String) -> Bool {
        name.wholeMatch(of: /.+\.[0-9a-f]{8}\.partial/) != nil
    }

    /// `beforeVerify` receives the closed, flushed `.partial` just before the read-back (tests use it).
    static func copy(
        from source: URL,
        toDirectory directory: URL,
        fileName: String,
        progress: (Int64) -> Void,
        sinkFactory: ((FileHandle) -> any FileSink)?,
        beforeVerify: (URL) -> Void,
        isCancelled: () -> Bool = { false }
    ) throws -> CopyResult {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let partial = directory.appendingPathComponent(temporaryName(for: fileName))
        var partialExists = false
        do {
            // 1. Copy source → .partial, hashing the source bytes on the way.
            // O_RDWR (not O_WRONLY) so the pages can be mapped and invalidated after the flush.
            let partialFD = try posixCall { open(partial.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o644) }
            partialExists = true
            let (sourceHash, byteCount): (String, Int64)
            do {
                // Page-aligned 8 MiB writes then bypass the unified buffer cache.
                try posixCall { fcntl(partialFD, F_NOCACHE, 1) }
                let handle = FileHandle(fileDescriptor: partialFD, closeOnDealloc: false)
                let sink = sinkFactory?(handle) ?? DescriptorSink(fd: partialFD)
                (sourceHash, byteCount) = try copyBytes(from: source, to: sink, progress: progress, isCancelled: isCancelled)
                // 2. Flush to stable storage, then drop any cached pages (e.g. the unaligned
                //    tail, or writes from an injected sink) so the read-back hits the device.
                try fullSync(partialFD)
                try evictCachedPages(partialFD)
            } catch {
                close(partialFD)
                throw error
            }
            // close() is not retried on EINTR: the descriptor is released either way.
            if close(partialFD) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

            // 3. Read back, bypassing the cache, and compare.
            beforeVerify(partial)
            let (writtenHash, writtenCount) = try hashFile(at: partial)
            guard writtenHash == sourceHash, writtenCount == byteCount else {
                throw VerifiedCopierError.verificationFailed(expected: sourceHash, actual: writtenHash)
            }

            // 4. Move into place without replacing anything. A cancelled copy never gets its name.
            if isCancelled() { throw CancellationError() }
            let (destination, moved) = try place(
                partial, in: directory, fileName: fileName, sha256Hex: sourceHash, byteCount: byteCount)
            if moved { partialExists = false } else { unlink(partial.path); partialExists = false }

            // 5. Make the rename durable.
            try syncDirectory(directory)
            return CopyResult(destination: destination, sha256Hex: sourceHash, byteCount: byteCount, moved: moved)
        } catch {
            if partialExists { unlink(partial.path) }
            throw error
        }
    }

    // MARK: - Steps

    /// Streams the source into the sink and returns the SHA-256 and the byte count.
    /// Detects a source that disappears or changes while it is read.
    private static func copyBytes(
        from source: URL, to sink: any FileSink, progress: (Int64) -> Void, isCancelled: () -> Bool
    ) throws -> (String, Int64) {
        let fd = try posixCall { open(source.path, O_RDONLY | O_CLOEXEC) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var opened = stat()
        try posixCall { fstat(fd, &opened) }
        let expectedSize = Int64(opened.st_size)

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: blockSize, alignment: Int(getpagesize()))
        defer { buffer.deallocate() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            if isCancelled() { throw CancellationError() }
            let count = try readFully(fd, into: buffer)
            if count == 0 { break }
            let chunk = UnsafeRawBufferPointer(rebasing: buffer[0..<count])
            hasher.update(bufferPointer: chunk)
            try sink.write(chunk)
            total += Int64(count)
            progress(total)
            try checkSourceUnchanged(source, opened: opened)
        }
        try checkSourceUnchanged(source, opened: opened)
        guard total == expectedSize else { throw VerifiedCopierError.sourceChanged(path: source.path) }
        return (hex(hasher.finalize()), total)
    }

    /// Hashes a file with `F_NOCACHE` so the bytes come from the device, not the page cache.
    static func hashFile(at url: URL, isCancelled: () -> Bool = { false }) throws -> (String, Int64) {
        let fd = try posixCall { open(url.path, O_RDONLY | O_CLOEXEC) }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: blockSize, alignment: Int(getpagesize()))
        defer { buffer.deallocate() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            if isCancelled() { throw CancellationError() }
            let count = try readFully(fd, into: buffer)
            if count == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
            total += Int64(count)
        }
        return (hex(hasher.finalize()), total)
    }

    /// Renames the partial to the first free name (`moved` is true). A slot that already holds
    /// the same bytes is returned instead (`moved` is false; the caller removes the partial).
    private static func place(
        _ partial: URL, in directory: URL, fileName: String, sha256Hex: String, byteCount: Int64
    ) throws -> (URL, moved: Bool) {
        for index in 1...maxCollisionIndex {
            let candidate = directory.appendingPathComponent(collisionName(fileName, index: index))
            if renamex_np(partial.path, candidate.path, UInt32(RENAME_EXCL)) == 0 {
                return (candidate, true)
            }
            let code = errno
            guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            var existing = stat()
            if stat(candidate.path, &existing) == 0, Int64(existing.st_size) == byteCount,
               (S_IFMT & existing.st_mode) == S_IFREG,
               try hashFile(at: candidate).0 == sha256Hex {
                return (candidate, false)
            }
        }
        throw VerifiedCopierError.noAvailableName(fileName: fileName)
    }

    /// `name.ext` for index 1, `name (n).ext` after that.
    public static func collisionName(_ fileName: String, index: Int) -> String {
        guard index > 1 else { return fileName }
        let ns = fileName as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        return ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
    }

    private static func checkSourceUnchanged(_ source: URL, opened: stat) throws {
        var now = stat()
        guard stat(source.path, &now) == 0,
              now.st_dev == opened.st_dev,
              now.st_ino == opened.st_ino,
              now.st_size == opened.st_size
        else { throw VerifiedCopierError.sourceChanged(path: source.path) }
    }

    /// `F_FULLFSYNC`, falling back to `fsync` on file systems that do not support it.
    static func fullSync(
        _ fd: Int32,
        fullFsync: (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) },
        plainFsync: (Int32) -> Int32 = { fsync($0) }
    ) throws {
        if fullFsync(fd) == 0 { return }
        let code = errno
        // Only "not supported here" falls back. A real failure (EIO, …) must not be hidden by a
        // later fsync that returns 0.
        guard [ENOTSUP, ENOTTY, EINVAL].contains(code) else {
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        try posixCall { plainFsync(fd) }
    }

    /// Removes the file's pages from the unified buffer cache (`msync(MS_INVALIDATE)` on a
    /// shared mapping), so a later `F_NOCACHE` read comes from the device. Call after the flush.
    static func evictCachedPages(_ fd: Int32) throws {
        var info = stat()
        try posixCall { fstat(fd, &info) }
        let length = Int(info.st_size)
        guard length > 0 else { return }
        guard let map = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { munmap(map, length) }
        try posixCall { msync(map, length, MS_INVALIDATE) }
    }

    static func syncDirectory(_ directory: URL) throws {
        let fd = try posixCall { open(directory.path, O_RDONLY | O_CLOEXEC) }
        defer { close(fd) }
        try fullSync(fd)
    }

    // MARK: - POSIX helpers

    /// Reads until the buffer is full or EOF. Returns the number of bytes read.
    private static func readFully(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        var filled = 0
        while filled < buffer.count {
            let n = read(fd, buffer.baseAddress! + filled, buffer.count - filled)
            if n > 0 { filled += n; continue }
            if n == 0 { break }
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return filled
    }

    @discardableResult
    private static func posixCall(_ body: () -> Int32) throws -> Int32 {
        while true {
            let result = body()
            if result >= 0 { return result }
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// The default sink: writes to the `.partial` file descriptor, handling short writes.
struct DescriptorSink: FileSink {
    let fd: Int32

    func write(_ data: UnsafeRawBufferPointer) throws {
        var offset = 0
        while offset < data.count {
            let n = Darwin.write(fd, data.baseAddress! + offset, data.count - offset)
            if n >= 0 { offset += n; continue }
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
