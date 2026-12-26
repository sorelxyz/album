import Foundation
import GRDB

/// One photo or video on the wall of the backup page.
public struct BackupPhoto: Sendable, Hashable, Identifiable {
    /// Where the photo is. The raw value is the number of clouds that have it (two when more have it).
    public enum State: Int, Sendable, Hashable, CaseIterable {
        case onlyOnThisMac, inOneCloud, inBothClouds
    }

    public var assetID: Int64
    /// The key of its thumbnail.
    public var contentHash: String
    /// Width / height as the grid shows it (with a crop or a turn).
    public var ratio: Double
    public var state: State

    public var id: Int64 { assetID }

    public init(assetID: Int64, contentHash: String, ratio: Double, state: State) {
        self.assetID = assetID
        self.contentHash = contentHash
        self.ratio = ratio
        self.state = state
    }
}

/// What the backup page shows: how many photos are in both clouds, in one, or only on this Mac, and the photos.
public struct BackupOverview: Sendable, Hashable {
    public var inBothClouds = 0
    public var inOneCloud = 0
    public var onlyOnThisMac = 0
    /// The newest photo of the library first (by its import). The order does not change while the backup runs.
    public var photos: [BackupPhoto] = []

    public var total: Int { inBothClouds + inOneCloud + onlyOnThisMac }

    public init() {}
}

extension Catalog {
    /// The state of every asset in the library (not in Recently Deleted) on the clouds `destinationIDs`, and the newest
    /// `limit` of them. A cloud has a photo when its original and its sidecar are verified there. The counts are of the
    /// whole library, also above `limit`.
    public func backupOverview(destinationIDs: [String], limit: Int = 20_000) throws -> BackupOverview {
        let ratios = try editedAspectRatios()
        let clouds = Self.cloudCopies(destinationIDs)
        return try database.read { db in
            var overview = BackupOverview()
            let rows = try Row.fetchCursor(db, sql: """
                WITH \(clouds.sql)
                SELECT asset.id, asset.contentHash, asset.kind, asset.pixelWidth, asset.pixelHeight,
                       COALESCE(cloud.copies, 0) AS copies
                FROM asset LEFT JOIN cloud ON cloud.assetID = asset.id
                WHERE \(SearchIndex.notDeletedSQL)
                ORDER BY asset.id DESC
                """, arguments: clouds.arguments)
            while let row = try rows.next() {
                let state = Self.state(row)
                switch state {
                case .onlyOnThisMac: overview.onlyOnThisMac += 1
                case .inOneCloud: overview.inOneCloud += 1
                case .inBothClouds: overview.inBothClouds += 1
                }
                guard overview.photos.count < limit else { continue }
                let id: Int64 = row["id"]
                overview.photos.append(BackupPhoto(
                    assetID: id, contentHash: row["contentHash"], ratio: ratios[id] ?? Self.ratio(row), state: state))
            }
            return overview
        }
    }

    /// The states of the assets in the library with an upload job that changed at or after `date`. The backup page follows a
    /// running backup with it: it does not read the whole library again for each photo.
    public func backupStates(changedSince date: Date, destinationIDs: [String]) throws -> [Int64: BackupPhoto.State] {
        let changed = "SELECT assetID FROM uploadJob WHERE updatedAt >= ? AND assetID IS NOT NULL"
        let clouds = Self.cloudCopies(destinationIDs, of: changed, arguments: [date])
        return try database.read { db in
            let rows = try Row.fetchCursor(db, sql: """
                WITH \(clouds.sql)
                SELECT asset.id, COALESCE(cloud.copies, 0) AS copies
                FROM asset LEFT JOIN cloud ON cloud.assetID = asset.id
                WHERE asset.id IN (\(changed)) AND \(SearchIndex.notDeletedSQL)
                """, arguments: clouds.arguments + [date])
            var states: [Int64: BackupPhoto.State] = [:]
            while let row = try rows.next() { states[row["id"]] = Self.state(row) }
            return states
        }
    }

    /// The table `cloud(assetID, copies)`: how many of the clouds have the original and the sidecar of an asset, for all
    /// assets or only for those that `assets` selects.
    private static func cloudCopies(
        _ destinationIDs: [String], of assets: String? = nil, arguments: StatementArguments = []
    ) -> (sql: String, arguments: StatementArguments) {
        let clouds = Array(Set(destinationIDs)).sorted()
        let cloudMarks = clouds.isEmpty ? "NULL" : Array(repeating: "?", count: clouds.count).joined(separator: ", ")
        let roles = backupRoles.map(\.rawValue)
        let roleMarks = Array(repeating: "?", count: roles.count).joined(separator: ", ")
        var all: StatementArguments = [UploadStatus.verified.rawValue]
        all += StatementArguments(roles)
        all += StatementArguments(clouds)
        all += arguments
        all += [roles.count]
        return ("""
            copy AS (
                SELECT assetID FROM uploadJob
                WHERE status = ? AND role IN (\(roleMarks)) AND destinationID IN (\(cloudMarks))
                  AND \(assets.map { "assetID IN (\($0))" } ?? "assetID IS NOT NULL")
                GROUP BY assetID, destinationID HAVING COUNT(DISTINCT role) = ?
            ), cloud AS (SELECT assetID, COUNT(*) AS copies FROM copy GROUP BY assetID)
            """, all)
    }

    private static func state(_ row: Row) -> BackupPhoto.State {
        BackupPhoto.State(rawValue: min(row["copies"], 2)) ?? .onlyOnThisMac
    }

    /// Width / height of a row with `kind`, `pixelWidth` and `pixelHeight`; 3:2 or 16:9 when the size is unknown.
    private static func ratio(_ row: Row) -> Double {
        if let width: Int = row["pixelWidth"], let height: Int = row["pixelHeight"], width > 0, height > 0 {
            return Double(width) / Double(height)
        }
        return row["kind"] as String == MediaKind.video.rawValue ? 16.0 / 9.0 : 3.0 / 2.0
    }
}
