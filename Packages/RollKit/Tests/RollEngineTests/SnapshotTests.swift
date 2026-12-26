import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

final class SnapshotTests: XCTestCase {
    func testSnapshotIsEncryptedAndUploaded() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let before = try engine.catalog.allJobs().filter { $0.role == .snapshot }.count
        XCTAssertEqual(before, 2, "one snapshot after the import, on each destination")

        // Two snapshots in the same second get different keys.
        try await engine.runCatalogBackup()
        try await engine.runCatalogBackup()
        try await h.drain(engine)

        let snapshots = try engine.catalog.allJobs().filter { $0.role == .snapshot }
        XCTAssertEqual(snapshots.count, before + 4)
        XCTAssertEqual(Set(snapshots.map(\.remoteKey)).count, (before + 4) / 2)
        XCTAssertTrue(snapshots.allSatisfy { $0.status == .verified && $0.assetID == nil })
        // A recovery takes the latest name, so the last copy must have it, to the second.
        let times = try snapshots.filter { $0.destinationID == "hot" }.sorted { $0.id! < $1.id! }
            .map { try XCTUnwrap(RemoteKeys.snapshotDate($0.remoteKey)) }
        XCTAssertEqual(times, Set(times).sorted())

        for destination in [h.hot, h.cold] {
            let keys = regularFiles(under: destination).filter { $0.hasPrefix("catalog/") }
            XCTAssertEqual(keys.count, 3, "\(keys)")
            for key in keys {
                XCTAssertNotNil(
                    key.wholeMatch(of: /catalog\/roll-\d{8}-\d{6}-[0-9a-z]{4}\.sqlite\.age/), key)
                let encrypted = try Data(contentsOf: destination.appendingPathComponent(key))
                XCTAssertNil(encrypted.range(of: Data("SQLite format 3".utf8)), "the snapshot is encrypted")
                let plain = try Age.decrypt(encrypted, identities: [h.recovery])
                XCTAssertEqual(plain.prefix(15), Data("SQLite format 3".utf8))

                let file = h.root.appendingPathComponent("snapshot-\(UUID().uuidString).sqlite")
                try plain.write(to: file)
                let copy = try Catalog.openReadOnly(path: file)
                XCTAssertEqual(try copy.search(SearchQuery()).map(\.originalName), ["P1000001.RW2"])
            }
        }
        XCTAssertEqual(regularFiles(under: h.staging), [])
        let status = await engine.status()
        XCTAssertNotNil(status.lastSnapshotAt)
    }

    /// The daily snapshot is skipped while the catalog has not changed since the last one (final review minor).
    func testTheDailySnapshotNeedsACatalogChange() async throws {
        let h = try EngineHarness(self)
        let offset = Mutex<TimeInterval>(0)
        let engine = try h.makeEngine(clock: { Date().addingTimeInterval(offset.withLock { $0 }) })
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        func snapshotCount() throws -> Int { try engine.catalog.allJobs().filter { $0.role == .snapshot }.count }
        let first = try snapshotCount()
        XCTAssertEqual(first, 2)

        // A day later: the uploads were verified after that snapshot, so one more records it.
        offset.withLock { $0 = 25 * 3600 }
        await engine.runDailySnapshotIfChanged()
        XCTAssertEqual(try snapshotCount(), first + 2)
        try await h.drain(engine)

        // Another day later, nothing changed (the snapshot's own jobs and their verification do not count).
        offset.withLock { $0 = 50 * 3600 }
        await engine.runDailySnapshotIfChanged()
        XCTAssertEqual(try snapshotCount(), first + 2)

        // A change in the catalog: the next daily run takes a snapshot.
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        try await engine.addToCollection(assetIDs: [asset.id!], name: "Trip")
        await engine.runDailySnapshotIfChanged()
        XCTAssertEqual(try snapshotCount(), first + 4)
        try await h.drain(engine)

        // Not again on the same day.
        try await engine.addToCollection(assetIDs: [asset.id!], name: "Trip 2")
        await engine.runDailySnapshotIfChanged()
        XCTAssertEqual(try snapshotCount(), first + 4)
    }
}
