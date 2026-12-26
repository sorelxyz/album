import FileProvider
import RollXPCShared
import UniformTypeIdentifiers

/// One folder or original of the Finder folder, or its root. The identifier is the entry's path (`YYYY`, `YYYY/MM`,
/// `YYYY/MM/#<assetID>`), so a file keeps its identity when its shown name changes; every item is read-only.
final class FileProviderItem: NSObject, NSFileProviderItem, Sendable {
    /// Nil for the root.
    let entry: FinderEntry?

    init(entry: FinderEntry?) {
        self.entry = entry
    }

    static let root = FileProviderItem(entry: nil)

    var isFolder: Bool { entry?.isFolder ?? true }

    var itemIdentifier: NSFileProviderItemIdentifier {
        entry.map { NSFileProviderItemIdentifier($0.path) } ?? .rootContainer
    }

    var parentItemIdentifier: NSFileProviderItemIdentifier {
        guard let entry else { return .rootContainer }
        return Self.parent(ofPath: entry.path)
    }

    var filename: String { entry?.name ?? "Album" }

    var contentType: UTType {
        guard let entry, !entry.isFolder else { return .folder }
        let ext = (entry.name as NSString).pathExtension
        return ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data)
    }

    /// Folders: read and list only. Originals: read, and delete (Roll moves the original to Recently Deleted).
    /// No writing, renaming, moving or adding; folders cannot be deleted.
    var capabilities: NSFileProviderItemCapabilities {
        isFolder ? [.allowsReading, .allowsContentEnumerating] : [.allowsReading, .allowsDeleting]
    }

    /// A month folder is writable on disk so that an original in it can be deleted; the capabilities and the
    /// extension still refuse every new file, rename and move.
    var fileSystemFlags: NSFileProviderFileSystemFlags {
        guard isFolder else { return [.userReadable] }
        return isMonthFolder ? [.userReadable, .userWritable, .userExecutable] : [.userReadable, .userExecutable]
    }

    /// `YYYY/MM`: the folder that holds originals.
    private var isMonthFolder: Bool {
        guard let entry, entry.isFolder else { return false }
        return entry.path.split(separator: "/").count == 2
    }

    var documentSize: NSNumber? {
        guard let entry, !entry.isFolder else { return nil }
        return NSNumber(value: entry.size)
    }

    var contentModificationDate: Date? { entry?.modified }
    var creationDate: Date? { entry?.modified }

    /// An original never changes; the asset behind a name can (when an earlier twin is deleted).
    var itemVersion: NSFileProviderItemVersion {
        let content = entry.map { "\($0.assetID):\($0.size)" } ?? "root"
        let metadata = entry.map { "\($0.assetID):\($0.name):\($0.modified.timeIntervalSince1970)" } ?? "root"
        return NSFileProviderItemVersion(contentVersion: Data(content.utf8), metadataVersion: Data(metadata.utf8))
    }

    /// The parent of a path: `YYYY/MM` for `YYYY/MM/<name>`, the root for `YYYY`.
    static func parent(ofPath path: String) -> NSFileProviderItemIdentifier {
        guard let slash = path.lastIndex(of: "/") else { return .rootContainer }
        return NSFileProviderItemIdentifier(String(path[..<slash]))
    }

    /// The asset of a file identifier (`YYYY/MM/#<assetID>`); nil for folders and the root.
    static func assetID(of identifier: NSFileProviderItemIdentifier) -> Int64? {
        guard let marker = identifier.rawValue.range(of: "/#", options: .backwards) else { return nil }
        return Int64(identifier.rawValue[marker.upperBound...])
    }

    /// The folder path an identifier lists: "" for the root.
    static func path(of identifier: NSFileProviderItemIdentifier) -> String {
        identifier == .rootContainer ? "" : identifier.rawValue
    }
}
