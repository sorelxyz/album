import Foundation
import RollCore
import RollCrypto

/// Opens the catalog copies of a backup, the latest name first, and finds the newest one.
///
/// A name is a time on the clock of one Mac. Which copy is the newer one is said by the library information under which it
/// was made, and only then by its name.
struct CatalogSearch: Sendable {
    /// A catalog copy that was opened.
    struct Opened: Sendable {
        var name: String
        var file: URL
        var catalog: Catalog
        /// The number and the random part of the library information that it was made under.
        var turn: (number: Int, suffix: String)?
    }

    /// How far the clocks of two Macs can be apart.
    static let clockTolerance: TimeInterval = 24 * 3600

    let reader: BackupReader
    /// Where the opened copies go.
    let folder: URL
    let keys: UnlockedKeys
    let list: ObjectList
    private(set) var opened: [Opened] = []
    /// Copies that do not open, and copies of a Mac that had the keys but no library.
    private(set) var damaged: [String] = []
    private(set) var empty: [String] = []
    /// The names that were not looked at yet, the latest first.
    private(set) var rest: ArraySlice<String>
    private var isFound = false

    init(reader: BackupReader, folder: URL, keys: UnlockedKeys, list: ObjectList) {
        self.reader = reader
        self.folder = folder
        self.keys = keys
        self.list = list
        rest = list.stored.keys.filter { RemoteKeys.snapshotDate($0) != nil }.sorted(by: >)[...]
    }

    func close() {
        for copy in opened { try? copy.catalog.close() }
    }

    /// The newest copy of the Mac that is active now. When it made none, the search ends a day before it became active: no
    /// clock is so wrong, and the backup can have hundreds of older copies.
    mutating func findNewest() async throws -> Opened? {
        let end = keys.information?.date.addingTimeInterval(-Self.clockTolerance)
        while !isFound, let name = rest.first {
            if !opened.isEmpty, let end, let date = RemoteKeys.snapshotDate(name), date < end { break }
            rest.removeFirst()
            try await open(name)
        }
        isFound = true
        return opened.max { a, b in Self.isNewer((b.name, b.turn), than: (a.name, a.turn)) }
    }

    mutating func open(_ name: String) async throws {
        // A name of its own: SQLite reads the `-wal` file that a catalog with the same name left.
        let file = folder.appendingPathComponent("copy-\(UUID().uuidString).sqlite")
        do {
            try await reader.catalogCopy(name, holders: list.holders(of: name), to: file, daily: keys.daily)
            let catalog = try Catalog.openCopy(path: file)
            guard try catalog.hasAssets() else {
                empty.append(name)
                return try catalog.close()
            }
            let turn = Self.turn(of: try catalog.libraryRow(), keys: keys)
            opened.append(Opened(name: name, file: file, catalog: catalog, turn: turn))
            let current = keys.information.map { (number: $0.number, suffix: $0.suffix) }
            if !LibraryInformation.counts(current, beforeOptional: turn) { isFound = true }
        } catch CatalogCopyError.newerVersion {
            if !isFound { throw EngineError.newerAlbumNeeded }
        } catch CatalogCopyError.damaged {
            damaged.append(name)
        }
    }

    static func isNewer(
        _ a: (name: String, turn: (number: Int, suffix: String)?), than b: (name: String, turn: (number: Int, suffix: String)?)
    ) -> Bool {
        LibraryInformation.counts(a.turn, beforeOptional: b.turn)
            || (!LibraryInformation.counts(b.turn, beforeOptional: a.turn) && a.name > b.name)
    }

    /// The library information under which a copy was made. The clocks of two Macs do not say which copy is the newer one,
    /// and a Mac can upload a copy in the moment in which another one becomes the active Mac.
    static func turn(of row: LibraryRow?, keys: UnlockedKeys) -> (number: Int, suffix: String)? {
        guard let row else { return nil }
        if let name = row.informationName, let turn = LibraryInformation.parse(name: name) { return turn }
        // Made before this Mac had seen its first library information in a cloud.
        let own = keys.allInformation.filter { $0.activeMac.id == row.macID }.map { (number: $0.number, suffix: $0.suffix) }
        return own.max { LibraryInformation.counts($0, before: $1) }
    }
}
