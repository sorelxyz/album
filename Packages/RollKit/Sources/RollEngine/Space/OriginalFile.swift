import Darwin
import Foundation
import RollIngest

/// One file of the library folder, opened so that a removal can only remove exactly this file.
///
/// The path is walked from the library folder one name at a time, and no step follows a symbolic link. The folder and the
/// file stay open: what `hash()` read and what `remove()` deletes is the same file (`Identity`), whatever happens to the
/// path in between.
final class OriginalFile: Sendable {
    /// Changes when the file is another one or was written to.
    struct Identity: Equatable, Sendable {
        var device: dev_t
        var inode: ino_t
        var size: off_t
        var modified: timespec
        var changed: timespec

        fileprivate init(_ s: stat) {
            (device, inode, size, modified, changed) = (s.st_dev, s.st_ino, s.st_size, s.st_mtimespec, s.st_ctimespec)
        }

        static func == (a: Identity, b: Identity) -> Bool {
            a.isSameFile(as: b) && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
                && a.changed.tv_sec == b.changed.tv_sec && a.changed.tv_nsec == b.changed.tv_nsec
        }

        /// A rename changes the times of a file, not these.
        fileprivate func isSameFile(as other: Identity) -> Bool {
            device == other.device && inode == other.inode && size == other.size
        }
    }

    enum Failure: LocalizedError, Equatable {
        /// Not a file in the library folder, or the way there is a link.
        case notInLibrary
        case missing
        /// Another file is at the path, or the file was written to.
        case changed
        case system(Int32)

        var errorDescription: String? {
            switch self {
            case .notInLibrary: "It is no file in the library folder."
            case .missing: "The file is not there."
            case .changed: "The file changed a moment ago."
            case .system(let code): String(cString: strerror(code)) + "."
            }
        }
    }

    private let folder: Int32
    private let file: Int32
    private let path: String
    let name: String
    let identity: Identity

    /// - Parameter path: the path in the catalog. It must be below `root`, without `.` and `..`.
    init(path: String, root: URL) throws {
        let (folder, last) = try Self.openFolder(of: path, root: root)
        // O_NONBLOCK: a pipe at this path must not hold the engine.
        let file = openat(folder, last, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            let code = errno
            close(folder)
            throw Self.failure(code)
        }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(file)
            close(folder)
            throw Failure.notInLibrary
        }
        (self.folder, self.file, self.path, name, identity) = (folder, file, path, last, Identity(info))
    }

    /// The open folder of a file, and the name of the file in it. The caller closes the folder.
    private static func openFolder(of path: String, root: URL) throws -> (folder: Int32, name: String) {
        let base = root.path.hasSuffix("/") ? String(root.path.dropLast()) : root.path
        guard base.hasPrefix("/"), base.count > 1, path.hasPrefix(base + "/") else { throw Failure.notInLibrary }
        var names = path.dropFirst(base.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !names.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }), let last = names.popLast() else {
            throw Failure.notInLibrary
        }
        var folder = open(base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw failure(errno) }
        for name in names {
            let next = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            close(folder)
            guard next >= 0 else { throw failure(code) }
            folder = next
        }
        return (folder, last)
    }

    deinit {
        close(file)
        close(folder)
    }

    private static func failure(_ code: Int32) -> Failure {
        switch code {
        case ENOENT: .missing
        case ELOOP, ENOTDIR: .notInLibrary
        default: .system(code)
        }
    }

    // MARK: - Content

    /// The SHA-256 of the open file, read from the disk and not from memory. Throws `changed` when it was written to
    /// meanwhile, and `CancellationError` when the task was cancelled.
    func hash() throws -> String {
        _ = fcntl(file, F_NOCACHE, 1)
        let size = 8 << 20
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: Int(getpagesize()))
        defer { buffer.deallocate() }
        var hasher = SHA256Hasher()
        var offset: off_t = 0
        while true {
            try Task.checkCancellation()
            let n = pread(file, buffer.baseAddress!, size, offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw Failure.system(errno)
            }
            if n == 0 { break }
            hasher.update(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
            offset += off_t(n)
        }
        guard isUnchanged else { throw Failure.changed }
        return hasher.hex()
    }

    /// The path still leads to this file, and nobody wrote to it.
    var isUnchanged: Bool {
        var open = stat(), named = stat()
        return fstat(file, &open) == 0 && Identity(open) == identity
            && fstatat(folder, name, &named, AT_SYMLINK_NOFOLLOW) == 0 && Identity(named) == identity
    }

    /// The path still leads to this file, also when its times changed.
    var isInPlace: Bool {
        var named = stat()
        return fstatat(folder, name, &named, AT_SYMLINK_NOFOLLOW) == 0 && Identity(named).isSameFile(as: identity)
    }

    // MARK: - Removal

    /// Deletes this file and no other one. It first takes the file out of its name, so that a file that somebody puts there
    /// at this moment is never the one that goes: what comes out is compared with the open file, and goes back when it is
    /// another one.
    func remove(as leavingName: String, step: () throws -> Void = {}) throws {
        guard isUnchanged else { throw Failure.changed }
        guard renameatx_np(folder, name, folder, leavingName, UInt32(RENAME_EXCL)) == 0 else { throw Self.failure(errno) }
        var info = stat()
        guard fstatat(folder, leavingName, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
              Identity(info).isSameFile(as: identity)
        else {
            _ = renameatx_np(folder, leavingName, folder, name, UInt32(RENAME_EXCL))
            throw Failure.changed
        }
        try step()
        guard unlinkat(folder, leavingName, 0) == 0 else {
            let code = errno
            _ = renameatx_np(folder, leavingName, folder, name, UInt32(RENAME_EXCL))
            throw Self.failure(code)
        }
        _ = fsync(folder)
    }

    /// Hands this file and no other one to `take`, which moves it away (to the Trash). The file first goes into the folder
    /// `hidden` beside its place and keeps its name there: the Trash shows that name. What comes out of the place is compared
    /// with the open file as in `remove`. When it is another one, or when `take` throws, it gets its place again.
    func moveOut(through hidden: String, step: () throws -> Void = {}, take: (URL) throws -> Void) throws {
        guard isUnchanged else { throw Failure.changed }
        guard mkdirat(folder, hidden, 0o700) == 0 || errno == EEXIST else { throw Self.failure(errno) }
        // Only when it is empty.
        defer { _ = unlinkat(folder, hidden, AT_REMOVEDIR) }
        try step()
        let away = "\(hidden)/\(name)", place = URL(fileURLWithPath: path).deletingLastPathComponent()
        guard renameatx_np(folder, name, folder, away, UInt32(RENAME_EXCL)) == 0 else {
            // exFAT has no rename that replaces nothing. There, the last look comes right before the move.
            guard errno == ENOTSUP else { throw Self.failure(errno) }
            guard isUnchanged else { throw Failure.changed }
            return try take(place.appendingPathComponent(name))
        }
        do {
            var info = stat()
            guard fstatat(folder, away, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
                  Identity(info).isSameFile(as: identity)
            else { throw Failure.changed }
            try take(place.appendingPathComponent(away))
        } catch {
            _ = Self.giveName(name, to: away, in: folder)
            throw error
        }
        _ = fsync(folder)
    }

    enum Return: Equatable {
        /// No file has the leaving name.
        case nothing
        /// The file is at this path again.
        case back(String)
        /// The disk is away or refuses: the file can still have its leaving name.
        case notYet
    }

    /// Gives a file that a stop left under its leaving name its own name again. When another file took that name, it gets
    /// the next free one beside it. It replaces no file.
    static func putBack(path: String, root: URL, leavingName: String) -> Return {
        var info = stat()
        guard stat(root.path, &info) == 0 else { return .notYet }
        let folder: Int32, name: String
        do {
            (folder, name) = try openFolder(of: path, root: root)
        } catch {
            return error as? Failure == .missing ? .nothing : .notYet
        }
        defer { close(folder) }
        guard fstatat(folder, leavingName, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .nothing : .notYet }
        guard let free = giveName(name, to: leavingName, in: folder) else { return .notYet }
        return .back((path as NSString).deletingLastPathComponent + "/" + free)
    }

    /// Gives a hidden file this name, or the next free one. It replaces no file.
    private static func giveName(_ name: String, to hiddenName: String, in folder: Int32) -> String? {
        for index in 1...999 {
            let candidate = VerifiedCopier.collisionName(name, index: index)
            if renameatx_np(folder, hiddenName, folder, candidate, UInt32(RENAME_EXCL)) == 0 { return candidate }
            guard errno == EEXIST else { return nil }
        }
        return nil
    }
}
