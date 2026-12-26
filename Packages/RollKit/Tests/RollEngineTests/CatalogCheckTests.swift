import Foundation
import GRDB
import XCTest
@testable import RollCore

/// The new steps of this version, on a copy of a catalog that had earlier updates (`scripts/check-catalog.sh`). The whole
/// rehearsal (`UpgradeRehearsalTests`) is for a library from before the update for the recovery.
final class CatalogCheckTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    func testTheCatalogThatTheScriptGives() throws {
        guard let path = ProcessInfo.processInfo.environment["ROLL_CATALOG_COPY"], !path.isEmpty else {
            throw XCTSkip("ROLL_CATALOG_COPY names no copy of a catalog; see scripts/check-catalog.sh")
        }
        let (steps, photos, edits) = try check(URL(fileURLWithPath: path))
        // Counts only: no name, no place.
        print("Catalog check: \(steps) new steps, \(photos) photos and videos, \(edits) edits")
    }

    /// The same on a catalog from before this version, with an edit of version 2 in it.
    func testACatalogOfTheVersionBefore() throws {
        let file = folder.appendingPathComponent("before.sqlite")
        let queue = try DatabaseQueue(path: file.path)
        try Migrations.migrator.migrate(queue, upTo: "m6-space-slow-places")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO asset (contentHash, originalName, kind, captureDate, byteSize, remoteID, importedAt)
                VALUES ('a', 'P1.RW2', 'raw', '2026-12-01 09:00:00.000', 5, 'r1', '2026-12-01 10:00:00.000');
                INSERT INTO edit (assetID, recipe, updatedAt) VALUES
                (1, '{"version":2,"light":{"exposure":0.5}}', '2026-12-01 10:00:00.000')
                """)
        }
        try queue.close()
        let (steps, photos, edits) = try check(file)
        XCTAssertEqual([steps, photos, edits], [2, 1, 1])
    }

    /// A version that changes nothing in the catalog: no step, and every row and edit is compared all the same.
    func testACatalogOfThisVersion() throws {
        let file = folder.appendingPathComponent("now.sqlite")
        let queue = try DatabaseQueue(path: file.path)
        try Migrations.migrator.migrate(queue)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO asset (contentHash, originalName, kind, captureDate, byteSize, remoteID, importedAt)
                VALUES ('a', 'P1.RW2', 'raw', '2026-12-01 09:00:00.000', 5, 'r1', '2026-12-01 10:00:00.000');
                INSERT INTO edit (assetID, recipe, updatedAt) VALUES
                (1, '{"version":2,"light":{"exposure":0.5}}', '2026-12-01 10:00:00.000')
                """)
        }
        try queue.close()
        let (steps, photos, edits) = try check(file)
        XCTAssertEqual([steps, photos, edits], [0, 1, 1])
    }

    private func check(_ given: URL) throws -> (steps: Int, photos: Int, edits: Int) {
        let (steps, problems) = try CatalogComparison.problemsOfTheSteps(from: given, in: folder)
        XCTAssertEqual(problems, [])

        let file = folder.appendingPathComponent("updated.sqlite")
        try cloneItem(given, to: file)
        let before = try DatabaseQueue(path: file.path).read { db in
            (photos: try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset") ?? 0,
             recipes: try Row.fetchAll(db, sql: "SELECT assetID, recipe FROM edit").map { ($0["assetID"] as Int64, $0["recipe"] as String) })
        }
        let catalog = try Catalog(path: file)
        XCTAssertEqual(try CatalogComparison.differencesToThisVersion(file), [])
        for (id, text) in before.recipes {
            // Read by this version, and written again: the version before can still read it, and nothing in it is another value.
            let recipe = try XCTUnwrap(catalog.edit(assetID: id), "edit \(id)")
            XCTAssertFalse(recipe.isIdentity && text.contains(where: { ("1"..."9").contains($0) }) && text.count > 200, "edit \(id) is empty now")
            let old = try values(Data(text.utf8)), new = try values(JSONEncoder().encode(recipe))
            for (key, value) in old {
                // Without a tone slider an edit of version 1 looks the same in version 2, so it became that before this update too.
                if key == ".version", value == "1.000000", !recipe.light.hasTone { continue }
                XCTAssertEqual(new[key], value, "edit \(id): \(key)")
            }
        }
        // Presets came with a step. Without a new step the catalog can have some already.
        if !steps.isEmpty { XCTAssertEqual(try catalog.presets(), []) }
        return (steps.count, before.photos, before.recipes.count)
    }

    /// Every value of a JSON text by its path. Numbers that differ less than a millionth are the same.
    private func values(_ json: Data) throws -> [String: String] {
        var found: [String: String] = [:]
        func add(_ value: Any, _ path: String) {
            switch value {
            case let object as [String: Any]: for (key, inner) in object { add(inner, "\(path).\(key)") }
            case let list as [Any]: for (index, inner) in list.enumerated() { add(inner, "\(path)[\(index)]") }
            case let number as NSNumber: found[path] = String(format: "%.6f", number.doubleValue)
            case is NSNull: break
            default: found[path] = "\(value)"
            }
        }
        add(try JSONSerialization.jsonObject(with: json), "")
        return found
    }
}
