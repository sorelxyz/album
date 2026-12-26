import Darwin
import Foundation
import RollCore

/// Files and folders the user drags onto the Roll window: the photos and videos Roll imports in them, how many
/// other files there are, and how many items Roll cannot read. Reads only file headers, never whole files.
///
/// Dropped files are not filtered by camera model (the user chose them in Finder). Hidden files (`.DS_Store`,
/// AppleDouble `._*` files) and the contents of packages (a Photos library, an app) are left out and not counted.
/// A symbolic link to a file imports its target; a link to a folder is not followed and counts as unsupported, like
/// a broken link or any other item that is not a regular file. In helper mode RollHelper reads the paths, and macOS
/// privacy settings (Desktop, Documents, Downloads, network volumes) may refuse it: such items count as unreadable.
public enum DroppedFiles {
    /// The kind of a file Roll imports, by its extension (any case); nil for any other file.
    public static func kind(ofFileName name: String) -> MediaKind? { MediaTypes.kind(ofFileName: name) }

    /// What a drop holds.
    public struct Found: Sendable, Hashable {
        /// The photos and videos, each once, in the order they were found.
        public var files: [CardMediaFile]
        /// Other files: other types, links to folders, broken links.
        public var unsupported: Int
        /// Folders and files that Roll cannot read (no permission).
        public var unreadable: Int
    }

    /// The photos and videos in `urls` (files, and folders searched to any depth), each once; the number of other
    /// files and of items Roll cannot read. An item that does not exist is left out. For dropped files,
    /// `CardMediaFile.relativePath` is the full path and `quickKey` is empty: they are not on a camera card.
    public static func collect(_ urls: [URL]) -> Found {
        var found = Found(files: [], unsupported: 0, unreadable: 0)
        var seen = Set<String>()
        walk(urls) { entry in
            switch entry {
            case .file(let url, let kind):
                guard seen.insert(url.path).inserted else { return }
                if let file = describe(url, kind: kind) {
                    found.files.append(file)
                } else {
                    found.unreadable += 1
                }
            case .unsupported(let path):
                if seen.insert(path).inserted { found.unsupported += 1 }
            case .unreadable:
                found.unreadable += 1
            }
        }
        return found
    }

    /// The number of photos and videos in `urls`, by name only (no file is opened): fast, to ask before a large
    /// import.
    public static func count(_ urls: [URL]) -> Int {
        var seen = Set<String>()
        walk(urls) { entry in
            if case .file(let url, _) = entry { seen.insert(url.path) }
        }
        return seen.count
    }

    // MARK: - Walking

    private enum Entry {
        /// A supported file, at its resolved path.
        case file(URL, MediaKind)
        case unsupported(String)
        case unreadable
    }

    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isPackageKey, .isSymbolicLinkKey,
    ]

    private static func walk(_ urls: [URL], _ visit: (Entry) -> Void) {
        for url in urls {
            guard exists(url) else { continue }
            guard let values = try? url.resourceValues(forKeys: keys) else {
                visit(.unreadable)
                continue
            }
            if values.isSymbolicLink != true, values.isDirectory == true, values.isPackage != true {
                walkFolder(url, visit)
            } else {
                visitItem(url, values: values, visit)
            }
        }
    }

    private static func walkFolder(_ folder: URL, _ visit: (Entry) -> Void) {
        // The error handler runs for each folder that cannot be listed (the folder itself included); the walk goes on.
        let failures = Counter()
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in
                failures.value += 1
                return true
            })
        else {
            visit(.unreadable)
            return
        }
        var children: [(URL, URLResourceValues)] = []
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(forKeys: keys) else {
                visit(.unreadable)
                continue
            }
            // Folders are walked by the enumerator; links to folders are not followed (it does not follow them).
            if values.isDirectory == true, values.isSymbolicLink != true, values.isPackage != true { continue }
            children.append((child, values))
        }
        for _ in 0..<failures.value { visit(.unreadable) }
        // Folders list in no fixed order: sort by path so an import runs in a stable order.
        children.sort { $0.0.path.localizedStandardCompare($1.0.path) == .orderedAscending }
        for (child, values) in children { visitItem(child, values: values, visit) }
    }

    /// A file, a package or a link: a supported regular file (a link resolved to its target), or unsupported.
    private static func visitItem(_ url: URL, values: URLResourceValues, _ visit: (Entry) -> Void) {
        var target = url
        var isRegularFile = values.isRegularFile == true && values.isSymbolicLink != true
        if values.isSymbolicLink == true {
            target = url.resolvingSymlinksInPath()
            let resolved = try? target.resourceValues(forKeys: keys)
            isRegularFile = resolved?.isRegularFile == true && resolved?.isSymbolicLink != true
        }
        guard !url.lastPathComponent.hasPrefix(".") else { return }
        guard isRegularFile, let kind = kind(ofFileName: target.lastPathComponent) else {
            visit(.unsupported(url.standardizedFileURL.path))
            return
        }
        visit(.file(target.standardizedFileURL.resolvingSymlinksInPath(), kind))
    }

    /// Counts the folders the enumerator could not list (it calls back on the walking thread).
    private final class Counter {
        var value = 0
    }

    /// True when something is at the path (a broken link too).
    private static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// The file as an import item, with its size and approximate capture date (photos: EXIF; videos: the file's
    /// modification date, as on a card); nil when it cannot be opened. `MetadataReader` reads the exact date during
    /// the import.
    private static func describe(_ url: URL, kind: MediaKind) -> CardMediaFile? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        close(fd)
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return nil
        }
        var captureDate: Date?
        if kind == .photo, let header = ImageHeader(url: url) {
            captureDate = header.captureDate(offsetSeconds: header.offsetTimeOriginal.flatMap(MetadataReader.parseOffset))
        }
        return CardMediaFile(
            relativePath: url.path, url: url, byteSize: Int64(values.fileSize ?? 0), kind: kind,
            captureDate: captureDate ?? values.contentModificationDate, quickKey: "")
    }
}
