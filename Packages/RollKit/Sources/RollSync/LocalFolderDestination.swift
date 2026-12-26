import CryptoKit
import Darwin
import Foundation

/// A destination in a local folder. Used by tests, as the reference for resume behaviour, and by `DriveDestination`.
///
/// An upload writes `<key>.partial` in 1 MiB chunks, saves the resume offset after every chunk is on disk,
/// checks the SHA-256 of the finished `.partial`, then renames it to `<key>` without replacing anything.
public final class LocalFolderDestination: Destination {
    public let id: String
    public let root: URL
    /// Test hook: throw `DestinationError.unreachable` once this many bytes were written in one `upload` call.
    let failAfterBytes: Int64?
    /// The name of an external drive, for messages. Checksums on a drive are made of the bytes on the disk, never of
    /// the ones that the Mac still has in memory.
    let driveName: String?
    private var readsFromDisk: Bool { driveName != nil }

    static let chunkSize = 1 << 20

    struct ResumeState: Codable, Hashable {
        var offset: Int64
    }

    public convenience init(id: String, root: URL, failAfterBytes: Int64? = nil) {
        self.init(id: id, root: root, failAfterBytes: failAfterBytes, driveName: nil)
    }

    init(id: String, root: URL, failAfterBytes: Int64?, driveName: String?) {
        self.id = id
        self.root = root
        self.failAfterBytes = failAfterBytes
        self.driveName = driveName
    }

    public func upload(
        _ r: UploadRequest,
        resume: Data?,
        saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try ObjectKey.validate(r.key)
        try requireRoot()
        let finalURL = url(for: r.key)
        let partialURL = URL(fileURLWithPath: finalURL.path + ObjectKey.partialSuffix)

        if FileManager.default.fileExists(atPath: finalURL.path) {
            guard try await verify(r, progress: { _ in progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount)) })
            else { throw DestinationError.remoteFileChanged }
            // An earlier attempt can have ended just before this.
            try flushFolder(finalURL.deletingLastPathComponent().path)
            progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
            return
        }
        if readsFromDisk, let largest = Self.largestFile(bits: pathconf(root.path, _PC_FILESIZEBITS)), r.byteCount > largest {
            throw posixError("size", code: EFBIG)
        }

        try makeFolders(to: finalURL.deletingLastPathComponent())

        let source = try FileHandle(forReadingFrom: r.localFile)
        defer { try? source.close() }
        let sourceSize = try source.seekToEnd()
        guard sourceSize == UInt64(r.byteCount) else {
            throw DestinationError.misconfigured(
                "\(r.localFile.lastPathComponent) has \(sourceSize) bytes, expected \(r.byteCount).")
        }

        let fd = Darwin.open(partialURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw posixError("open \(partialURL.lastPathComponent)") }
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError("fstat") }
        var offset: Int64 = 0
        if let resume, let state = try? JSONDecoder().decode(ResumeState.self, from: resume) {
            // Only bytes the saved state vouches for are kept; anything after them is written again.
            offset = max(0, min(state.offset, Int64(info.st_size), r.byteCount))
            offset -= offset % Int64(Self.chunkSize)
        }
        guard ftruncate(fd, off_t(offset)) == 0 else { throw posixError("ftruncate") }
        try source.seek(toOffset: UInt64(offset))
        progress(TransferProgress(bytesDone: offset, bytesTotal: r.byteCount))

        var writtenThisCall: Int64 = 0
        while offset < r.byteCount {
            try Task.checkCancellation()
            guard let block = try source.read(upToCount: Self.chunkSize), !block.isEmpty else {
                throw DestinationError.misconfigured("\(r.localFile.lastPathComponent) ended early.")
            }
            if let limit = failAfterBytes, writtenThisCall + Int64(block.count) >= limit {
                try writeAll(fd, block.prefix(Int(limit - writtenThisCall)), at: offset)
                throw DestinationError.unreachable("Simulated failure after \(limit) bytes.")
            }
            try writeAll(fd, block, at: offset)
            guard fsync(fd) == 0 else { throw posixError("fsync") }
            offset += Int64(block.count)
            writtenThisCall += Int64(block.count)
            try await saveResume(JSONEncoder().encode(ResumeState(offset: offset)))
            progress(TransferProgress(bytesDone: offset, bytesTotal: r.byteCount))
        }
        try flush(fd)

        if readsFromDisk { FileDigest.dropFromMemory(fd) }
        let written = try FileDigest.sha256Hex(of: partialURL, fromDisk: readsFromDisk) { _ in
            progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
        }
        guard written == r.sha256Hex.lowercased() else {
            // The partial is ours and wrong; start the next attempt from zero.
            _ = ftruncate(fd, 0)
            try await saveResume(JSONEncoder().encode(ResumeState(offset: 0)))
            throw DestinationError.verificationMismatch
        }

        if let code = Self.renameWithoutReplacing(partialURL, finalURL) {
            if code == EEXIST {
                guard try await verify(r) else { throw DestinationError.remoteFileChanged }
            } else {
                throw posixError("rename", code: code)
            }
        }
        // The new name is safe only when the folder is on the disk too.
        try flushFolder(finalURL.deletingLastPathComponent().path)
    }

    public func verify(_ r: UploadRequest) async throws -> Bool {
        try await verify(r, progress: { _ in })
    }

    public func verify(_ r: UploadRequest, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> Bool {
        try ObjectKey.validate(r.key)
        let finalURL = url(for: r.key)
        var info = stat()
        guard stat(finalURL.path, &info) == 0 else {
            // Only a missing file is an answer. A disk that cannot be read is an error.
            guard errno == ENOENT || errno == ENOTDIR else { throw posixError("stat") }
            return false
        }
        guard Int64(info.st_size) == r.byteCount else { return false }
        return try FileDigest.sha256Hex(of: finalURL, fromDisk: readsFromDisk) { done in
            progress(TransferProgress(bytesDone: done, bytesTotal: r.byteCount))
        } == r.sha256Hex.lowercased()
    }

    public func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try ObjectKey.validate(key)
        let stored = self.url(for: key)
        guard FileManager.default.fileExists(atPath: stored.path) else {
            throw DestinationError.misconfigured("No object is stored at \(key).")
        }
        let input = try FileHandle(forReadingFrom: stored)
        defer { try? input.close() }
        let total = Int64(try input.seekToEnd())
        try input.seek(toOffset: 0)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try output.truncate(atOffset: 0)
        var done: Int64 = 0
        while let block = try input.read(upToCount: Self.chunkSize), !block.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: block)
            done += Int64(block.count)
            progress(TransferProgress(bytesDone: done, bytesTotal: total))
        }
        try output.synchronize()
    }

    /// A folder that cannot be read to its end is an error, never a shorter list: a missing name can mean a missing copy.
    public func list(prefix: String) async throws -> [RemoteObject] {
        try requireRoot()
        // Only the deepest folder that the prefix names fully is read.
        let first = prefix.lastIndex(of: "/").map { String(prefix[...$0]) } ?? ""
        try ObjectKey.validateRoot(first)
        var objects: [RemoteObject] = []
        var folders = [first]
        while let folder = folders.popLast() {
            try Task.checkCancellation()
            guard let stream = opendir(root.path + "/" + folder) else {
                // No file with this prefix was stored yet.
                if folder == first, errno == ENOENT || errno == ENOTDIR { return [] }
                throw posixError("opendir")
            }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    guard errno == 0 else { throw posixError("readdir") }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                }
                guard name != ".", name != "..", !name.hasPrefix(Self.macOSPrefix) else { continue }
                var info = stat()
                guard lstat(root.path + "/" + folder + name, &info) == 0 else {
                    // Renamed or deleted since `readdir`.
                    if errno == ENOENT { continue }
                    throw posixError("lstat")
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    folders.append(folder + name + "/")
                case S_IFREG where !name.hasSuffix(ObjectKey.partialSuffix) && (folder + name).hasPrefix(prefix):
                    objects.append(RemoteObject(key: folder + name, size: Int64(info.st_size)))
                default:
                    continue
                }
            }
        }
        return objects.sorted { $0.key < $1.key }
    }

    /// macOS puts a `._name` file next to `name` on a disk that has no room for its attributes (exFAT). It is no object.
    static let macOSPrefix = "._"

    public func checkConnection() async throws {
        try requireRoot()
        guard FileManager.default.isWritableFile(atPath: root.path) else {
            throw DestinationError.unreachable("\(root.path) is not writable.")
        }
    }

    // MARK: - Pause and delete

    /// Removes `<key>` and its `.partial`. A missing file is success.
    public func delete(key: String) async throws {
        try ObjectKey.validate(key)
        try requireRoot()
        let finalURL = url(for: key)
        for path in [finalURL.path, finalURL.path + ObjectKey.partialSuffix] {
            do {
                try FileManager.default.removeItem(atPath: path)
            } catch CocoaError.fileNoSuchFile {
                continue
            }
        }
    }

    // MARK: - Helpers

    /// The largest file that a disk can hold (FAT32: 4 GB), from `_PC_FILESIZEBITS`, which counts the sign. Nil when the
    /// format sets no limit that matters.
    static func largestFile(bits: Int) -> Int64? { (2..<64).contains(bits) ? (Int64(1) << (bits - 1)) - 1 : nil }

    /// Writes a file or a folder down to the disk itself, past the memory of the disk, so that a loss of power loses
    /// nothing. A disk that does not know that gets the plain flush.
    private func flush(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard [ENOTSUP, EOPNOTSUPP, EINVAL, ENOTTY].contains(errno) else { throw posixError("F_FULLFSYNC") }
        guard fsync(fd) == 0 else { throw posixError("fsync") }
    }

    private func flushFolder(_ path: String) throws {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw posixError("open folder") }
        defer { Darwin.close(fd) }
        try flush(fd)
    }

    /// Makes the folders between `root` and `folder`, one by one. `root` itself is never made: a root that is gone (a
    /// drive that was taken out) is an error, and nothing appears in its place.
    func makeFolders(to folder: URL) throws {
        let base = root.path, target = folder.path
        guard target != base else { return }
        guard target.hasPrefix(base.hasSuffix("/") ? base : base + "/") else { throw POSIXError(.EINVAL) }
        var path = base
        for name in target.dropFirst(base.count).split(separator: "/") {
            let parent = path
            path += (path.hasSuffix("/") ? "" : "/") + name
            if mkdir(path, 0o755) == 0 {
                try flushFolder(parent)
                continue
            }
            if errno == EEXIST { continue }
            if errno == ENOENT { throw DestinationError.unreachable("\(base) is not available.") }
            throw posixError("mkdir")
        }
    }

    /// Nil when the file has its name, else the error number: `EEXIST` when the name is taken.
    static func renameWithoutReplacing(_ from: URL, _ to: URL) -> Int32? {
        if renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 { return nil }
        guard errno == ENOTSUP else { return errno }
        // exFAT, the format of many drives, cannot do both in one step. Only this engine writes here.
        var info = stat()
        if lstat(to.path, &info) == 0 { return EEXIST }
        guard errno == ENOENT else { return errno }
        return rename(from.path, to.path) == 0 ? nil : errno
    }

    private func url(for key: String) -> URL {
        root.appendingPathComponent(key, isDirectory: false)
    }

    private func requireRoot() throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw DestinationError.unreachable("\(root.path) is not available.")
        }
    }

    private func writeAll(_ fd: Int32, _ data: Data, at offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            var written = 0
            while written < raw.count {
                let result = pwrite(fd, raw.baseAddress! + written, raw.count - written, off_t(offset) + off_t(written))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw posixError("pwrite")
                }
                written += result
            }
        }
    }

    /// For a drive, what only the user can change is said in plain words.
    func posixError(_ operation: String, code: Int32 = errno) -> Error {
        let error = POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        switch (code, driveName) {
        case (ENOSPC, let drive?), (EDQUOT, let drive?):
            return DestinationError.takesNoFiles("\(drive) is full. Make space on it, or choose another drive.")
        case (ENOSPC, nil), (EDQUOT, nil):
            return DestinationError.unreachable("\(operation): the destination disk is full.")
        case (EROFS, let drive?):
            return DestinationError.takesNoFiles("\(drive) is read-only, so Album cannot copy files to it.")
        case (EFBIG, let drive?):
            return DestinationError.misconfigured(
                "\(drive) cannot store a file larger than 4 GB. Format the drive as exFAT or APFS, or choose another one.")
        default:
            return error
        }
    }
}

enum FileDigest {
    /// `fromDisk`: past the memory of the Mac. `progress` gets the bytes read so far.
    static func sha256Hex(of url: URL, fromDisk: Bool = false, progress: (Int64) -> Void = { _ in }) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if fromDisk {
            dropFromMemory(handle.fileDescriptor)
            _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
        }
        var hasher = SHA256()
        var done: Int64 = 0
        while let block = try handle.read(upToCount: 4 << 20), !block.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: block)
            done += Int64(block.count)
            progress(done)
        }
        return Data(hasher.finalize()).lowercaseHex
    }

    /// `F_NOCACHE` alone still reads the pages that are in memory. Call it after the file was flushed.
    static func dropFromMemory(_ fd: Int32) {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0,
              let map = mmap(nil, Int(info.st_size), PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED
        else { return }
        msync(map, Int(info.st_size), MS_INVALIDATE)
        munmap(map, Int(info.st_size))
    }
}
