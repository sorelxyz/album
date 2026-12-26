import Foundation
import GRDB
@testable import RollCore
import XCTest

final class BackupOverviewTests: XCTestCase {
    private func addJob(
        _ catalog: Catalog, _ asset: Int64, _ destination: String, _ role: ObjectRole, _ status: UploadStatus, key: String = ""
    ) throws {
        _ = try catalog.enqueue(UploadJob(
            assetID: asset, role: role, destinationID: destination, remoteKey: "\(asset)-\(role.rawValue)\(key)", localFile: "x",
            byteCount: 1, sha256Hex: "", crc64: 0, status: status))
    }

    func testStatesAndCounts() throws {
        let catalog = try Catalog.inMemory()
        let ids = try (0..<7).map { n in
            var asset = makeAsset(hash: "h\(n)", kind: n == 4 ? .video : .photo, date: utcDate(2026, 12, 20 - n))
            if n < 4 { (asset.pixelWidth, asset.pixelHeight) = (4_000, 2_000) }
            return try catalog.insertAsset(asset, subjects: [], collections: []).id!
        }
        // 0: both clouds. 1: one cloud. 2: one cloud, and only half of the pair in the other. 3: nothing is verified.
        // 4: no jobs. 5: retired copies do not count, and an old and a new original are still one cloud. 6: deleted.
        for cloud in ["hot", "cold"] {
            for role in [ObjectRole.original, .sidecar] { try addJob(catalog, ids[0], cloud, role, .verified) }
        }
        for role in [ObjectRole.original, .sidecar] {
            try addJob(catalog, ids[1], "cold", role, .verified)
            try addJob(catalog, ids[1], "hot", role, .uploading)
            try addJob(catalog, ids[2], "hot", role, .verified)
            try addJob(catalog, ids[3], "hot", role, .uploaded)
            try addJob(catalog, ids[5], "cold", role, .retired)
            try addJob(catalog, ids[5], "hot", role, .verified)
            try addJob(catalog, ids[6], "hot", role, .verified)
        }
        try addJob(catalog, ids[2], "cold", .original, .verified)
        try addJob(catalog, ids[5], "hot", .original, .verified, key: "-again")
        try addJob(catalog, ids[0], "elsewhere", .original, .verified)
        try catalog.database.write { try $0.execute(sql: "UPDATE asset SET deletedAt = ? WHERE id = ?", arguments: [Date(), ids[6]]) }
        var recipe = EditRecipe()
        recipe.crop.quarterTurns = 1
        try catalog.saveEdit(assetID: ids[1], recipe: recipe, now: Date())

        let overview = try catalog.backupOverview(destinationIDs: ["hot", "cold"])
        XCTAssertEqual(overview.inBothClouds, 1)
        XCTAssertEqual(overview.inOneCloud, 3)
        XCTAssertEqual(overview.onlyOnThisMac, 2)
        XCTAssertEqual(overview.total, 6)
        // The newest import first.
        XCTAssertEqual(overview.photos.map(\.assetID), Array(ids[0...5].reversed()))
        XCTAssertEqual(
            overview.photos.map(\.state),
            [.inOneCloud, .onlyOnThisMac, .onlyOnThisMac, .inOneCloud, .inOneCloud, .inBothClouds])
        XCTAssertEqual(overview.photos.last?.contentHash, "h0")
        // A turned photo, an unknown size and a video have their shapes of the grid.
        XCTAssertEqual(overview.photos.map(\.ratio), [1.5, 16.0 / 9.0, 2, 2, 0.5, 2])

        // Fewer photos, the same counts.
        let short = try catalog.backupOverview(destinationIDs: ["hot", "cold"], limit: 2)
        XCTAssertEqual(short.photos.map(\.assetID), [ids[5], ids[4]])
        XCTAssertEqual(short.total, 6)

        // Without a cloud, everything is only on this Mac.
        XCTAssertEqual(try catalog.backupOverview(destinationIDs: []).onlyOnThisMac, 6)
    }

    /// The page follows a running backup with the photos whose jobs changed, without the whole library.
    func testStatesOfThePhotosThatChanged() throws {
        let catalog = try Catalog.inMemory()
        let ids = try (0..<4).map { n in
            try catalog.insertAsset(makeAsset(hash: "h\(n)"), subjects: [], collections: []).id!
        }
        let clouds = ["hot", "cold"]
        for id in ids {
            for cloud in clouds { for role in [ObjectRole.original, .sidecar] { try addJob(catalog, id, cloud, role, .pending) } }
        }
        let start = utcDate(2026, 12, 20)
        try catalog.database.write { try $0.execute(sql: "UPDATE uploadJob SET updatedAt = ?", arguments: [start]) }
        func change(_ id: Int64, _ cloud: String, _ status: UploadStatus, at date: Date, role: String? = nil) throws {
            try catalog.database.write { db in
                try db.execute(
                    sql: "UPDATE uploadJob SET status = ?, updatedAt = ? WHERE assetID = ? AND destinationID = ? AND (role = ? OR ? IS NULL)",
                    arguments: [status.rawValue, date, id, cloud, role, role])
            }
        }
        let later = start.addingTimeInterval(60)
        XCTAssertEqual(try catalog.backupStates(changedSince: later, destinationIDs: clouds), [:])
        for cloud in clouds { try change(ids[0], cloud, .verified, at: later) }
        try change(ids[1], "hot", .verified, at: later)
        try change(ids[2], "hot", .verified, at: later, role: "original")
        XCTAssertEqual(
            try catalog.backupStates(changedSince: later, destinationIDs: clouds),
            [ids[0]: .inBothClouds, ids[1]: .inOneCloud, ids[2]: .onlyOnThisMac])

        // Only the last job changes: the state still counts every copy. A new edit takes a photo out of the clouds.
        let end = later.addingTimeInterval(60)
        try change(ids[1], "cold", .verified, at: end)
        try change(ids[0], "cold", .retired, at: end, role: "sidecar")
        XCTAssertEqual(
            try catalog.backupStates(changedSince: end, destinationIDs: clouds), [ids[1]: .inBothClouds, ids[0]: .inOneCloud])
        try catalog.database.write { try $0.execute(sql: "UPDATE asset SET deletedAt = ? WHERE id = ?", arguments: [end, ids[1]]) }
        XCTAssertEqual(try catalog.backupStates(changedSince: end, destinationIDs: clouds), [ids[0]: .inOneCloud])
    }

    func testAHeldAIEditIsOnlyOnThisMac() throws {
        let catalog = try Catalog.inMemory()
        let original = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: []).id!
        let edit = try catalog.insertAIEdit(
            Asset(contentHash: "e", originalName: "e", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "e", aiPrompt: "Fog"),
            of: original, subjects: [])
        XCTAssertEqual(try catalog.backupOverview(destinationIDs: ["hot", "cold"]).photos.map(\.assetID), [edit.id, original])
        XCTAssertEqual(try catalog.backupOverview(destinationIDs: ["hot", "cold"]).onlyOnThisMac, 2)
    }

    /// 20,000 photos with four jobs each, from a file: the page asks for this again after every change.
    func testTwentyThousandPhotosAreFast() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("overview-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = try Catalog(path: folder.appendingPathComponent("catalog.sqlite"))
        try catalog.database.write { db in
            for n in 1...20_000 {
                try db.execute(sql: """
                    INSERT INTO asset (contentHash, originalName, kind, captureDate, byteSize, pixelWidth, pixelHeight, remoteID, importedAt)
                    VALUES (?, 'P.RW2', 'photo', ?, 1, 6000, 4000, ?, ?)
                    """, arguments: ["h\(n)", utcDate(2026, 12, 1), "r\(n)", utcDate(2026, 12, 1)])
                for (index, job) in [("hot", "original"), ("hot", "sidecar"), ("cold", "original"), ("cold", "sidecar")].enumerated() {
                    try db.execute(sql: """
                        INSERT INTO uploadJob (assetID, role, destinationID, remoteKey, localFile, byteCount, sha256Hex, crc64, status, updatedAt)
                        VALUES (?, ?, ?, ?, 'x', 1, '', 0, ?, ?)
                        """, arguments: [n, job.1, job.0, "\(n)-\(index)", n % 2 == 0 || index < 2 ? "verified" : "pending", utcDate(2026, 12, 1)])
                }
            }
        }
        let reader = try Catalog.openReadOnly(path: folder.appendingPathComponent("catalog.sqlite"))
        let clock = ContinuousClock()
        var overview = BackupOverview()
        let time = try clock.measure { overview = try reader.backupOverview(destinationIDs: ["hot", "cold"]) }
        print("backupOverview of 20,000 photos: \(time)")
        XCTAssertEqual(overview.inBothClouds, 10_000)
        XCTAssertEqual(overview.inOneCloud, 10_000)
        XCTAssertEqual(overview.photos.count, 20_000)
        XCTAssertLessThan(time, .seconds(1))

        // What the page reads while the backup runs.
        try catalog.database.write { db in
            try db.execute(
                sql: "UPDATE uploadJob SET status = 'verified', updatedAt = ? WHERE assetID IN (1, 3, 5)", arguments: [utcDate(2026, 12, 2)])
        }
        var states: [Int64: BackupPhoto.State] = [:]
        let change = try clock.measure {
            states = try reader.backupStates(changedSince: utcDate(2026, 12, 2), destinationIDs: ["hot", "cold"])
        }
        print("backupStates of 3 changed photos: \(change)")
        XCTAssertEqual(states, [1: .inBothClouds, 3: .inBothClouds, 5: .inBothClouds])
        XCTAssertLessThan(change, .milliseconds(250))
    }
}
