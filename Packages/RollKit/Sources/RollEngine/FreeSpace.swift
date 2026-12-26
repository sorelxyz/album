import Foundation

/// What is free on a disk. Every decision about space on this Mac asks here, each time again.
enum FreeSpace {
    /// The free bytes on the disk of `folder` at this moment. Nil when nobody can say it.
    ///
    /// A `URL` value keeps the first answer that it got, so each reading makes its own. macOS also has a larger number, with the space
    /// that it would first have to free for an important file: the smaller of the two counts.
    static func bytes(at folder: URL) -> Int64? {
        var info = statfs()
        let available = statfs(folder.path, &info) == 0 ? Int64(clamping: info.f_bavail) * Int64(info.f_bsize) : nil
        let important = (try? URL(fileURLWithPath: folder.path, isDirectory: true)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        // Zero: this kind of disk does not have the number.
        guard let important, important > 0 else { return available }
        return min(available ?? important, important)
    }

    /// What would be free again without the files in `folder`. Zero when it is not there. A file that shares its bytes with another
    /// one frees nothing.
    static func taken(by folder: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .mayShareFileContentKey]
        let files = FileManager.default.enumerator(
            at: URL(fileURLWithPath: folder.path, isDirectory: true), includingPropertiesForKeys: Array(keys))
        var bytes: Int64 = 0
        while let file = files?.nextObject() as? URL {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true, values.mayShareFileContent != true
            else { continue }
            bytes += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return bytes
    }
}
