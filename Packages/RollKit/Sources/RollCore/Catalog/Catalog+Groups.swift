import Foundation
import GRDB

/// Photos that belong together: the library shows them as one.
public struct PhotoGroup: Identifiable, Equatable, Sendable {
    public let id: Int64
    /// In the order of the library, newest first.
    public let members: [Int64]
    /// The photo that stands for the group: the one that the user chose, else the newest favourite, else the sharpest.
    public let top: Int64

    public init(id: Int64, members: [Int64], top: Int64) {
        self.id = id
        self.members = members
        self.top = top
    }
}

// MARK: - Groups of similar photos

extension Catalog {
    /// Only photos are in a group. An AI edit stands next to its original instead.
    ///
    /// The plus keeps SQLite away from the index of `deletedAt`: that finds nearly every photo of the library.
    private static let canBeGroupedSQL = "asset.kind = 'photo' AND asset.aiPrompt IS NULL AND +asset.deletedAt IS NULL"

    /// The groups, by each of their photos. Photos in Recently Deleted are not in one, and one photo alone is none.
    public func groups() throws -> [Int64: PhotoGroup] { try groups(where: "TRUE", []) }

    /// The group of one photo; nil when it stands alone.
    public func group(of id: Int64) throws -> PhotoGroup? {
        try groups(where: "assetGroup.groupID = (SELECT groupID FROM assetGroup WHERE assetID = ?)", [id])[id]
    }

    private func groups(where condition: String, _ arguments: StatementArguments) throws -> [Int64: PhotoGroup] {
        let rows = try database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT asset.id, asset.isFavourite, assetGroup.groupID, assetGroup.isTop, assetLikeness.sharpness
                FROM assetGroup JOIN asset ON asset.id = assetGroup.assetID
                LEFT JOIN assetLikeness ON assetLikeness.assetID = asset.id
                WHERE assetGroup.groupID IS NOT NULL AND \(Self.canBeGroupedSQL) AND \(condition)
                ORDER BY \(AssetOrder.newestFirst.sql())
                """, arguments: arguments)
        }
        var found: [Int64: PhotoGroup] = [:]
        for (id, photos) in Dictionary(grouping: rows, by: { $0["groupID"] as Int64 }) where photos.count > 1 {
            // Two groups that became one can both have a chosen photo: the newest one wins.
            let top = photos.first { $0["isTop"] } ?? photos.first { $0["isFavourite"] } ?? photos.dropFirst().reduce(photos[0]) {
                ($1["sharpness"] as Double? ?? 0) > ($0["sharpness"] as Double? ?? 0) ? $1 : $0
            }
            let group = PhotoGroup(id: id, members: photos.map { $0["id"] }, top: top["id"])
            for member in group.members { found[member] = group }
        }
        return found
    }

    // MARK: Scanning

    /// Photos that were not compared with their neighbours yet, oldest first, without `excluding`. Those whose original a
    /// recovery still brings back wait for it: they have no thumbnails.
    public func assetsNeedingLikeness(limit: Int, excluding: Set<Int64> = []) throws -> [Asset] {
        let marks = Array(repeating: "?", count: excluding.count).joined(separator: ", ")
        return try database.read { db in
            try Asset.fetchAll(db, sql: """
                SELECT * FROM asset
                WHERE \(Self.canBeGroupedSQL) AND id NOT IN (SELECT assetID FROM assetLikeness) AND id NOT IN (\(marks))
                  AND \(Self.notWaitingForRecoverySQL)
                ORDER BY captureDate, originalName, id LIMIT ?
                """, arguments: StatementArguments(excluding.sorted()) + [limit])
        }
    }

    /// The photo that the same camera took before this one, and the one after it when it was scanned already (else it is
    /// compared when its turn comes). Without photos that the user took out of a group: nothing is alike with them.
    public func neighboursInTime(of asset: Asset, within seconds: TimeInterval) throws -> (before: Asset?, after: Asset?) {
        guard let id = asset.id, let camera = asset.cameraModel else { return (nil, nil) }
        func neighbour(_ db: Database, _ condition: String, _ direction: String, _ limit: Date) throws -> Asset? {
            try Asset.fetchOne(db, sql: """
                SELECT asset.* FROM asset LEFT JOIN assetGroup ON assetGroup.assetID = asset.id
                WHERE \(Self.canBeGroupedSQL) AND cameraModel = ? AND cameraSerial IS ?
                  AND NOT (assetGroup.byHand IS 1 AND assetGroup.groupID IS NULL) AND \(condition)
                ORDER BY captureDate \(direction), originalName \(direction), id \(direction) LIMIT 1
                """, arguments: [camera, asset.cameraSerial, limit, asset.captureDate, asset.originalName, id])
        }
        return try database.read { db in
            (try neighbour(
                db, "captureDate >= ? AND (captureDate, originalName, id) < (?, ?, ?)", "DESC",
                asset.captureDate.addingTimeInterval(-seconds)),
             try neighbour(
                db, """
                    captureDate <= ? AND (captureDate, originalName, id) > (?, ?, ?)
                      AND EXISTS (SELECT 1 FROM assetLikeness WHERE assetLikeness.assetID = asset.id)
                    """, "ASC", asset.captureDate.addingTimeInterval(seconds)))
        }
    }

    /// The photo was scanned: how sharp it is, and which of its neighbours are `alike`. In one transaction, so a scan that
    /// stops half-way looks at the photo again. Returns true when a group changed.
    @discardableResult
    public func saveLikeness(assetID: Int64, sharpness: Double, alike: [Int64], scannedAt: Date) throws -> Bool {
        try database.write { db in
            // Deleted for good while it was looked at.
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM asset WHERE id = ?)", arguments: [assetID]) == true
            else { return false }
            try db.execute(sql: """
                INSERT INTO assetLikeness (assetID, sharpness, scannedAt) VALUES (?, ?, ?)
                ON CONFLICT(assetID) DO UPDATE SET sharpness = excluded.sharpness, scannedAt = excluded.scannedAt
                """, arguments: [assetID, sharpness, scannedAt])
            var changed = false
            for other in alike where try Self.join(db, assetID, other) { changed = true }
            return changed
        }
    }

    /// Two photos that are alike belong to one group. Rows of the user stay as they are.
    private static func join(_ db: Database, _ first: Int64, _ second: Int64) throws -> Bool {
        let rows = try [first, second].map { id in
            try Row.fetchOne(db, sql: "SELECT groupID, byHand FROM assetGroup WHERE assetID = ?", arguments: [id])
        }
        let groups = rows.map { $0?["groupID"] as Int64? }
        // The user took one of them out.
        guard !zip(rows, groups).contains(where: { row, group in group == nil && row?["byHand"] == true }) else { return false }
        switch (groups[0], groups[1]) {
        case (let group?, nil):
            try db.execute(sql: "INSERT INTO assetGroup (assetID, groupID) VALUES (?, ?)", arguments: [second, group])
        case (nil, let group?):
            try db.execute(sql: "INSERT INTO assetGroup (assetID, groupID) VALUES (?, ?)", arguments: [first, group])
        case (nil, nil):
            let group = try newGroupID(db)
            for id in [first, second] {
                try db.execute(sql: "INSERT INTO assetGroup (assetID, groupID) VALUES (?, ?)", arguments: [id, group])
            }
        case (let one?, let other?):
            guard one != other else { return false }
            let byHand = try Int64.fetchAll(
                db, sql: "SELECT DISTINCT groupID FROM assetGroup WHERE groupID IN (?, ?) AND byHand", arguments: [one, other])
            guard byHand.count < 2 else { return false }
            let kept = byHand.first ?? one
            try db.execute(
                sql: "UPDATE assetGroup SET groupID = ? WHERE groupID = ?", arguments: [kept, kept == one ? other : one])
        }
        return true
    }

    static func newGroupID(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT COALESCE(MAX(groupID), 0) + 1 FROM assetGroup") ?? 1
    }

    // MARK: By hand

    /// Makes one group of these photos and of the groups that they are in: a closed group shows only its top photo, and the
    /// others belong to it. Videos and AI edits stay out.
    public func groupPhotos(ids: [Int64]) throws {
        try database.write { db in
            let marks = Array(repeating: "?", count: ids.count).joined(separator: ", ")
            let photos = try Int64.fetchAll(
                db, sql: "SELECT id FROM asset WHERE id IN (\(marks)) AND \(Self.canBeGroupedSQL) ORDER BY id",
                arguments: StatementArguments(ids))
            guard photos.count > 1 else { return }
            let photoMarks = Array(repeating: "?", count: photos.count).joined(separator: ", ")
            let old = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT groupID FROM assetGroup WHERE groupID IS NOT NULL AND assetID IN (\(photoMarks)) ORDER BY groupID
                """, arguments: StatementArguments(photos))
            let group = try old.first ?? Self.newGroupID(db)
            for other in old {
                try db.execute(
                    sql: "UPDATE assetGroup SET groupID = ?, byHand = 1 WHERE groupID = ?", arguments: [group, other])
            }
            for id in photos {
                try db.execute(sql: """
                    INSERT INTO assetGroup (assetID, groupID, byHand) VALUES (?, ?, 1)
                    ON CONFLICT(assetID) DO UPDATE SET groupID = excluded.groupID, byHand = 1
                    """, arguments: [id, group])
            }
        }
    }

    /// The photos stand alone from now on.
    public func takeOutOfGroup(ids: [Int64]) throws {
        try database.write { db in
            for id in ids {
                try db.execute(
                    sql: "UPDATE assetGroup SET groupID = NULL, byHand = 1, isTop = 0 WHERE assetID = ? AND groupID IS NOT NULL",
                    arguments: [id])
            }
        }
    }

    /// The photo stands for its group from now on. Does nothing for one without a group.
    public func putOnTop(assetID: Int64) throws {
        try database.write { db in
            guard let group = try Int64.fetchOne(
                db, sql: "SELECT groupID FROM assetGroup WHERE assetID = ? AND groupID IS NOT NULL", arguments: [assetID])
            else { return }
            try db.execute(sql: "UPDATE assetGroup SET isTop = 0 WHERE groupID = ? AND isTop", arguments: [group])
            try db.execute(sql: "UPDATE assetGroup SET isTop = 1, byHand = 1 WHERE assetID = ?", arguments: [assetID])
        }
    }
}
