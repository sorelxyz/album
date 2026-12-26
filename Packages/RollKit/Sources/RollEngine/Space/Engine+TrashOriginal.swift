import Foundation

/// Nothing is known about the file now.
private struct LibraryAway: LocalizedError {
    var errorDescription: String? { "The folder of the library is not there now." }
}

extension Engine {
    /// Moves the original of a purged photo to the Trash: exactly the file that was read and has the right content. Another
    /// file at its path stays there; that one is no part of the photo.
    ///
    /// On its last way the file is in a hidden folder beside its place. The purged photo keeps its path in the catalog until
    /// the file is in the Trash: after a stop in between, the next purge finds the file there and goes on.
    func trashOriginal(assetID: Int64, path: String, contentHash: String) async throws {
        let url = URL(fileURLWithPath: path), name = url.lastPathComponent
        // The user deleted this photo. So a link on the way to the folder is fine, unlike in a removal for space; the file
        // itself must be none.
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: folder.path) else { return try checkLibraryIsHere(for: url) }
        var place = folder.path + "/" + name
        let hidden = ".album-trash-\(assetID)"
        switch OriginalFile.putBack(path: place, root: folder, leavingName: "\(hidden)/\(name)") {
        case .nothing: break
        case .back(let path): place = path
        case .notYet: throw CocoaError(.fileWriteNoPermission)
        }
        // Only when it is empty.
        rmdir(folder.path + "/" + hidden)
        // A file that changed while it was read is looked at once more: with other content it stays.
        for isLastLook in [false, true] {
            do {
                let file = try OriginalFile(path: place, root: folder)
                guard try await LocalCopies.detached({ try file.hash() }) == contentHash else { return }
                if let hook = engineHooks.purgeReadFile { await hook() }
                return try file.moveOut(through: hidden, step: engineHooks.beforeTrash ?? {}) { try trash($0) }
            } catch OriginalFile.Failure.changed where !isLastLook {
                continue
            } catch OriginalFile.Failure.missing {
                return try checkLibraryIsHere(for: url)
            } catch OriginalFile.Failure.notInLibrary {
                // A link or a folder has the name.
                return
            }
        }
    }

    /// A file that is not at its path is gone only when its library is here. Throws when the disk with the library is away, or
    /// the one that a folder on the way is a link to.
    private func checkLibraryIsHere(for file: URL) throws {
        let files = FileManager.default, root = currentConfig.libraryRoot
        guard files.fileExists(atPath: root.path) else { throw LibraryAway() }
        var folder = file.deletingLastPathComponent()
        while folder.path.hasPrefix(root.path + "/"), !files.fileExists(atPath: folder.path) {
            if (try? files.destinationOfSymbolicLink(atPath: folder.path)) != nil { throw LibraryAway() }
            folder = folder.deletingLastPathComponent()
        }
    }
}
