import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import XCTest

/// The first start of this version with a library that is in use: it gains the migration (after a copy of the catalog),
/// the library information and the paper key's copy of the daily key. Nothing else changes, here or in a cloud.
final class RecoveryUpdateTests: XCTestCase {
    func testAnUpdateOnlyAddsTheTwoNewObjects() async throws {
        let old = try OldLibrary(self)
        let (mac, clouds) = (old.mac, old.clouds)
        let before = try clouds.all.map { try $0.objects() }
        let config = try Data(contentsOf: mac.config.configURL)
        let originals = try Self.files(mac.library)
        let rows = try Self.rows(mac)
        let content: [String: [String]]
        do {
            let queue = try DatabaseQueue(path: mac.config.catalogURL.path)
            content = try LibraryContent.of(queue)
            try queue.close()
        }

        try await mac.open()
        try await mac.settle()
        try await mac.wait("the new key object in both clouds") { clouds.all.allSatisfy { !$0.names("keys/recovery-daily-").isEmpty } }
        // Several rounds of the chores, then more days: Album looks through the clouds each day and starts again.
        try await Task.sleep(for: .seconds(2))
        for _ in 0..<2 {
            mac.clock.advance(days: 1.5)
            try await mac.open()
            try await mac.settle()
            try await Task.sleep(for: .seconds(1.5))
        }

        for (cloud, objects) in zip(clouds.all, before) {
            let now = try cloud.objects()
            for (name, digest) in objects { XCTAssertEqual(now[name], digest, "\(cloud.id) \(name)") }
            let gained = Set(now.keys).subtracting(objects.keys).sorted()
            XCTAssertEqual(gained.count, 2, "\(cloud.id) \(gained)")
            XCTAssertEqual(gained.first, "keys/recovery-daily-a7e90003.age")
            XCTAssertNotNil(gained.last?.wholeMatch(of: /library\/000001-[0-9a-z]{4}\.json\.age/), "\(gained)")
            XCTAssertEqual(cloud.uploads.sorted(), gained, "\(cloud.id): nothing else was sent")
            XCTAssertEqual(cloud.deletes, [], cloud.id)
        }
        XCTAssertEqual(try clouds.hot.objects().filter { $0.key.hasPrefix("library/") }, try clouds.cold.objects().filter { $0.key.hasPrefix("library/") })

        // This Mac: the same settings, originals and library; the catalog from before is next to the new one.
        XCTAssertEqual(try Data(contentsOf: mac.config.configURL), config)
        XCTAssertEqual(try Self.files(mac.library), originals)
        let last = try XCTUnwrap(mac.engine)
        assertSame(try LibraryContent.of(last.catalog), content)
        let copies = try FileManager.default.contentsOfDirectory(atPath: mac.appSupport.path).filter { $0.hasPrefix(SafetyCopies.prefix) }
        XCTAssertEqual(copies, ["catalog-before-\(Catalog.schemaVersion).sqlite"])
        let safety = try DatabaseQueue(path: mac.appSupport.appendingPathComponent(copies[0]).path)
        XCTAssertEqual(try Self.rows(safety), rows)
        XCTAssertEqual(rows["libraryInfo"], nil)
        // Every row of an upload is what it was; the new rows are the new objects.
        let jobs = try await last.catalog.database.read { try String.fetchAll($0, sql: Self.jobs) }
        let oldJobs = try await safety.read { try String.fetchAll($0, sql: Self.jobs) }
        XCTAssertEqual(jobs.filter { !$0.contains("|library/") && !$0.contains("|keys/recovery-daily-") }, oldJobs)
        XCTAssertEqual(jobs.count, oldJobs.count + 4)
    }

    func testTheInformationSaysWhichLibraryAndMacItIs() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let name = try XCTUnwrap(old.clouds.hot.names("library/").first)
        let information = try LibraryInformation.open(
            Data(contentsOf: old.clouds.hot.file(name)), remoteKey: name, daily: old.daily)
        XCTAssertEqual(information.number, 1)
        XCTAssertEqual(information.format, 1)
        XCTAssertEqual(information.requiredFormat, 1)
        XCTAssertEqual(information.dailyRecipient, try old.daily.recipient.bech32)
        XCTAssertEqual(information.recoveryRecipient, try AgeIdentity(bech32: old.keys.recovery).recipient.bech32)
        XCTAssertEqual(information.activeMac.name, "Old Mac")
        // The paper key opens it too, and alone gives the daily key.
        let recovery = try AgeIdentity(bech32: old.keys.recovery)
        XCTAssertNoThrow(try Age.decrypt(Data(contentsOf: old.clouds.hot.file(name)), identities: [recovery]))
        let paper = try Age.decrypt(
            Data(contentsOf: old.clouds.cold.file("keys/recovery-daily-a7e90003.age")), identities: [recovery])
        XCTAssertEqual(KeyObjects.identity(in: paper)?.bech32, old.keys.daily)
        // The hardware of the Mac is nowhere in the clouds, and the paper key is nowhere on the Mac.
        for file in regularFiles(under: old.mac.appSupport) {
            let data = try Data(contentsOf: old.mac.appSupport.appendingPathComponent(file))
            XCTAssertNil(data.range(of: Data(old.keys.recovery.utf8)), file)
            XCTAssertNil(data.range(of: Data(old.mac.hardware.utf8)), file)
        }
    }

    /// Without the copy of the old catalog there is no migration, and the next start tries again.
    func testNoMigrationWithoutItsCopy() async throws {
        let old = try OldLibrary(self)
        let before = try Self.rows(old.mac)
        // A folder in the place of the copy's work file: it cannot be written.
        let blocked = old.mac.appSupport.appendingPathComponent(
            "catalog-before-\(Catalog.schemaVersion).sqlite.partial/x", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: blocked.path) }
        do {
            _ = try await old.mac.open()
            XCTFail("the engine must not start")
        } catch {}
        XCTAssertEqual(try Self.rows(old.mac), before)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: blocked.path)
        try await old.mac.open()
        XCTAssertEqual(try old.mac.names(), OldLibrary.names)
    }

    func testTheLastThreeCopiesStay() throws {
        let catalog = try Catalog.inMemory()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for what in ["m1", "m2", "m2", "m3", "m4"] {
            try SafetyCopies.write(catalog, in: folder, before: what)
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(),
            ["catalog-before-m2-2.sqlite", "catalog-before-m3.sqlite", "catalog-before-m4.sqlite"])
    }

    /// The change of the catalog fails at each start: every start makes one more copy, and each of them can be of a catalog that
    /// is not the old one any more. The first one is the catalog before the update.
    func testManyStartsThatFailKeepTheFirstCopy() throws {
        let catalog = try Catalog.inMemory()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Catalog.schemaVersion
        func write(_ what: String) throws -> URL {
            Thread.sleep(forTimeInterval: 0.02)
            return try SafetyCopies.write(catalog, in: folder, before: what)
        }
        _ = try write("m1")
        let first = try write(now)
        try Data("the catalog before the update".utf8).write(to: first)
        for _ in 2...5 { _ = try write(now) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 3)
        XCTAssertEqual(try Data(contentsOf: first), Data("the catalog before the update".utf8))
        // "Use this Mac again" makes copies too.
        for _ in 1...3 { _ = try write("recovery") }
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(),
            ["catalog-before-\(now).sqlite", "catalog-before-recovery-2.sqlite", "catalog-before-recovery-3.sqlite"])
        XCTAssertEqual(try Data(contentsOf: first), Data("the catalog before the update".utf8))
    }

    /// The first information is written only when every place answered and has none.
    func testNoFirstInformationWhileAPlaceDoesNotAnswer() async throws {
        let old = try OldLibrary(self)
        old.clouds.cold.isDown = true
        let engine = try await old.mac.open()
        await engine.tendLibrary()
        XCTAssertEqual(old.clouds.hot.names("library/"), [], "nobody knows what cloud copy 2 has")
        old.clouds.cold.isDown = false
        await engine.tendLibrary()
        try await old.mac.settle()
        XCTAssertEqual(old.clouds.hot.names("library/").count, 1)
        XCTAssertEqual(old.clouds.hot.names("library/"), old.clouds.cold.names("library/"))
    }

    // MARK: - Helpers

    private static let jobs = """
        SELECT id || '|' || COALESCE(assetID, '') || '|' || role || '|' || destinationID || '|' || remoteKey || '|' || status || '|' || byteCount
          || '|' || sha256Hex || '|' || crc64 || '|' || localFile || '|' || updatedAt
        FROM uploadJob ORDER BY id
        """

    private static func files(_ folder: URL) throws -> [String: String] {
        try Dictionary(uniqueKeysWithValues: regularFiles(under: folder).map { ($0, try sha256Hex(of: folder.appendingPathComponent($0))) })
    }

    private static func rows(_ mac: TestMac) throws -> [String: [String]] {
        let queue = try DatabaseQueue(path: mac.config.catalogURL.path)
        defer { try? queue.close() }
        return try rows(queue)
    }

    private static func rows(_ queue: DatabaseQueue) throws -> [String: [String]] {
        try queue.read { db in
            var result: [String: [String]] = [:]
            for table in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name") {
                result[table] = try Row.fetchAll(db, sql: "SELECT * FROM \"\(table)\"").map(\.description).sorted()
            }
            return result
        }
    }
}
