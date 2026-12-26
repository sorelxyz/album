import Foundation
import GRDB

// MARK: - Location

extension Catalog {
    /// Where the photos and videos were taken, in the words of the user. An empty text takes the location away. Throws, and
    /// changes nothing, when one of them does not exist.
    public func setLocation(assetIDs: [Int64], place: String?) throws {
        let trimmed = place?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try database.write { db in
            for id in assetIDs {
                try db.execute(
                    sql: "UPDATE asset SET place = ? WHERE id = ?", arguments: [trimmed.isEmpty ? nil : trimmed, id])
                if db.changesCount == 0 { throw CatalogError.notFound("asset \(id)") }
            }
            try SearchIndex.reindex(db, assetIDs: assetIDs)
        }
    }
}
