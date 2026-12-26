import Foundation

/// Names that come from a catalog or from a cloud (an id, a content hash) and become one part of a path. Such a name can be
/// anything, also `..`, and files are removed by it.
public enum PathPart {
    /// False for every name that leads out of its folder, or to the folder itself.
    public static func isSafe(_ name: String) -> Bool {
        !["", ".", ".."].contains(name) && !name.unicodeScalars.contains { $0 == "/" || $0 == "\0" } && name.utf8.count < 256
    }

    /// `name` when it is safe, else a name that Album gives to no file.
    public static func safe(_ name: String) -> String { isSafe(name) ? name : "no-name" }
}

extension URL {
    /// True when `file` is inside this folder, and is not the folder itself. It reads no link.
    public func isFolder(of file: URL) -> Bool {
        let folder = standardizedFileURL.pathComponents, parts = file.standardizedFileURL.pathComponents
        return parts.count > folder.count && parts.starts(with: folder)
    }
}
