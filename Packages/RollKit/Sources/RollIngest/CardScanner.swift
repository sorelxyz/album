import Foundation
import RollCore

/// One media file on a camera card. An RW2+JPG pair is two files.
public struct CardMediaFile: Sendable, Hashable {
    /// Path from the volume root, e.g. `DCIM/100_PANA/P1000001.RW2`.
    public var relativePath: String
    public var url: URL
    public var byteSize: Int64
    public var kind: MediaKind
    /// Approximate capture date for ordering (photos: EXIF in the Mac's time zone; videos: file
    /// modification date). `MetadataReader` gives the exact value.
    public var captureDate: Date?
    /// A cheap identity read without hashing:
    /// `"<serial>|<isoDateOriginal>|<subsec>|<byteSize>|<fileName>"`.
    public var quickKey: String
    /// False when the camera wrote no serial number for this file. Two such cameras can give two photos the same
    /// `quickKey`: a match then says nothing until the content is compared too.
    public var hasSerial: Bool
    /// The modification date when the card was scanned. With the path and the size it says that a file is still the same.
    public var modifiedAt: Date?

    public init(
        relativePath: String, url: URL, byteSize: Int64, kind: MediaKind, captureDate: Date?, quickKey: String,
        hasSerial: Bool = true, modifiedAt: Date? = nil
    ) {
        self.relativePath = relativePath
        self.url = url
        self.byteSize = byteSize
        self.kind = kind
        self.captureDate = captureDate
        self.quickKey = quickKey
        self.hasSerial = hasSerial
        self.modifiedAt = modifiedAt
    }

    /// True while the file on the card has the size and the date of the scan. Without a date nobody knows.
    public var isUnchanged: Bool {
        // A new URL: this one can still have the values of the scan.
        let now = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return modifiedAt != nil && now?.contentModificationDate == modifiedAt && now?.fileSize.map(Int64.init) == byteSize
    }

    /// True when the file is on the card itself: neither it nor a folder above it is a link to another place.
    public var isOnCard: Bool {
        var place = url
        for _ in relativePath.split(separator: "/") {
            if Self.isLink(place) != false { return false }
            place.deleteLastPathComponent()
        }
        return true
    }

    /// True when the file itself is a link.
    public var isLink: Bool { Self.isLink(url) == true }

    /// Nil when nothing is there.
    private static func isLink(_ url: URL) -> Bool? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT == S_IFLNK : nil
    }

    static func quickKey(serial: String?, isoDateOriginal: String?, subsec: String?, byteSize: Int64, fileName: String) -> String {
        "\(serial ?? "")|\(isoDateOriginal ?? "")|\(subsec ?? "")|\(byteSize)|\(fileName)"
    }

    /// True for a number that can tell two cameras apart. Some cameras write only zeros.
    static func isIdentity(serial: String?) -> Bool {
        serial?.contains { $0.isLetter || ($0.isNumber && $0 != "0") } ?? false
    }
}

/// Lists the media files on a camera card. Reads only file headers, never whole files.
public enum CardScanner {
    /// The card's media files, sorted by capture date (files without one last), then file name.
    public static func scan(_ card: CameraCard) throws -> [CardMediaFile] {
        let root = card.volume.url.standardizedFileURL
        var files: [CardMediaFile] = []
        for url in try DCFLayout.readMediaFiles(onVolume: root) {
            let name = url.lastPathComponent
            guard let kind = MediaTypes.kind(ofFileName: name) else { continue }
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let byteSize = Int64(values.fileSize ?? 0)

            var serial = card.cameraSerial
            var ownSerial = kind == .video ? serial : nil
            var isoDate: String?
            var subsec: String?
            var captureDate: Date?
            switch kind {
            case .photo:
                if let header = ImageHeader(url: url) {
                    serial = header.serial ?? serial
                    ownSerial = header.serial
                    isoDate = header.isoDateOriginal
                    subsec = header.subsecTimeOriginal
                    captureDate = header.captureDate(offsetSeconds: header.offsetTimeOriginal.flatMap(MetadataReader.parseOffset))
                }
            case .video:
                // No cheap synchronous capture date for videos; the card's FAT/exFAT
                // modification time is stable across mounts in the same time zone.
                if let modified = values.contentModificationDate {
                    captureDate = modified
                    isoDate = modified.formatted(.iso8601)
                }
            }
            files.append(CardMediaFile(
                relativePath: relativePath(url, root: root),
                url: url,
                byteSize: byteSize,
                kind: kind,
                captureDate: captureDate ?? values.contentModificationDate,
                quickKey: CardMediaFile.quickKey(serial: serial, isoDateOriginal: isoDate, subsec: subsec,
                                                 byteSize: byteSize, fileName: name),
                hasSerial: CardMediaFile.isIdentity(serial: ownSerial),
                modifiedAt: values.contentModificationDate
            ))
        }
        return files.sorted { lhs, rhs in
            switch (lhs.captureDate, rhs.captureDate) {
            case let (l?, r?) where l != r: return l < r
            case (nil, _?): return false
            case (_?, nil): return true
            default:
                let l = lhs.url.lastPathComponent, r = rhs.url.lastPathComponent
                return l != r ? l < r : lhs.relativePath < rhs.relativePath
            }
        }
    }

    // MARK: - Other files

    /// Folders at the card's root that the system or the camera writes for itself, never read: Spotlight,
    /// the Finder trash, the file system event log, temporary items, the Windows index, and `MISC` (the
    /// camera's DPOF print orders and index files).
    public static let ignoredRootFolders: Set<String> = [
        ".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems", ".DocumentRevisions-V100",
        "System Volume Information", "MISC",
    ]

    /// Files at the card's root that macOS writes for itself.
    public static let ignoredRootFiles: Set<String> = [
        ".metadata_never_index", ".metadata_never_index_unless_rootfs", ".metadata_direct_scope_only",
        ".VolumeIcon.icns", ".apdisk", ".com.apple.timemachine.donotpresent",
    ]

    /// Index files and small pictures of videos that cameras write for themselves (Canon, Nikon, Sony), as paths from
    /// the card's root.
    static let ignoredCameraPaths: Set<String> = [
        "DCIM/CANONMSC", "DCIM/EOSMISC", "NIKON001.DSC", "AVF_INFO", "PRIVATE/SONY", "PRIVATE/M4ROOT/THMBNL",
        "PRIVATE/M4ROOT/MEDIAPRO.XML", "PRIVATE/M4ROOT/STATUS.BIN",
    ]

    /// True for Finder files anywhere on the card: `.DS_Store`, `.localized` and AppleDouble `._*` files.
    static func isFinderFile(_ name: String) -> Bool {
        name == ".DS_Store" || name == ".localized" || name.hasPrefix("._")
    }

    /// Every file on the card that `scan` does not list, as paths from the volume root, sorted: files
    /// with other names or in other folders (for example `PRIVATE/AVCHD`), which Roll does not import.
    /// The system files above are left out. Throws when a folder cannot be read, so the count is never
    /// too low.
    public static func otherFiles(_ card: CameraCard) throws -> [String] {
        let root = card.volume.url.standardizedFileURL
        let media = Set(try DCFLayout.readMediaFiles(onVolume: root).map { relativePath($0, root: root) })
        var result: [String] = []
        try walk(root, relative: "", media: media, into: &result)
        return result.sorted()
    }

    private static func walk(_ folder: URL, relative: String, media: Set<String>, into result: inout [String]) throws {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        let entries = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [])
        for entry in entries {
            let name = entry.lastPathComponent
            let path = relative.isEmpty ? name : relative + "/" + name
            if isFinderFile(name) { continue }
            if ignoredCameraPaths.contains(path) { continue }
            if relative.isEmpty, ignoredRootFolders.contains(name) || ignoredRootFiles.contains(name) { continue }
            let values = try entry.resourceValues(forKeys: Set(keys))
            if values.isDirectory == true, values.isSymbolicLink != true {
                try walk(entry, relative: path, media: media, into: &result)
            } else if !media.contains(path) {
                result.append(path)
            }
        }
    }

    private static func relativePath(_ url: URL, root: URL) -> String {
        let full = url.standardizedFileURL.path
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return full.hasPrefix(base) ? String(full.dropFirst(base.count)) : url.lastPathComponent
    }
}
