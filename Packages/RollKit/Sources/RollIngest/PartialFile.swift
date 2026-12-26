import Darwin
import Foundation

/// A file that is made under a temporary name on the volume of its final place, and gets the final name only when it is
/// whole and on the disk.
struct PartialFile {
    let url: URL
    private let final: URL
    /// A folder for this file alone.
    private let ownFolder: URL?

    /// Makes the folder of `final` when it is not there yet; the file itself is the caller's to write.
    ///
    /// Normally the file is next to `final`, with a name that the clean-up at the start of the app knows
    /// (`VerifiedCopier.isTemporaryName`). `inOwnFolder`: for a writer that puts files of its own beside it; they go
    /// away with the folder, which macOS clears after a crash.
    init(for final: URL, inOwnFolder: Bool = false) throws {
        let folder = final.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        self.final = final
        ownFolder = inOwnFolder
            ? try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
            : nil
        url = (ownFolder ?? folder).appendingPathComponent(
            VerifiedCopier.temporaryName(for: final.lastPathComponent), isDirectory: false)
    }

    /// Waits until the bytes are on the disk.
    func flush() throws {
        let file = open(url.path, O_RDONLY | O_CLOEXEC)
        guard file >= 0 else { throw Self.lastError() }
        defer { close(file) }
        try VerifiedCopier.fullSync(file)
    }

    /// Gives the file its final name. An older file there is replaced in one step.
    func publish() throws {
        guard rename(url.path, final.path) == 0 else { throw Self.lastError() }
        if let ownFolder { try? FileManager.default.removeItem(at: ownFolder) }
        try VerifiedCopier.syncDirectory(final.deletingLastPathComponent())
    }

    /// After an error or a cancel.
    func remove() {
        unlink(url.path)
        if let ownFolder { try? FileManager.default.removeItem(at: ownFolder) }
    }

    private static func lastError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
