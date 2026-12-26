import Foundation
import RollCore

/// `restored/` holds originals that an earlier version brought back from the cloud, so that the app could show or copy
/// them. Now they come back into the library folder. What is left here goes when it was not used for a day.
///
/// The rule is narrow on purpose. A file goes only when it is in `restored/<remote id>` of an asset in the catalog, a
/// cloud copy of that asset is verified, and its bytes are that original. Everything else stays: a file somebody
/// else put there, a changed file, a folder with an unknown name, and whatever a link points to.
extension CacheManager {
    static let restoredKeepTime: TimeInterval = 86_400

    /// Nil for a name that is no id: the folder of `..` is the app folder with the catalog.
    static func restoredFolder(_ remoteID: String, in root: URL) -> URL? {
        RemoteID.isValid(remoteID) ? root.appendingPathComponent(remoteID, isDirectory: true) : nil
    }

    func restoredFolder(_ remoteID: String) -> URL? { Self.restoredFolder(remoteID, in: restoredRoot) }

    /// The last use is the folder's modification date, so it also holds after a restart.
    func markRestoredUse(_ remoteID: String) {
        guard let folder = restoredFolder(remoteID) else { return }
        try? FileManager.default.setAttributes([.modificationDate: clock()], ofItemAtPath: folder.path)
    }

    /// Returns the number of files removed.
    @discardableResult
    func removeUnusedRestoredCopies(now: Date? = nil) throws -> Int {
        let cutoff = (now ?? clock()).addingTimeInterval(-Self.restoredKeepTime)
        let files = FileManager.default
        guard Self.isRealFolder(restoredRoot) else { return 0 }
        var removed = 0
        for name in (try? files.contentsOfDirectory(atPath: restoredRoot.path)) ?? [] {
            guard let folder = restoredFolder(name), Self.isUnused(folder, since: cutoff),
                  let asset = try catalog.asset(remoteID: name), let id = asset.id,
                  try catalog.jobs(assetID: id).contains(where: { $0.role == .original && $0.status == .verified })
            else { continue }
            let copies = ((try? files.contentsOfDirectory(atPath: folder.path)) ?? [])
                .map { folder.appendingPathComponent($0, isDirectory: false) }
                .filter { url in
                    guard url.path != asset.localPath, Self.isRegularFile(url),
                          let (hash, size) = try? sha256Uncached(of: url)
                    else { return false }
                    return hash == asset.contentHash && size == asset.byteSize
                }
            // The hash of a long video takes a while: it can be in use again by now.
            guard Self.isUnused(folder, since: cutoff) else { continue }
            for url in copies where (try? files.removeItem(at: url)) != nil { removed += 1 }
            // `rmdir` fails when anything is left inside.
            rmdir(folder.path)
        }
        return removed
    }

    private static func isUnused(_ folder: URL, since cutoff: Date) -> Bool {
        guard isRealFolder(folder),
              let used = try? FileManager.default.attributesOfItem(atPath: folder.path)[.modificationDate] as? Date
        else { return false }
        return used < cutoff
    }

    /// `attributesOfItem` does not follow a link, so a link is neither.
    private static func isRealFolder(_ url: URL) -> Bool { type(of: url) == .typeDirectory }
    private static func isRegularFile(_ url: URL) -> Bool { type(of: url) == .typeRegular }

    private static func type(of url: URL) -> FileAttributeType? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    }
}
