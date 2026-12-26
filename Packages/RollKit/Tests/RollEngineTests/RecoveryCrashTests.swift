import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import Synchronization
import XCTest

/// Album stops at any moment of a recovery: the next start is before it or after it, never between.
final class RecoveryCrashTests: XCTestCase {
    /// The disk of the Mac and the clouds, as they are at one moment.
    private struct Image {
        var step: RecoveryStep
        var folder: URL
        var hasKeys: Bool
    }

    private final class Images: Sendable {
        let all = Mutex<[Image]>([])
        let engine = Mutex<Engine?>(nil)
    }

    private struct Stopped: Error {}

    /// Two photos on the new Mac from before its keys, one of them with an edit: a stop must not lose them either.
    private func prepare() async throws -> (old: OldLibrary, mac: TestMac, before: [String: [String]]) {
        let old = try OldLibrary(self)
        try await old.update()
        // A file that nobody can read: the user is told, whenever Album stops.
        try Data(repeating: 7, count: 5000).write(to: old.clouds.hot.file("2025/06/0123456789abcdefghjkmnpq.age"))
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.add(TestPictures.files(["LATER1.JPG", "LATER2.JPG"], in: old.clouds.root.appendingPathComponent("drop")))
        var recipe = EditRecipe()
        recipe.light.exposure = 0.2
        try await engine.saveEdit(assetID: mac.id("LATER1.JPG"), recipe: recipe)
        return (old, mac, try LibraryContent.of(engine.catalog))
    }

    private func restore(_ image: Image, mac: TestMac, old: OldLibrary) async throws {
        await mac.quit()
        for (name, folder) in [("mac", mac.root), ("hot", old.clouds.hot.folder), ("cold", old.clouds.cold.folder)] {
            try FileManager.default.removeItem(at: folder)
            try FileManager.default.copyItem(at: image.folder.appendingPathComponent(name), to: folder)
        }
        if image.hasKeys {
            try mac.vault.storeDailyIdentity(old.daily)
        } else {
            try mac.vault.delete(account: KeyVault.dailyIdentityAccount)
        }
    }

    func testAStopAtEveryStepIsBeforeOrAfter() async throws {
        let (old, mac, before) = try await prepare()
        let images = Images()
        let root = old.clouds.root.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (macRoot, clouds, vault) = (mac.root, old.clouds, mac.vault)
        let engine = try await mac.open { hooks in
            hooks.recoveryStep = { step in
                guard let engine = images.engine.withLock({ $0 }) else { return }
                // Nothing writes to the catalog while its files are copied.
                try await engine.catalog.database.barrierWriteWithoutTransaction { _ in
                    try images.all.withLock { all in
                        guard all.count(where: { $0.step == step }) < 2 else { return }
                        let folder = root.appendingPathComponent("\(all.count)", isDirectory: true)
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        for (name, source) in [("mac", macRoot), ("hot", clouds.hot.folder), ("cold", clouds.cold.folder)] {
                            try Self.copy(source, to: folder.appendingPathComponent(name))
                        }
                        all.append(Image(step: step, folder: folder, hasKeys: try vault.dailyIdentity() != nil))
                    }
                }
            }
        }
        images.engine.withLock { $0 = engine }
        try await mac.recover(old.passphrase)
        try await mac.settle()
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        let wanted = try LibraryContent.of(engine.catalog)
        XCTAssertEqual(wanted["photos"]?.count, 12)
        let objects = try old.clouds.all.map { try $0.objects().filter { $0.key.hasPrefix("20") } }

        let taken = images.all.withLock { $0 }
        XCTAssertEqual(Set(taken.map(\.step)), Set(RecoveryStep.allCases).subtracting([.copyStored]), "every step was seen")
        for image in taken {
            try await restore(image, mac: mac, old: old)
            let again = try await mac.open()
            let isBefore = [.copied, .cleared, .listed, .matched, .merged, .prepared, .keysStored, .replacing].contains(image.step)
            if isBefore {
                assertSame(try LibraryContent.of(again.catalog), before)
                let setup = await again.setupState()
                XCTAssertFalse(setup.hasKeys, "\(image.step)")
                XCTAssertEqual(setup.destinations.count, 2, "\(image.step): the storage settings stay")
                for name in ["LATER1.JPG", "LATER2.JPG"] {
                    let path = try XCTUnwrap(try mac.asset(name).localPath)
                    XCTAssertTrue(FileManager.default.fileExists(atPath: path), "\(image.step)")
                }
                // Nothing of it reached a cloud, and it can start again.
                try await mac.recover(old.passphrase)
            }
            XCTAssertEqual(try mac.names(), (OldLibrary.names + ["LATER1.JPG", "LATER2.JPG"]).sorted(), "\(image.step)")
            try await mac.settle()
            try await mac.wait("a library that is safe after \(image.step)") { await again.status().health == .safe }
            Self.assertSameLibrary(try LibraryContent.of(again.catalog), wanted, "\(image.step)")
            let message = await again.recoveryStatus().message
            XCTAssertEqual(message, Engine.unknownFilesMessage(1), "\(image.step)")
            for asset in try again.catalog.allAssets() where asset.purgedAt == nil {
                let path = try XCTUnwrap(asset.localPath, "\(image.step) \(asset.originalName)")
                XCTAssertEqual(try sha256Hex(of: URL(fileURLWithPath: path)), asset.contentHash, "\(image.step) \(asset.originalName)")
            }
            let setup = await again.setupState()
            XCTAssertTrue(setup.hasKeys, "\(image.step)")
            // The originals of the backup are what they were, and no photo was sent twice.
            for (cloud, all) in zip(old.clouds.all, objects) {
                let now = try cloud.objects().filter { $0.key.hasPrefix("20") }
                XCTAssertEqual(now.count, all.count, "\(image.step) \(cloud.id)")
                XCTAssertEqual(cloud.deletes, [], "\(image.step)")
            }
            XCTAssertEqual(regularFiles(under: mac.appSupport.appendingPathComponent("recovery")), [], "\(image.step)")
        }
    }

    /// An error in place of a stop: this Mac is as it was, and the same search can be used once more.
    func testAnErrorAtEveryStepLeavesTheMacAsItWas() async throws {
        let (old, mac, before) = try await prepare()
        let failing = Mutex<RecoveryStep?>(nil)
        let engine = try await mac.open { hooks in
            hooks.recoveryStep = { step in if failing.withLock({ $0 }) == step { throw Stopped() } }
        }
        let found = try await engine.findLibrary(key: old.paperKey)
        let clouds = try old.clouds.all.map { try $0.objects() }
        for step in [RecoveryStep.copied, .cleared, .listed, .matched, .merged, .prepared, .keysStored, .replacing] {
            failing.withLock { $0 = step }
            do {
                try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
                XCTFail("expected the error of \(step)")
            } catch { XCTAssertTrue(error is Stopped, "\(error)") }
            assertSame(try LibraryContent.of(engine.catalog), before)
            let status = await engine.recoveryStatus()
            XCTAssertEqual(status, .idle)
            XCTAssertEqual(try old.clouds.all.map { try $0.objects() }, clouds, "\(step)")
        }
        // After the library is in place there is no way back: it stays, and the same call finishes the rest.
        failing.withLock { $0 = .replaced }
        do {
            try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
            XCTFail("expected an error")
        } catch { XCTAssertTrue(error is Stopped, "\(error)") }
        XCTAssertEqual(try mac.names(), (OldLibrary.names + ["LATER1.JPG", "LATER2.JPG"]).sorted())
        failing.withLock { $0 = nil }
        try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
        try await mac.settle()
        XCTAssertEqual(try mac.names(), (OldLibrary.names + ["LATER1.JPG", "LATER2.JPG"]).sorted())
        XCTAssertEqual(try engine.catalog.collections(assetID: mac.id("P1010.JPG")), ["Lisbon"])
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        for cloud in old.clouds.all { XCTAssertEqual(cloud.uploads.filter { $0.hasPrefix("2025/06/") }.count, 4, "LATER1 and LATER2 once") }
    }

    /// Everything except the dates that a new run makes: the import time of details files and the names of new objects.
    private static func assertSameLibrary(_ content: [String: [String]], _ wanted: [String: [String]], _ step: String) {
        for (table, lines) in wanted {
            guard table == "photos" else {
                XCTAssertEqual(content[table], lines, "\(step) \(table)")
                continue
            }
            // Photos that only this Mac had get a new name in the clouds in each run.
            func known(_ lines: [String]?) -> [String] { (lines ?? []).filter { !$0.contains("LATER") } }
            XCTAssertEqual(known(content[table]), known(lines), "\(step) \(table)")
            XCTAssertEqual(content[table]?.count, lines.count, "\(step) \(table)")
        }
    }

    /// Copies a folder in which uploads and downloads go on. A file that is renamed or removed meanwhile is not in the
    /// image: the catalog does not change while it is made, so it does not say that the file is there.
    private static func copy(_ source: URL, to target: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        for name in (try? files.contentsOfDirectory(atPath: source.path)) ?? [] {
            let (from, to) = (source.appendingPathComponent(name), target.appendingPathComponent(name))
            var isFolder: ObjCBool = false
            guard files.fileExists(atPath: from.path, isDirectory: &isFolder) else { continue }
            if isFolder.boolValue {
                try copy(from, to: to)
            } else {
                do { try files.copyItem(at: from, to: to) } catch where !files.fileExists(atPath: from.path) {
                    try? files.removeItem(at: to)
                }
            }
        }
    }
}
