import Foundation
import GRDB
import RollCore
@testable import RollEngine
import XCTest

/// The status and progress that the engine publishes every 500 ms stay cheap with a large queue
/// (final review I9): SQL totals, not every job row.
final class StatusScaleTests: XCTestCase {
    /// 5,000 assets with an original and a sidecar on hot and cold: 20,000 jobs, half of them open.
    private func fill(_ catalog: Catalog, assets: Int = 5_000) throws {
        let old = Date().addingTimeInterval(-30 * 86_400)
        try catalog.database.write { db in
            for i in 0..<assets {
                try db.execute(sql: """
                    INSERT INTO asset (contentHash, originalName, kind, captureDate, byteSize, remoteID, localVerified, importedAt)
                    VALUES (?, ?, 'photo', ?, 1000, ?, 1, ?)
                    """, arguments: ["hash\(i)", "P\(i).RW2", old, "remote\(i)", old])
                let assetID = db.lastInsertedRowID
                let open = i % 2 == 1
                for destination in ["hot", "cold"] {
                    for role in ["original", "sidecar"] {
                        try db.execute(sql: """
                            INSERT INTO uploadJob (assetID, role, destinationID, remoteKey, localFile, byteCount, sha256Hex,
                                                   crc64, status, attempts, nextAttemptAt, lastError, updatedAt)
                            VALUES (?, ?, ?, ?, '/nonexistent', 1000, 'aa', 0, ?, 0, ?, ?, ?)
                            """, arguments: [
                                assetID, role, destination, "2026/01/remote\(i).\(role)", open ? "failed" : "verified",
                                open ? Date().addingTimeInterval(3600) : nil, open ? "The destination is not reachable." : nil,
                                old,
                            ])
                    }
                }
            }
        }
    }

    func testStatusAndProgressStayCheapWith20000Jobs() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        try fill(engine.catalog)

        let status = await engine.status()
        XCTAssertEqual(status.pendingUploads, 10_000)
        XCTAssertEqual(status.destinations.map(\.verifiedBytes), [5_000_000, 5_000_000])
        let progress = await engine.backupProgress()
        XCTAssertEqual(progress.hot.total, 5_000)
        XCTAssertEqual(progress.hot.done, 0)
        XCTAssertEqual(progress.cold.bytesTotal, 5_000_000)
        XCTAssertEqual(progress.files.count, 200)
        XCTAssertFalse(progress.files.contains(where: \.fullyBackedUp))

        // A job changes before each round, so every round counts again (no cached answer).
        var job = try XCTUnwrap(engine.catalog.allJobs().last)
        let clock = ContinuousClock()
        // The limit is a part of what it takes to load every job row, at the same moment: other work on this Mac slows both
        // down. The usual part is 0.28 to 0.30 (60 of 200 ms). A status that loads the rows needs more than all of it.
        var each = Duration.seconds(60)
        var everyRow = Duration.seconds(60)
        for round in 0..<5 {
            job.attempts = round + 1
            try engine.catalog.update(job)
            let start = clock.now
            _ = await engine.status()
            _ = await engine.backupProgress()
            each = min(each, clock.now - start)
            let loading = clock.now
            XCTAssertEqual(try engine.catalog.allJobs().count, 20_000)
            everyRow = min(everyRow, clock.now - loading)
        }
        print("one status and progress took \(each)")
        XCTAssertLessThan(each / everyRow, 0.5, "one status and progress took \(each), every row \(everyRow)")

        // Without a change, the totals are not counted again.
        let start = clock.now
        for _ in 0..<20 {
            _ = await engine.status()
            _ = await engine.backupProgress()
        }
        let cached = (clock.now - start) / 20
        XCTAssertLessThan(cached, .milliseconds(10), "an unchanged status took \(cached)")
    }

    /// "98 of 312 backed up": each file counts once, and is safe only with every job done and an original on each
    /// destination.
    func testTheWindowCountsFilesAndSafeFiles() throws {
        let catalog = try Catalog.inMemory()
        let now = Date(), since = now.addingTimeInterval(-3600), old = now.addingTimeInterval(-86_400)
        func file(_ name: String, _ jobs: [(destination: String, role: String, status: String, date: Date)]) throws {
            try catalog.database.write { db in
                try db.execute(sql: """
                    INSERT INTO asset (contentHash, originalName, kind, captureDate, byteSize, remoteID, localVerified, importedAt)
                    VALUES (?, ?, 'photo', ?, 1000, ?, 1, ?)
                    """, arguments: [name, name, now, name, now])
                let assetID = db.lastInsertedRowID
                for (index, job) in jobs.enumerated() {
                    try db.execute(sql: """
                        INSERT INTO uploadJob (assetID, role, destinationID, remoteKey, localFile, byteCount, sha256Hex,
                                               crc64, status, attempts, updatedAt)
                        VALUES (?, ?, ?, ?, '/nonexistent', 1000, 'aa', 0, ?, 0, ?)
                        """, arguments: [assetID, job.role, job.destination, "\(name).\(index)", job.status, job.date])
                }
            }
        }
        func counts() throws -> [Int] {
            let totals = try catalog.windowTotals(since: since, destinationIDs: ["hot", "cold"], fileLimit: 2)
            return [totals.assetsTotal, totals.assetsDone]
        }
        XCTAssertEqual(try counts(), [0, 0])

        try file("safe", [("hot", "original", "verified", old), ("cold", "original", "verified", now), ("cold", "sidecar", "verified", now)])
        XCTAssertEqual(try counts(), [1, 1], "one job in the window is enough")
        try file("before", [("hot", "original", "verified", old), ("cold", "original", "verified", old)])
        XCTAssertEqual(try counts(), [1, 1], "an earlier backup does not count")
        try file("one copy", [("hot", "original", "verified", now), ("cold", "original", "pending", now)])
        try file("sidecar waits", [("hot", "original", "verified", now), ("cold", "original", "verified", now), ("hot", "sidecar", "failed", old)])
        try file("one destination", [("hot", "original", "verified", now)])
        try file("waits", [("hot", "original", "failed", old), ("cold", "original", "pending", old)])
        XCTAssertEqual(try counts(), [5, 1], "more files than the list holds")
        try file("replaced", [("hot", "original", "verified", now), ("cold", "original", "verified", now), ("hot", "sidecar", "retired", now), ("cold", "sidecar", "cancelled", now)])
        try file("other place", [("hot", "original", "verified", now), ("cold", "original", "verified", now), ("old", "original", "failed", now)])
        XCTAssertEqual(try counts(), [7, 3])
    }

    func testTheChangeCounterCountsOnlyCommitsThatChangeJobsOrAssets() throws {
        let catalog = try Catalog.inMemory()
        let counter = ChangeCounter()
        catalog.database.add(transactionObserver: counter, extent: .observerLifetime)
        XCTAssertEqual(counter.value, 0)
        try catalog.addAssets([], toCollection: "Trip")
        XCTAssertEqual(counter.value, 0, "a new collection changes no status")
        try fill(catalog, assets: 1)
        XCTAssertEqual(counter.value, 1, "one transaction")
        var job = try XCTUnwrap(catalog.allJobs().first)
        job.attempts = 3
        try catalog.update(job)
        XCTAssertEqual(counter.value, 2)
        _ = try catalog.allJobs()
        XCTAssertEqual(counter.value, 2, "reads change nothing")
    }
}
