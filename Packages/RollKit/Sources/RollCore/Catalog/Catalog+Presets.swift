import Foundation
import GRDB

// MARK: - Presets

/// The user's own and imported presets. Those of Album are code (`AlbumPresets`), and an edit has a copy of the preset that it
/// uses, so no photo needs a row here.
extension Catalog {
    /// The user's own first, then the imported groups, the newest group first; by name in each. A preset that cannot be read is
    /// left out.
    public func presets() throws -> [Preset] {
        let rows = try database.read { db in try Row.fetchAll(db, sql: "SELECT * FROM preset") }
        let presets = rows.compactMap { row -> Preset? in
            let decoder = JSONDecoder()
            let content: String = row["content"], missing: String = row["missing"]
            guard let id = UUID(uuidString: row["id"]),
                  let values = try? decoder.decode(PresetValues.self, from: Data(content.utf8)),
                  let words = try? decoder.decode([String].self, from: Data(missing.utf8))
            else { return nil }
            return Preset(
                id: id, name: row["name"], group: row["groupName"], values: values, missing: words, createdAt: row["createdAt"])
        }
        let newest = Dictionary(presets.map { ($0.group, $0.createdAt) }, uniquingKeysWith: max)
        return presets.sorted { one, other in
            guard one.group == other.group else {
                if one.group == Preset.ownGroup || other.group == Preset.ownGroup { return one.group == Preset.ownGroup }
                let (date, otherDate) = (newest[one.group]!, newest[other.group]!)
                return date == otherDate ? one.group < other.group : date > otherDate
            }
            let order = one.name.localizedStandardCompare(other.name)
            return order == .orderedSame ? one.id.uuidString < other.id.uuidString : order == .orderedAscending
        }
    }

    /// Adds presets, all or none. One with an id that is there takes its place. Throws `CatalogError.invalidName` for an empty
    /// name.
    public func savePresets(_ presets: [Preset]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func text(_ value: some Encodable) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
        let rows: [StatementArguments] = try presets.map { preset in
            let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw CatalogError.invalidName }
            return [
                preset.id.uuidString, name, preset.group, try text(preset.values), try text(preset.missing), preset.createdAt,
            ]
        }
        try database.write { db in
            for row in rows {
                try db.execute(sql: """
                    INSERT OR REPLACE INTO preset (id, name, groupName, content, missing, createdAt) VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: row)
            }
        }
    }

    /// Returns how many there were.
    @discardableResult
    public func deletePresets(ids: [UUID]) throws -> Int {
        try database.write { db in
            try ids.reduce(0) { count, id in
                try db.execute(sql: "DELETE FROM preset WHERE id = ?", arguments: [id.uuidString])
                return count + db.changesCount
            }
        }
    }
}
