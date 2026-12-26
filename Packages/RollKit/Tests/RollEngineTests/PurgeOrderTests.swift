import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import XCTest

/// A purge deletes in a cloud only what a catalog copy in a cloud already knows, and there is no copy of an empty catalog.
final class PurgeOrderTests: XCTestCase {
    private func openCopy(_ name: String, in cloud: TestCloud, old: OldLibrary) throws -> Catalog {
        let file = old.clouds.root.appendingPathComponent("opened-\(UUID().uuidString).sqlite")
        try Age.decrypt(file: cloud.file(name), to: file, identities: [old.daily])
        return try Catalog.openReadOnly(path: file)
    }

    func testCloudCopyOneWaitsForACatalogCopy() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("catalog/") } }
        let asset = try old.mac.asset("P1012.JPG")
        let id = try XCTUnwrap(asset.id)
        try await engine.deleteAssets(ids: [id])
        let result = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(result.purged, 1)
        XCTAssertNil(try old.mac.asset("P1012.JPG").localPath)
        // Whatever runs now, the cloud keeps the photo: the newest copy there still shows it.
        await engine.tendLibrary()
        _ = try await engine.purgeDeleted(ids: nil)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(old.clouds.hot.deletes, [])
        XCTAssertEqual(old.clouds.hot.names(RemoteKeys.original(asset)).count, 1)

        // One cloud is enough, whichever it is.
        old.clouds.cold.holdUploads(nil)
        try await old.mac.wait("the end of the hot copy") { old.clouds.hot.names(RemoteKeys.original(asset)).isEmpty }
        let newest = try XCTUnwrap(old.clouds.cold.names("catalog/").last)
        let copy = try openCopy(newest, in: old.clouds.cold, old: old)
        XCTAssertNotNil(try copy.asset(id: id)?.purgedAt, "the copy that is there knows the purge")
        XCTAssertEqual(Set(old.clouds.hot.deletes), [RemoteKeys.original(asset), RemoteKeys.sidecar(asset)])
        XCTAssertEqual(old.clouds.cold.deletes, [])
    }

    func testCloudCopyTwoWaitsForACatalogCopyToo() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open { hooks in
            hooks.removalDestination = { settings, _, _ in old.clouds[settings.id].connect() }
        }
        try await old.mac.settle()
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("catalog/") } }
        let asset = try old.mac.asset("P1012.JPG")
        try await engine.deleteAssets(ids: [XCTUnwrap(asset.id)])
        _ = try await engine.purgeDeleted(ids: [XCTUnwrap(asset.id)])
        old.mac.clock.advance(days: 9)
        var result = try await engine.removeFromOVH(accessKeyID: "K", secret: "S")
        XCTAssertEqual(result.removed, 2, "only what the copies of the old version know")
        XCTAssertTrue(result.message?.contains("wait until a new copy of your library data is in the cloud") == true, result.message ?? "")
        XCTAssertFalse(old.clouds.cold.deletes.contains(RemoteKeys.original(asset)))

        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        try await old.mac.wait("a copy that knows it") {
            let known = try engine.catalog.lastDeletionInACloud()
            return try engine.catalog.pendingRemoteDeletions(destinationIDs: ["cold"]).allSatisfy { ($0.id ?? .max) <= known }
        }
        result = try await engine.removeFromOVH(accessKeyID: "K", secret: "S")
        XCTAssertEqual(result.removed, 2, "\(result)")
        XCTAssertTrue(old.clouds.cold.names(RemoteKeys.original(asset)).isEmpty)
    }

    // MARK: - No copy of an empty catalog

    func testNoCopyOfAnEmptyCatalog() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let catalog = try Catalog(path: folder.appendingPathComponent("catalog.sqlite"))
        let staging = folder.appendingPathComponent("staging", isDirectory: true)
        let backup = CatalogBackup(catalog: catalog, staging: StagingStore(directory: staging, catalog: catalog), clock: { Date() })
        XCTAssertNil(try backup.run(recipients: [AgeIdentity.generate().recipient], destinationIDs: ["hot"]))
        XCTAssertEqual(try catalog.allJobs(), [])
    }

    /// Today's way to connect a backup restores the keys only. The Mac then has no photos, and it must not say that this is
    /// the library, nor that it is the active Mac.
    func testAMacWithOnlyTheKeysWritesNothing() async throws {
        try await restoreOnlyTheKeys(isUpdated: true)
    }

    /// The same with a backup that does not say which Mac is active.
    func testAMacWithOnlyTheKeysOfAnOldBackupWritesNothing() async throws {
        try await restoreOnlyTheKeys(isUpdated: false)
    }

    private func restoreOnlyTheKeys(isUpdated: Bool) async throws {
        let old = try OldLibrary(self)
        if isUpdated {
            try await old.update()
        } else {
            // Its two last copies are from the same second, and only one of them knows the last purge.
            for cloud in old.clouds.all { try cloud.remove("catalog/roll-20261224-213934-fa5h.sqlite.age") }
        }
        let before = try old.clouds.all.map { try $0.objects() }
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await engine.restoreKeys(passphrase: old.keys.passphrase, recoveryIdentity: old.keys.recovery)
        await engine.tendLibrary()
        try await engine.runCatalogBackup()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(try old.clouds.all.map { try $0.objects() }, before)
        // Also after its first photo: its catalog is not the library of the backup.
        try await mac.add(TestPictures.files(["FIRST.JPG"], in: old.clouds.root.appendingPathComponent("drop")))
        try await mac.settle()
        await engine.tendLibrary()
        try await engine.runCatalogBackup()
        try await Task.sleep(for: .seconds(1))
        for (cloud, objects) in zip(old.clouds.all, before) {
            XCTAssertEqual(cloud.names("catalog/"), objects.keys.filter { $0.hasPrefix("catalog/") }.sorted())
            XCTAssertEqual(cloud.names("library/"), objects.keys.filter { $0.hasPrefix("library/") }.sorted())
        }
        // The whole library can still come, and that photo stays.
        try await mac.recover(isUpdated ? old.paperKey : .both(passphrase: old.keys.passphrase, paperKey: old.keys.recovery))
        try await mac.settle()
        XCTAssertEqual(try mac.names(), (OldLibrary.names + ["FIRST.JPG"]).sorted())
    }
}
