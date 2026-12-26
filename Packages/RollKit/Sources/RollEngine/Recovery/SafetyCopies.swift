import Foundation
import RollCore

/// Full copies of the catalog next to it, `catalog-before-<what>.sqlite`: made before a migration changes the catalog, and
/// before "Use this Mac again" replaces it. Three stay: the first one before the newest migration, and the last ones.
enum SafetyCopies {
    static let prefix = "catalog-before-"
    static let kept = 3

    /// Writes the copy completely (flushed to the disk, then renamed) before it returns. Throws when that fails: the
    /// caller must not go on then.
    @discardableResult
    static func write(_ catalog: Catalog, in folder: URL, before what: String) throws -> URL {
        let partial = folder.appendingPathComponent("\(prefix)\(what).sqlite.partial", isDirectory: false)
        try? FileManager.default.removeItem(at: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        try catalog.snapshot(to: partial)
        try sync(partial, flag: O_RDWR)
        // An earlier copy with this name (a start that was cut off) stays as it is.
        var number = 1
        while true {
            let name = number == 1 ? "\(prefix)\(what).sqlite" : "\(prefix)\(what)-\(number).sqlite"
            let file = folder.appendingPathComponent(name, isDirectory: false)
            if renamex_np(partial.path, file.path, UInt32(RENAME_EXCL)) == 0 {
                try? sync(folder, flag: O_RDONLY)
                removeOld(in: folder, except: file)
                return file
            }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            number += 1
        }
    }

    /// Only after a new copy is complete. The first copy before the newest migration is the catalog before the update. A migration
    /// that fails makes one more copy at each start, and these must not push it out.
    private static func removeOld(in folder: URL, except new: URL) {
        let first = "\(prefix)\(Catalog.schemaVersion).sqlite"
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "sqlite" && $0.lastPathComponent != new.lastPathComponent }
            .map { ($0, (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) }
            .sorted { ($0.0.lastPathComponent == first ? .distantFuture : $0.1) > ($1.0.lastPathComponent == first ? .distantFuture : $1.1) }
        for (file, _) in files.dropFirst(kept - 1) { try? FileManager.default.removeItem(at: file) }
    }

    private static func sync(_ url: URL, flag: Int32) throws {
        let fd = open(url.path, flag | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
