import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
import XCTest

/// The Mac is gone, and the library comes back on a new one.
final class RecoveryRoundTripTests: XCTestCase {
    /// The whole round trip with `key`: the tables are the same except for paths and upload states, every original and every
    /// picture is there, and the clouds got nothing but the new library information and a catalog copy.
    private func roundTrip(_ key: (OldLibrary) -> RecoveryKey) async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let wanted = try LibraryContent.of(Catalog.openReadOnly(path: old.mac.config.catalogURL))
        let before = try old.clouds.all.map { try $0.objects() }
        try FileManager.default.removeItem(at: old.mac.root)

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let found = try await engine.findLibrary(key: key(old))
        XCTAssertEqual(found.macName, "Old Mac")
        XCTAssertFalse(found.needsBothKeys)
        let copy = try XCTUnwrap(found.copies.first)
        XCTAssertTrue(copy.isSuggested)
        XCTAssertEqual([copy.photos, copy.videos, copy.collections, copy.edits, copy.people], [7, 1, 2, 1, 1])
        XCTAssertEqual(copy.addedLater, 0)
        XCTAssertNil(copy.note)
        // Nothing has changed yet.
        let phase = await engine.recoveryStatus()
        XCTAssertEqual(phase, .idle)
        XCTAssertFalse(try engine.catalog.hasAssets())
        XCTAssertEqual(try mac.vault.dailyIdentity()?.bech32, nil)
        XCTAssertEqual(try old.clouds.all.map { try $0.objects() }, before)

        try await engine.recoverLibrary(foundID: found.id, copyID: copy.id)
        XCTAssertEqual(try mac.names(), OldLibrary.names)
        try await mac.settle()

        assertSame(try LibraryContent.of(engine.catalog), wanted)
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status, .idle)
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        // Each photo is on this Mac again with its own content, and with its pictures.
        for asset in try engine.catalog.allAssets() where asset.purgedAt == nil {
            let path = try XCTUnwrap(asset.localPath, asset.originalName)
            XCTAssertTrue(path.hasPrefix(mac.library.path), path)
            XCTAssertTrue(asset.localVerified)
            XCTAssertEqual(try sha256Hex(of: URL(fileURLWithPath: path)), asset.contentHash, asset.originalName)
            for tier in ThumbTier.allCases {
                let picture = ImportPipeline.thumbnailURL(root: mac.config.thumbsURL, contentHash: asset.contentHash, tier: tier)
                XCTAssertTrue(FileManager.default.fileExists(atPath: picture.path), "\(asset.originalName) \(tier)")
            }
        }
        XCTAssertNil(try mac.asset("P1014.JPG").localPath, "deleted for good")
        // The people have their pictures, made again from the photos.
        for person in try engine.catalog.people() {
            let face = try await engine.faceCropURL(faceID: XCTUnwrap(person.coverFaceID))
            XCTAssertTrue(FileManager.default.fileExists(atPath: face.path))
        }
        // Recently Deleted starts its 30 days again.
        let deletedAt = try XCTUnwrap(try mac.asset("P1013.JPG").deletedAt)
        XCTAssertLessThan(abs(deletedAt.timeIntervalSince(mac.clock.now())), 120)

        try await mac.wait("the first catalog copy of the new Mac") { try engine.catalog.newestCatalogCopy() != nil }
        try await mac.settle()
        for (cloud, objects) in zip(old.clouds.all, before) {
            let now = try cloud.objects()
            for (name, digest) in objects { XCTAssertEqual(now[name], digest, "\(cloud.id) \(name)") }
            var gained = Set(now.keys).subtracting(objects.keys)
            // Opened with the passphrase, this Mac cannot say what is in the copy for the paper key: it adds its own.
            let own = KeyObjects.paperCopy(recipient: try old.daily.recipient.bech32, number: 2)
            if case .passphrase = key(old) { XCTAssertNotNil(gained.remove(own), "\(gained)") }
            let others = gained.sorted()
            XCTAssertEqual(others.count, 2, "\(gained)")
            XCTAssertTrue(others.first?.hasPrefix("catalog/roll-") == true, "\(gained)")
            XCTAssertTrue(others.last?.hasPrefix("library/000002-") == true, "\(gained)")
            XCTAssertEqual(cloud.deletes, [])
        }
        let name = try XCTUnwrap(old.clouds.hot.names("library/").last)
        let information = try LibraryInformation.open(Data(contentsOf: old.clouds.hot.file(name)), remoteKey: name, daily: old.daily)
        XCTAssertEqual(information.activeMac.name, "New Mac")
        let first = try XCTUnwrap(old.clouds.hot.names("library/").first)
        XCTAssertEqual(
            information.libraryID,
            try LibraryInformation.open(Data(contentsOf: old.clouds.hot.file(first)), remoteKey: first, daily: old.daily).libraryID)

        // The settings hold the keys now, and a restart changes nothing.
        XCTAssertEqual(try mac.savedConfig().recipients, old.mac.config.recipients)
        XCTAssertEqual(try mac.vault.dailyIdentity()?.bech32, old.keys.daily)
        let again = try await mac.open()
        try await mac.settle()
        assertSame(try LibraryContent.of(again.catalog), wanted)
        await mac.quit()
        // No key that the user typed is anywhere on the Mac.
        for file in regularFiles(under: mac.root) {
            let data = try Data(contentsOf: mac.root.appendingPathComponent(file))
            XCTAssertNil(data.range(of: Data(old.keys.recovery.utf8)), file)
            XCTAssertNil(data.range(of: Data(old.keys.passphrase.utf8)), file)
        }
    }

    func testRoundTripWithThePassphrase() async throws { try await roundTrip(\.passphrase) }
    func testRoundTripWithThePaperKeyOnly() async throws { try await roundTrip(\.paperKey) }

    /// A backup that this version never touched: both keys, as before, and the same library.
    func testABackupWithoutTheNewObjectsAsksForBothKeys() async throws {
        let old = try OldLibrary(self)
        // Its two last copies are from the same second, and only one of them knows the last purge.
        for cloud in old.clouds.all { try cloud.remove("catalog/roll-20261224-213934-fa5h.sqlite.age") }
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        for key in [old.passphrase, old.paperKey] {
            do {
                _ = try await engine.findLibrary(key: key)
                XCTFail("one key is not enough")
            } catch {
                XCTAssertEqual(error as? EngineError, .bothKeysNeeded)
            }
        }
        let both = RecoveryKey.both(passphrase: old.keys.passphrase, paperKey: old.keys.recovery)
        let found = try await engine.findLibrary(key: both)
        XCTAssertTrue(found.needsBothKeys)
        try await mac.recover(both)
        try await mac.settle()
        XCTAssertEqual(try mac.names(), OldLibrary.names)
        XCTAssertEqual(try mac.savedConfig().recipients, old.mac.config.recipients)
        // From now on, one key is enough.
        try await mac.wait("the new objects") { old.clouds.all.allSatisfy { !$0.names(KeyObjects.paperPrefix).isEmpty } }
        await mac.quit()
        let next = try old.newMac(self, name: "Third Mac")
        try await next.open()
        try await next.recover(old.paperKey)
        XCTAssertEqual(try next.names(), OldLibrary.names)
    }

    func testWrongKeysOpenNothing() async throws {
        let old = try OldLibrary(self)
        try await old.update(copies: false)
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let other = AgeIdentity.generate().bech32
        for (key, expected) in [
            (.passphrase("wrong"), .passphraseDoesNotMatch), (.passphrase("  "), .emptyPassphrase),
            (.paperKey(other), .recoveryKeyDoesNotMatch), (.paperKey("AGE-SECRET-KEY-1NONSENSE"), .recoveryKeyDoesNotMatch),
            (.both(passphrase: old.keys.passphrase, paperKey: other), .recoveryKeyDoesNotMatch),
        ] as [(RecoveryKey, EngineError)] {
            do {
                _ = try await engine.findLibrary(key: key)
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? EngineError, expected)
            }
        }
        XCTAssertFalse(try engine.catalog.hasAssets())
        XCTAssertNil(try mac.vault.dailyIdentity())
        XCTAssertEqual(regularFiles(under: mac.appSupport.appendingPathComponent("recovery")), [])
    }
}
