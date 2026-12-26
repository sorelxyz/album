import Foundation
import os
import RollCore

/// The Finder folder (the read-only File Provider domain "Roll"): `YYYY/MM/<originalName>` of the library's
/// originals, photos and videos, never deleted ones. The month of an asset is the one of its remote key
/// (`RemoteLayout.folder`: the capture's own time zone when known). Files are identified by asset
/// (`YYYY/MM/#<assetID>`); the shown name is `FinderEntry.name`.
extension Engine: FinderSource {
    private static let finderLog = Logger(subsystem: "app.roll.Roll", category: "finder")

    /// The folders or files at `path`: "" (or "/") lists years, `YYYY` its months, `YYYY/MM` its originals.
    /// Two originals with the same name in a month (also when only the case differs) get " (2)", " (3)", … before
    /// the extension, in capture order; a name that is taken by a real file is skipped. Any other path lists nothing.
    public nonisolated func finderChildren(path: String) -> [FinderEntry] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        do {
            switch parts.count {
            case 0:
                return try finderFolders(in: nil)
            case 1:
                guard Self.finderYear(parts[0]) != nil else { return [] }
                return try finderFolders(in: parts[0])
            case 2:
                guard let year = Self.finderYear(parts[0]), let month = Self.finderMonth(parts[1]) else { return [] }
                return try finderFiles(year: year, month: month)
            default:
                return []
            }
        } catch {
            Self.finderLog.error("Finder listing of \(path, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    /// A number that changes when the tree changes: a SHA-256 of every library asset's id, name, capture date, time
    /// zone and size (the fields the tree shows), in id order. Deleted assets are not in it, so a delete or a restore
    /// changes it. Two different trees give the same number only by a 60-bit hash collision.
    public nonisolated func finderChangeToken() -> Int64 {
        do {
            var hasher = SHA256Hasher()
            for row in try catalog.finderAssets().sorted(by: { $0.id < $1.id }) {
                let line = "\(row.id)|\(row.originalName)|\(row.captureDate.timeIntervalSince1970)|"
                    + "\(row.timeZoneOffsetSeconds.map(String.init) ?? "-")|\(row.byteSize)\n"
                hasher.update(Data(line.utf8))
            }
            return Int64(hasher.hex().prefix(15), radix: 16) ?? 0
        } catch {
            Self.finderLog.error("Finder change token failed: \(String(describing: error), privacy: .public)")
            return 0
        }
    }

    /// The original of an asset in the library (downloaded first when it is not on this Mac). A deleted or
    /// unknown asset is refused: the Finder folder shows neither.
    public func finderOriginal(assetID: Int64) async throws -> URL {
        guard let asset = try catalog.asset(id: assetID), asset.deletedAt == nil else {
            throw FinderError.notInLibrary
        }
        return try await originalURL(assetID: assetID)
    }

    /// A delete in Finder: the asset goes to Recently Deleted, as a delete in the app. A deleted or unknown asset is
    /// refused (Finder shows neither).
    public func finderDelete(assetID: Int64) async throws {
        guard let asset = try catalog.asset(id: assetID), asset.deletedAt == nil else {
            throw FinderError.notInLibrary
        }
        try await deleteAssets(ids: [assetID])
    }

    // MARK: - Tree

    /// Years (`parent` nil) or the months of a year, each with the newest capture date inside.
    private nonisolated func finderFolders(in year: String?) throws -> [FinderEntry] {
        let range = try year.map { try Self.utcRange(year: Int($0)!, month: nil) }
        var newest: [String: Date] = [:]
        for row in try catalog.finderAssets(capturedIn: range) {
            let folder = RemoteLayout.folder(captureDate: row.captureDate, timeZoneOffsetSeconds: row.timeZoneOffsetSeconds)
            let key: String
            if let year {
                guard folder.hasPrefix(year + "/") else { continue }
                key = folder
            } else {
                key = String(folder.prefix(4))
            }
            newest[key] = max(newest[key] ?? row.captureDate, row.captureDate)
        }
        return newest.keys.sorted().map { key in
            FinderEntry(
                path: key, name: String(key.split(separator: "/").last ?? Substring(key)), isFolder: true, size: 0,
                modified: newest[key]!, assetID: 0)
        }
    }

    private nonisolated func finderFiles(year: Int, month: Int) throws -> [FinderEntry] {
        let folder = String(format: "%04d/%02d", year, month)
        let rows = try catalog.finderAssets(capturedIn: try Self.utcRange(year: year, month: month)).filter {
            RemoteLayout.folder(captureDate: $0.captureDate, timeZoneOffsetSeconds: $0.timeZoneOffsetSeconds) == folder
        }
        let names = Self.uniqueNames(rows.map { Self.finderSafeName($0.originalName) })
        return zip(rows, names).map { row, name in
            FinderEntry(
                path: Self.finderFilePath(folder: folder, assetID: row.id), name: name, isFolder: false, size: row.byteSize,
                modified: row.captureDate,
                assetID: row.id)
        }
    }

    /// The identifier of a file: `YYYY/MM/#<assetID>` (never its name, which can change).
    static func finderFilePath(folder: String, assetID: Int64) -> String {
        "\(folder)/#\(assetID)"
    }

    /// Unique names (case-insensitive) for `names` in order: a name keeps its own text when nobody before it took it
    /// and it is not taken by any other real name; else it gets the first free " (n)", n ≥ 2, before its extension.
    static func uniqueNames(_ names: [String]) -> [String] {
        var taken = Set<String>()
        var result = [String?](repeating: nil, count: names.count)
        for (index, name) in names.enumerated() where taken.insert(name.lowercased()).inserted {
            result[index] = name
        }
        for (index, name) in names.enumerated() where result[index] == nil {
            let ns = name as NSString
            let ext = ns.pathExtension
            let stem = ext.isEmpty ? name : ns.deletingPathExtension
            var n = 2
            while true {
                let candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
                if taken.insert(candidate.lowercased()).inserted {
                    result[index] = candidate
                    break
                }
                n += 1
            }
        }
        return result.map { $0! }
    }

    /// A name Finder can show: no "/" and never empty.
    static func finderSafeName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "_")
        return cleaned.trimmingCharacters(in: .whitespaces).isEmpty ? "Untitled" : cleaned
    }

    static func finderYear(_ text: String) -> Int? {
        guard text.count == 4, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(text)
    }

    static func finderMonth(_ text: String) -> Int? {
        guard text.count == 2, text.allSatisfy({ $0.isASCII && $0.isNumber }), let month = Int(text),
              (1...12).contains(month)
        else { return nil }
        return month
    }

    /// The UTC dates that can fall in a year or month in some time zone (a day of margin on each side).
    static func utcRange(year: Int, month: Int?) throws -> Range<Date> {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = DateComponents(year: year, month: month ?? 1, day: 1)
        guard let first = calendar.date(from: start),
              let end = calendar.date(byAdding: month == nil ? .year : .month, value: 1, to: first)
        else { throw FinderError.notInLibrary }
        return first.addingTimeInterval(-86_400)..<end.addingTimeInterval(86_400)
    }
}

/// Why the Finder service refused to open a file.
public enum FinderError: Error, LocalizedError, Equatable {
    /// The asset is unknown or in Recently Deleted.
    case notInLibrary

    public var errorDescription: String? {
        switch self {
        case .notInLibrary: "This file is no longer in the library."
        }
    }
}
