import CoreGraphics
import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import XCTest

/// Whether the library changed since the last catalog copy, or since a recovery.
final class CatalogDigestTests: XCTestCase {
    /// Every change here leaves the numbers as they are.
    func testAChangeThatKeepsTheNumbersIsAChange() throws {
        let catalog = try Catalog.inMemory()
        try catalog.database.write { db in
            for id in 1...3 {
                try db.execute(sql: """
                    INSERT INTO asset (id, contentHash, originalName, kind, captureDate, byteSize, remoteID, importedAt)
                    VALUES (?, ?, 'A.JPG', 'photo', '2025-01-01', 1, ?, '2025-01-01')
                    """, arguments: [id, "h\(id)", "r\(id)"])
            }
            try db.execute(sql: """
                UPDATE asset SET pinned = 1, deletedAt = '2025-02-01' WHERE id = 1;
                UPDATE asset SET deletedAt = '2025-02-02' WHERE id = 3;
                INSERT INTO collection (id, name, createdAt) VALUES (1, 'Ski', '2025-01-01'), (2, 'Sea', '2025-01-01');
                INSERT INTO assetCollection (assetID, collectionID, addedAt) VALUES (1, 1, '2025-01-01');
                INSERT INTO assetSubject (assetID, label, confidence) VALUES (1, 'dog', 0.5);
                INSERT INTO person (id, name, createdAt) VALUES (1, 'Ann', '2025-01-01'), (2, 'Bo', '2025-01-01');
                INSERT INTO assetPerson (assetID, personID) VALUES (1, 1);
                """)
        }
        let image = CGRect(x: 0, y: 0, width: 1, height: 1)
        for id in 1...2 as ClosedRange<Int64> {
            try catalog.saveFaces(
                assetID: id, faces: [NewFace(rect: image, quality: 1, embedding: [1], personID: id)], scannedAt: Date(timeIntervalSince1970: 0))
            for place in ["hot", "cold"] {
                try catalog.enqueue(UploadJob(
                    assetID: id, role: .original, destinationID: place, remoteKey: "2025/01/\(id).age", localFile: "", byteCount: 1,
                    sha256Hex: "aa", crc64: 1, status: place == "hot" ? .verified : .pending))
            }
        }
        for (what, change) in [
            ("a favourite of another kind", "UPDATE asset SET pinned = id = 2"),
            ("another photo is deleted", "UPDATE asset SET deletedAt = CASE id WHEN 2 THEN '2025-02-01' WHEN 3 THEN '2025-02-02' END"),
            ("a photo for another one", "UPDATE assetCollection SET assetID = 2"),
            ("a photo in another collection", "UPDATE assetCollection SET collectionID = 2"),
            ("a new name for a collection", "UPDATE collection SET name = 'Snow' WHERE id = 1"),
            ("a location", "UPDATE asset SET place = 'Rome' WHERE id = 1"),
            ("another location", "UPDATE asset SET place = 'Oslo' WHERE id = 1"),
            ("a group by hand", "INSERT INTO assetGroup (assetID, groupID, byHand) VALUES (1, 1, 1), (2, 1, 1)"),
            ("another photo on top", "UPDATE assetGroup SET isTop = 1 WHERE assetID = 2"),
            ("a photo out of its group", "UPDATE assetGroup SET groupID = NULL WHERE assetID = 2"),
            ("another subject", "UPDATE assetSubject SET label = 'cat'"),
            ("another person in a photo", "UPDATE assetPerson SET personID = 2"),
            ("two faces change their person", "UPDATE face SET personID = 3 - personID"),
            ("another upload is done", "UPDATE uploadJob SET status = CASE destinationID WHEN 'hot' THEN 'pending' ELSE 'verified' END"),
        ] {
            let before = try (catalog.snapshotFingerprint(), catalog.snapshotFingerprint(countsUploads: false))
            XCTAssertTrue(try catalog.isUnchanged(since: before.0))
            try catalog.database.write { try $0.execute(sql: change) }
            XCTAssertFalse(try catalog.isUnchanged(since: before.0), what)
            XCTAssertEqual(try catalog.isUnchanged(since: before.1, countsUploads: false), what == "another upload is done", what)
        }
        XCTAssertFalse(try catalog.isUnchanged(since: nil))

        // What the engine finds by itself, it finds again.
        let before = try catalog.snapshotFingerprint()
        try catalog.database.write { try $0.execute(sql: "INSERT INTO assetGroup (assetID, groupID) VALUES (3, 5)") }
        XCTAssertTrue(try catalog.isUnchanged(since: before))
    }

    /// The state file of the version before, with its form of the digest. The same library gets no copy and the new form; from
    /// then on a swap is a change. A library that changed gets its copy.
    func testTheOldFormIsComparedOnce() async throws {
        for hasChanged in [false, true] {
            let old = try OldLibrary(self)
            let stored = try XCTUnwrap(EngineState.load(from: old.mac.config.stateURL)?.snapshotFingerprint)
            XCTAssertFalse(stored.hasPrefix("2:"))
            let copies = old.clouds.hot.names("catalog/").count
            if hasChanged {
                let queue = try DatabaseQueue(path: old.mac.config.catalogURL.path)
                try await queue.write { try $0.execute(sql: "INSERT INTO collection (name, createdAt) VALUES ('New', '2025-01-01')") }
                try queue.close()
            }
            old.mac.clock.advance(days: 2)
            let engine = try await old.mac.open()
            try await old.mac.settle()
            try await old.mac.wait("the new form") {
                EngineState.load(from: old.mac.config.stateURL)?.snapshotFingerprint?.hasPrefix("2:") == true
            }
            try await old.mac.settle()
            XCTAssertEqual(old.clouds.hot.names("catalog/").count, copies + (hasChanged ? 1 : 0))
            guard !hasChanged else { continue }
            try await engine.addToCollection(assetIDs: [old.mac.id("P1010.JPG")], name: "Swap")
            try await old.copyCatalog()
            try await engine.addToCollection(assetIDs: [old.mac.id("P1011.JPG")], name: "Swap")
            try await engine.removeFromCollection(assetIDs: [old.mac.id("P1010.JPG")], name: "Swap", deletingIfEmpty: false)
            let before = old.clouds.hot.names("catalog/").count
            old.mac.clock.advance(days: 1.1)
            await engine.runDailySnapshotIfChanged()
            try await old.mac.settle()
            XCTAssertEqual(old.clouds.hot.names("catalog/").count, before + 1, "the swap is in a copy")
        }
    }
}
