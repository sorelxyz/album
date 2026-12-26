import Foundation
import GRDB

// MARK: - Edits

extension Catalog {
    /// The saved edit recipe of an asset, or nil when it has none (or the stored JSON cannot be read).
    public func edit(assetID: Int64) throws -> EditRecipe? {
        let json = try database.read { db in
            try String.fetchOne(db, sql: "SELECT recipe FROM edit WHERE assetID = ?", arguments: [assetID])
        }
        return json.flatMap { try? JSONDecoder().decode(EditRecipe.self, from: Data($0.utf8)) }
    }

    /// Saves (inserts or replaces) the edit recipe of an asset. Throws when the asset does not exist.
    public func saveEdit(assetID: Int64, recipe: EditRecipe, now: Date) throws {
        try setEdit(assetID: assetID, recipe: recipe, now: now, markThumbnailsStale: false)
    }

    /// Removes the edit recipe of an asset. Returns false when it had none.
    @discardableResult
    public func deleteEdit(assetID: Int64) throws -> Bool {
        try database.write { db in
            try db.execute(sql: "DELETE FROM edit WHERE assetID = ?", arguments: [assetID])
            return db.changesCount > 0
        }
    }

    /// Saves the recipe (nil deletes it) and, in the same transaction, marks the asset's thumbnails
    /// as stale when `markThumbnailsStale` is set. Throws when the asset does not exist.
    public func setEdit(assetID: Int64, recipe: EditRecipe?, now: Date, markThumbnailsStale: Bool) throws {
        let json = try Self.json(recipe)
        try database.write { db in
            try Self.setEdit(db, assetID: assetID, json: json, now: now, markThumbnailsStale: markThumbnailsStale)
        }
    }

    /// Many recipes in one transaction (nil deletes one): all of them, or none when an asset does not exist. Marks the
    /// thumbnails as stale.
    public func setEdits(_ edits: [(assetID: Int64, recipe: EditRecipe?)], now: Date) throws {
        let rows = try edits.map { (id: $0.assetID, json: try Self.json($0.recipe)) }
        try database.write { db in
            for row in rows { try Self.setEdit(db, assetID: row.id, json: row.json, now: now, markThumbnailsStale: true) }
        }
    }

    private static func json(_ recipe: EditRecipe?) throws -> String? {
        try recipe.map { recipe in
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return String(decoding: try encoder.encode(recipe), as: UTF8.self)
        }
    }

    private static func setEdit(_ db: Database, assetID: Int64, json: String?, now: Date, markThumbnailsStale: Bool) throws {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM asset WHERE id = ?)", arguments: [assetID]) == true
        else { throw CatalogError.notFound("asset \(assetID)") }
        if let json {
            try db.execute(sql: """
                INSERT INTO edit (assetID, recipe, updatedAt) VALUES (?, ?, ?)
                ON CONFLICT(assetID) DO UPDATE SET recipe = excluded.recipe, updatedAt = excluded.updatedAt
                """, arguments: [assetID, json, now])
        } else {
            try db.execute(sql: "DELETE FROM edit WHERE assetID = ?", arguments: [assetID])
        }
        if markThumbnailsStale {
            try db.execute(sql: """
                INSERT INTO editThumbnailStale (assetID, markedAt) VALUES (?, ?)
                ON CONFLICT(assetID) DO UPDATE SET markedAt = excluded.markedAt
                """, arguments: [assetID, now])
        }
    }

    /// Assets whose thumbnails do not show their current recipe yet, oldest mark first.
    public func staleThumbnailAssetIDs() throws -> [Int64] {
        try database.read { db in
            try Int64.fetchAll(db, sql: "SELECT assetID FROM editThumbnailStale ORDER BY markedAt, assetID")
        }
    }

    /// Clears the stale mark, but only when the stored recipe is still `rendered` (the recipe the new
    /// thumbnails show). Returns false when a newer edit came in meanwhile.
    @discardableResult
    public func clearStaleThumbnails(assetID: Int64, rendered: EditRecipe?) throws -> Bool {
        try database.write { db in
            let json = try String.fetchOne(db, sql: "SELECT recipe FROM edit WHERE assetID = ?", arguments: [assetID])
            let current = json.flatMap { try? JSONDecoder().decode(EditRecipe.self, from: Data($0.utf8)) }
            guard current == rendered else { return false }
            try db.execute(sql: "DELETE FROM editThumbnailStale WHERE assetID = ?", arguments: [assetID])
            return true
        }
    }
}

// MARK: - Crop and rotate

extension Catalog {
    /// Width / height of the edited photos whose crop section changes their shape (a crop, a
    /// quarter turn or a straighten), by asset id. The library grid lays these out with the
    /// edited shape; every other asset keeps its own `pixelWidth` / `pixelHeight`.
    ///
    /// SQLite takes the crop out of the recipe: the masks beside it can be large, and the library asks this often.
    public func editedAspectRatios() throws -> [Int64: Double] { try editedAspectRatios(where: "TRUE", []) }

    /// The same, for a few photos.
    public func editedAspectRatios(of ids: [Int64]) throws -> [Int64: Double] {
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        return try editedAspectRatios(where: "edit.assetID IN (\(marks))", StatementArguments(ids))
    }

    private func editedAspectRatios(where condition: String, _ arguments: StatementArguments) throws -> [Int64: Double] {
        let rows = try database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT edit.assetID, asset.pixelWidth, asset.pixelHeight,
                    CASE WHEN json_valid(edit.recipe) THEN edit.recipe -> '$.crop' END AS crop
                FROM edit JOIN asset ON asset.id = edit.assetID
                WHERE \(condition)
                """, arguments: arguments)
        }
        var result: [Int64: Double] = [:]
        for row in rows {
            guard let id: Int64 = row["assetID"], let json: String = row["crop"],
                  let width: Int = row["pixelWidth"], let height: Int = row["pixelHeight"], width > 0, height > 0,
                  let crop = try? JSONDecoder().decode(EditRecipe.Crop.self, from: Data(json.utf8)),
                  crop.enabled, !crop.isDefault
            else { continue }
            let size = crop.outputSize(sourceSize: CGSize(width: width, height: height))
            guard size.width > 0, size.height > 0 else { continue }
            result[id] = size.width / size.height
        }
        return result
    }
}
