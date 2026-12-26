import Foundation
import GRDB

// MARK: - The work of this Mac in a recovered library

/// A preset as the catalog stores it.
public struct StoredPreset: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "preset"

    var id: String
    var name: String
    var groupName: String
    var content: String
    var missing: String
    var createdAt: Date
}

extension Catalog {
    public func storedPresets() throws -> [StoredPreset] {
        try database.read { db in try StoredPreset.fetchAll(db) }
    }

    /// What the user did by hand with the groups, by photo. What the engine found is not in it: it finds that again.
    public func groupsByHand() throws -> [Int64: RecoveredPhoto.GroupByHand] {
        try database.read { db in
            try Row.fetchAll(db, sql: "SELECT assetID, groupID, isTop FROM assetGroup WHERE byHand").reduce(into: [:]) { found, row in
                found[row["assetID"]] = (row["groupID"] as Int64?).map { .member(of: $0, isTop: row["isTop"]) } ?? .alone
            }
        }
    }

    /// Adds what the user did on this Mac to the groups of the recovered library. What the user did there stays: a photo that was
    /// taken out of its group or put in one, and every group with such a photo.
    static func add(_ photos: [(id: Int64, group: RecoveredPhoto.GroupByHand)], in db: Database) throws {
        guard !photos.isEmpty else { return }
        let decided = Set(try Int64.fetchAll(db, sql: "SELECT assetID FROM assetGroup WHERE byHand"))
        let inDecidedGroups = Set(try Int64.fetchAll(db, sql: """
            SELECT assetID FROM assetGroup WHERE byHand OR groupID IN (SELECT groupID FROM assetGroup WHERE byHand)
            """))
        func save(_ id: Int64, group: Int64?, isTop: Bool) throws {
            try db.execute(sql: """
                INSERT INTO assetGroup (assetID, groupID, byHand, isTop) VALUES (?, ?, 1, ?)
                ON CONFLICT(assetID) DO UPDATE SET groupID = excluded.groupID, byHand = 1, isTop = excluded.isTop
                """, arguments: [id, group, isTop])
        }

        var members: [Int64: [(id: Int64, isTop: Bool)]] = [:]
        for (id, group) in photos {
            switch group {
            case .alone: if !decided.contains(id) { try save(id, group: nil, isTop: false) }
            case .member(let number, let isTop): if !inDecidedGroups.contains(id) { members[number, default: []].append((id, isTop)) }
            }
        }
        // The numbers are of another catalog: here each group gets a new one.
        for (_, photos) in members.sorted(by: { $0.key < $1.key }) where photos.count > 1 || photos.contains(where: \.isTop) {
            let group = try newGroupID(db)
            for photo in photos {
                // The photos that the engine put beside it come along, as in `groupPhotos`.
                try db.execute(sql: """
                    UPDATE assetGroup SET groupID = ?
                    WHERE groupID = (SELECT groupID FROM assetGroup WHERE assetID = ?) AND NOT byHand
                    """, arguments: [group, photo.id])
                try save(photo.id, group: group, isTop: photo.isTop)
            }
        }
    }
}
