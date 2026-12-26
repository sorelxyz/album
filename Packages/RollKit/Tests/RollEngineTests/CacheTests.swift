import Foundation
import GRDB
import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import XCTest

final class CacheTests: XCTestCase {
    private let service = "app.roll.keys.enginetests.\(UUID().uuidString)"

    override func tearDown() {
        try? KeyVault(service: service, useDataProtectionKeychain: false).delete(account: KeyVault.dailyIdentityAccount)
        super.tearDown()
    }

    func testEvictedOriginalIsRestoredAndVerified() async throws {
        let h = try EngineHarness(self)
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        try vault.storeDailyIdentity(h.daily)
        let engine = try h.makeEngine(keyVault: vault)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        let localPath = try XCTUnwrap(asset.localPath)

        try h.takeAwayOriginal(asset, engine)

        let restored = try await engine.originalURL(assetID: asset.id!)
        XCTAssertEqual(try sha256Hex(of: restored), asset.contentHash)
        // Back into its place in the library folder, and the catalog knows it.
        XCTAssertEqual(restored.standardizedFileURL.path, URL(fileURLWithPath: localPath).standardizedFileURL.path)
        let back = try XCTUnwrap(engine.catalog.asset(id: asset.id!))
        XCTAssertEqual(back.localPath, restored.path)
        XCTAssertTrue(back.localVerified)
        XCTAssertNotNil(back.lastUsedAt)
    }

    /// Two windows want the same original: one download, one file.
    func testOneDownloadForTwo() async throws {
        let h = try EngineHarness(self)
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        try vault.storeDailyIdentity(h.daily)
        let engine = try h.makeEngine(keyVault: vault)
        try await h.importCard(try h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        try h.takeAwayOriginal(asset, engine)
        async let first = engine.originalURL(assetID: asset.id!)
        async let second = engine.originalURL(assetID: asset.id!)
        let urls = try await [first, second]
        XCTAssertEqual(urls[0], urls[1])
        XCTAssertEqual(regularFiles(under: h.library).filter { !$0.contains(".DS_Store") }.count, 1)
    }

    /// Another file has the name now: it stays, and the original comes back next to it.
    func testAFileOfTheUserIsNotReplaced() async throws {
        let h = try EngineHarness(self)
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        try vault.storeDailyIdentity(h.daily)
        let engine = try h.makeEngine(keyVault: vault)
        try await h.importCard(try h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        try h.takeAwayOriginal(asset, engine)
        let taken = URL(fileURLWithPath: try XCTUnwrap(asset.localPath))
        try Data("mine".utf8).write(to: taken)
        let restored = try await engine.originalURL(assetID: asset.id!)
        XCTAssertEqual(try sha256Hex(of: restored), asset.contentHash)
        XCTAssertNotEqual(restored.path, taken.path)
        XCTAssertEqual(try Data(contentsOf: taken), Data("mine".utf8))
    }

    func testRestoreRefusesWrongContent() async throws {
        let h = try EngineHarness(self)
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        try vault.storeDailyIdentity(h.daily)
        let engine = try h.makeEngine(keyVault: vault)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        try h.takeAwayOriginal(asset, engine)

        // Replace the hot and cold objects with a valid age file of other content.
        let other = try Age.encrypt(Data("not the photo".utf8), recipients: [h.daily.recipient])
        for root in [h.hot, h.cold] {
            let key = try XCTUnwrap(regularFiles(under: root).first { $0.hasSuffix("\(asset.remoteID).age") })
            try other.write(to: root.appendingPathComponent(key))
        }
        do {
            _ = try await engine.originalURL(assetID: asset.id!)
            XCTFail("a restored file with the wrong hash must not be returned")
        } catch {}
    }

    // MARK: - Restored copies

    /// An engine with one photo that is only in the cloud, and a copy of it in `restored`, as an earlier version left it.
    private func makeRestored() async throws -> (engine: Engine, asset: Asset, file: URL, restored: URL) {
        let h = try EngineHarness(self)
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        try vault.storeDailyIdentity(h.daily)
        let engine = try h.makeEngine(keyVault: vault)
        try await h.importCard(try h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        let restored = h.appSupport.appendingPathComponent("restored", isDirectory: true)
        let folder = restored.appendingPathComponent(asset.remoteID, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(asset.originalName)
        try FileManager.default.copyItem(atPath: try XCTUnwrap(asset.localPath), toPath: file.path)
        try h.takeAwayOriginal(asset, engine)
        return (engine, asset, file, restored)
    }

    private func age(_ folder: URL, days: Double) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-days * 86_400)], ofItemAtPath: folder.path)
    }

    func testARestoredCopyGoesADayAfterItsLastUse() async throws {
        let (engine, asset, file, restored) = try await makeRestored()
        let folder = file.deletingLastPathComponent()
        let cache = await engine.cache

        try age(folder, days: 0.9)
        XCTAssertEqual(try cache.removeUnusedRestoredCopies(), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        // It is taken before the cloud is asked, and starts the day again.
        try age(folder, days: 3)
        let back = try await engine.originalURL(assetID: asset.id!)
        XCTAssertEqual(try sha256Hex(of: back), asset.contentHash)
        XCTAssertNotEqual(back.path, file.path, "it is in the library folder again")
        XCTAssertEqual(try cache.removeUnusedRestoredCopies(), 0)

        try age(folder, days: 1.1)
        XCTAssertEqual(try cache.removeUnusedRestoredCopies(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: restored.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: back.path))
    }

    func testOnlyRestoredCopiesOfCloudOriginalsGo() async throws {
        let (engine, _, file, restored) = try await makeRestored()
        let files = FileManager.default
        let folder = file.deletingLastPathComponent()
        let cache = await engine.cache
        let outside = restored.deletingLastPathComponent().appendingPathComponent("outside", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)
        let elsewhere = outside.appendingPathComponent("P1000001.RW2")
        try files.copyItem(at: file, to: elsewhere)

        // Beside the copy: another file, a changed file, and a link to the same bytes elsewhere.
        let note = folder.appendingPathComponent("note.txt")
        try Data("mine".utf8).write(to: note)
        let changed = folder.appendingPathComponent("changed.RW2")
        try Data("edited".utf8).write(to: changed)
        let link = folder.appendingPathComponent("link.RW2")
        try files.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        // Beside the folder: one with a name the catalog does not know, a loose file, and a linked folder.
        let unknown = restored.appendingPathComponent("unknown", isDirectory: true)
        try files.createDirectory(at: unknown, withIntermediateDirectories: true)
        try files.copyItem(at: file, to: unknown.appendingPathComponent("P1000001.RW2"))
        let loose = restored.appendingPathComponent("P1000001.RW2")
        try files.copyItem(at: file, to: loose)
        try age(unknown, days: 9)
        try age(folder, days: 9)

        XCTAssertEqual(try cache.removeUnusedRestoredCopies(), 1)
        XCTAssertFalse(files.fileExists(atPath: file.path))
        for url in [note, changed, link, unknown.appendingPathComponent("P1000001.RW2"), loose, elsewhere] {
            XCTAssertTrue(files.fileExists(atPath: url.path), url.lastPathComponent)
        }
    }

    func testALinkedFolderIsLeftAlone() async throws {
        let (engine, asset, file, restored) = try await makeRestored()
        let files = FileManager.default
        let cache = await engine.cache
        // The photo's folder is a link to a folder outside `restored`.
        let outside = restored.deletingLastPathComponent().appendingPathComponent("outside", isDirectory: true)
        try files.moveItem(at: file.deletingLastPathComponent(), to: outside)
        try files.createSymbolicLink(at: restored.appendingPathComponent(asset.remoteID), withDestinationURL: outside)
        try age(outside, days: 9)
        XCTAssertEqual(try cache.removeUnusedRestoredCopies(), 0)

        // `restored` itself is a link.
        let moved = restored.deletingLastPathComponent().appendingPathComponent("moved", isDirectory: true)
        try files.removeItem(at: restored.appendingPathComponent(asset.remoteID))
        try files.moveItem(at: outside, to: restored.appendingPathComponent(asset.remoteID))
        try files.moveItem(at: restored, to: moved)
        try files.createSymbolicLink(at: restored, withDestinationURL: moved)
        try age(moved.appendingPathComponent(asset.remoteID), days: 9)
        XCTAssertEqual(try cache.removeUnusedRestoredCopies(), 0)
        XCTAssertTrue(files.fileExists(atPath: moved.appendingPathComponent(asset.remoteID)
            .appendingPathComponent(file.lastPathComponent).path))
    }

    func testACopyStaysWhileNoCloudCopyIsVerified() async throws {
        let (engine, asset, file, _) = try await makeRestored()
        try await engine.catalog.database.write { db in
            try db.execute(sql: "UPDATE uploadJob SET status = 'pending' WHERE assetID = ?", arguments: [asset.id!])
        }
        try age(file.deletingLastPathComponent(), days: 9)
        let cache = await engine.cache
        XCTAssertEqual(try cache.removeUnusedRestoredCopies(), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }
}
