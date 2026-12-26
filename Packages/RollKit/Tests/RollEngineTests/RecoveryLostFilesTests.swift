import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// The daily look: a place can lose a file after it was checked, and its list can be wrong.
final class RecoveryLostFilesTests: XCTestCase {
    /// The original and the details file of a photo at a place, as the catalog says it; empty without a complete pair.
    private func pair(_ mac: TestMac, _ asset: Asset, _ cloud: TestCloud) throws -> [UploadJob] {
        let jobs = try XCTUnwrap(mac.engine).catalog.jobs(assetID: XCTUnwrap(asset.id)).filter { $0.status == .verified }
        return StagingStore.completePair(jobs, destination: cloud.id) ?? []
    }

    private func assertComplete(_ mac: TestMac, _ asset: Asset, file: StaticString = #filePath, line: UInt = #line) throws {
        for cloud in mac.clouds.all {
            let rows = try pair(mac, asset, cloud)
            XCTAssertEqual(rows.count, 2, "\(asset.originalName) in \(cloud.id)", file: file, line: line)
            for row in rows {
                XCTAssertEqual(try sha256Hex(of: cloud.file(row.remoteKey)), row.sha256Hex, "\(asset.originalName) in \(cloud.id)", file: file, line: line)
            }
        }
    }

    /// One file is gone, two are cut off, and one is only missing in the list. The first three photos go up again from their
    /// originals. The damaged files stay as they are.
    func testALostFileGoesUpAgain() async throws {
        let old = try OldLibrary(self), mac = old.mac, clouds = old.clouds
        try await old.update()
        let engine = try await mac.open()
        try await mac.settle()
        let (gone, cut, noDetails, hidden) = try (mac.asset("P1010.JPG"), mac.asset("P1011.JPG"), mac.asset("P1012.JPG"), mac.asset("P1015.JPG"))
        try clouds.hot.remove(RemoteKeys.original(gone))
        try clouds.cold.cut(RemoteKeys.original(cut))
        try clouds.cold.cut(RemoteKeys.sidecar(noDetails))
        let name = RemoteKeys.original(hidden)
        clouds.hot.hideFromLists { $0 == name }
        clouds.all.forEach { $0.forgetLog() }
        try await engine.lookForNewPhotos()
        try await mac.settle()
        for asset in [gone, cut, noDetails, hidden] { try assertComplete(mac, asset) }
        XCTAssertEqual(try pair(mac, hidden, clouds.hot).map(\.remoteKey).sorted(), [name, RemoteKeys.sidecar(hidden)].sorted())
        XCTAssertEqual(clouds.hot.uploads.filter { $0.hasPrefix("20") }.count, 2)
        XCTAssertEqual(clouds.cold.uploads.filter { $0.hasPrefix("20") }.count, 4)
        XCTAssertEqual(try Data(contentsOf: clouds.cold.file(RemoteKeys.original(cut))).count, 10)
        XCTAssertEqual(clouds.all.flatMap(\.deletes), [])
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)

        // The next look finds nothing to do.
        clouds.all.forEach { $0.forgetLog() }
        try await engine.lookForNewPhotos()
        try await mac.settle()
        XCTAssertEqual(clouds.all.flatMap(\.uploads).filter { $0.hasPrefix("20") }, [])
    }

    /// A list without the photos is no proof, and neither is a place that stops to answer after its list.
    func testAListAloneChangesNothing() async throws {
        let old = try OldLibrary(self), mac = old.mac, clouds = old.clouds
        try await old.update()
        let engine = try await mac.open()
        try await mac.settle()
        let before = try engine.catalog.allJobs().filter { $0.assetID != nil }.map { "\($0.destinationID) \($0.remoteKey) \($0.status)" }.sorted()
        let gone = try mac.asset("P1010.JPG")
        try clouds.hot.remove(RemoteKeys.original(gone))
        for cloud in clouds.all {
            cloud.hideFromLists { $0.hasPrefix("2025/") }
            cloud.refuseChecks { _ in true }
        }
        try await engine.lookForNewPhotos()
        try await mac.settle()
        func rows() throws -> [String] {
            try engine.catalog.allJobs().filter { $0.assetID != nil }.map { "\($0.destinationID) \($0.remoteKey) \($0.status)" }.sorted()
        }
        XCTAssertEqual(try rows(), before)
        // The place answers at the look of the next day.
        for cloud in clouds.all { cloud.refuseChecks(nil) }
        mac.clock.advance(days: 1.1)
        await engine.tendLibrary()
        try await mac.wait("the lost photo") { try self.pair(mac, gone, clouds.hot).first?.remoteKey.isEmpty == false }
        try await mac.settle()
        try assertComplete(mac, gone)
        XCTAssertEqual(try rows().filter { $0.hasSuffix("retired") }.count, before.filter { $0.hasSuffix("retired") }.count + 1)
        XCTAssertEqual(clouds.all.flatMap(\.deletes), [])
    }

    /// The files that a new Mac reads first: the copies of the daily key, the library information and the saved copies of the library. A
    /// place that lost them gets them again, under the same names, and then opens alone with each key.
    func testLostKeyFilesGoUpAgain() async throws {
        let old = try OldLibrary(self), mac = old.mac, cold = old.clouds.cold
        try await old.update()
        let engine = try await mac.open()
        try await mac.settle()
        let small = cold.names("keys/") + cold.names("library/")
        XCTAssertEqual(small.count, 3)
        // The list alone is no proof.
        cold.hideFromLists { $0.hasPrefix("keys/") || $0.hasPrefix("library/") }
        cold.forgetLog()
        try await engine.lookForNewPhotos()
        try await mac.settle()
        XCTAssertEqual(cold.uploads, [])
        cold.hideFromLists(nil)

        let before = try cold.objects()
        for name in small + cold.names("catalog/") { try cold.remove(name) }
        // Paused: nothing goes up.
        try await engine.setUploadsPaused(true)
        try await engine.lookForNewPhotos()
        XCTAssertEqual(try engine.catalog.allJobs().filter(\.isOpen), [])
        try await engine.setUploadsPaused(false)
        try await engine.lookForNewPhotos()
        try await mac.settle()
        for name in small { XCTAssertEqual(try sha256Hex(of: cold.file(name)), before[name], name) }
        XCTAssertEqual(cold.names("catalog/").count, 1)
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
        XCTAssertEqual(old.clouds.all.flatMap(\.deletes), [])
        // The next look finds nothing to do.
        cold.forgetLog()
        try await engine.lookForNewPhotos()
        try await mac.settle()
        XCTAssertEqual(cold.uploads, [])
        await mac.quit()

        for key in [old.passphrase, old.paperKey] {
            let new = try await old.newMac(self, name: "New Mac", places: ["cold"]).open()
            let found = try await new.findLibrary(key: key)
            XCTAssertFalse(found.needsBothKeys)
            await new.stop()
        }
    }

    /// Another Mac changed the passphrase and took the copy for the old one away. That is no loss: the old passphrase stays out.
    func testAReplacedPassphraseStaysAway() async throws {
        let old = try OldLibrary(self), mac = old.mac, cold = old.clouds.cold
        try await old.update()
        let engine = try await mac.open()
        try await mac.settle()
        let recipient = try XCTUnwrap(mac.config.recipients.first)
        let first = KeyObjects.passphraseCopy(recipient: recipient, number: 1)
        try FileManager.default.moveItem(at: cold.file(first), to: cold.file(KeyObjects.passphraseCopy(recipient: recipient, number: 2)))
        cold.forgetLog()
        try await engine.lookForNewPhotos()
        try await mac.settle()
        XCTAssertEqual(cold.uploads, [])
        XCTAssertFalse(cold.names("keys/").contains(first))
    }

    /// The original is not on this Mac. The other place still has it: it comes from there. When no place has it, Album says so.
    func testALostFileWithoutAnOriginalHere() async throws {
        let old = try OldLibrary(self), mac = old.mac, clouds = old.clouds
        try await old.update()
        let engine = try await mac.open()
        try await mac.settle()
        let (elsewhere, nowhere) = try (mac.asset("P1010.JPG"), mac.asset("P1011.JPG"))
        for asset in [elsewhere, nowhere] {
            try FileManager.default.removeItem(atPath: XCTUnwrap(asset.localPath))
            let id = asset.id
            try await engine.catalog.database.write {
                try $0.execute(sql: "UPDATE asset SET localPath = NULL, localVerified = 0 WHERE id = ?", arguments: [id])
            }
        }
        try clouds.hot.remove(RemoteKeys.original(elsewhere))
        for cloud in clouds.all { try cloud.remove(RemoteKeys.original(nowhere)) }
        try await engine.lookForNewPhotos()
        try await mac.wait("the photo in both places") { try clouds.all.allSatisfy { try self.pair(mac, elsewhere, $0).count == 2 } }
        try assertComplete(mac, elsewhere)
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status.waiting.map(\.name), ["P1011.JPG"])
        XCTAssertEqual(status.waiting.map(\.reason), [.missing])
        let block = await engine.spaceBlock()
        XCTAssertEqual(block, .photosWait)
        XCTAssertEqual(clouds.all.flatMap(\.deletes), [])
    }

    /// The user moves the backup to another folder on the server and says so in the settings, while the daily look still waits for
    /// a list. The connection to the old folder says "no" for every file, and that is no news about the new one.
    func testAPlaceThatMovesDuringTheLookLosesNothing() async throws {
        let old = try OldLibrary(self), mac = old.mac, clouds = old.clouds
        try await old.update()
        let moves = Mutex(0), listedOld = Atomic(0)
        mac.wrap = { inner in
            guard inner.id == "hot" else { return inner }
            let made = moves.withLock { $0 }
            return OldFolder(inner: inner, isEmpty: { moves.withLock { $0 } > made }, listed: { listedOld.add(1, ordering: .relaxed) })
        }
        let engine = try await mac.open()
        try await mac.settle()
        func rows() throws -> [String] {
            // The rows of a deleted photo change with every move.
            let photos = try engine.catalog.allAssets().filter { $0.deletedAt == nil && $0.purgedAt == nil }.compactMap(\.id)
            return try photos.flatMap { try engine.catalog.jobs(assetID: $0) }.filter { $0.destinationID == "hot" }
                .map { "\($0.remoteKey) \($0.status)" }.sorted()
        }
        let before = try rows()
        clouds.all.forEach { $0.forgetLog() }
        moves.withLock { $0 += 1 }
        clouds.cold.hangs = true
        let look = Task { try await engine.lookForNewPhotos() }
        try await mac.wait("the lists") { listedOld.load(ordering: .relaxed) > 0 && clouds.cold.hung > 0 }
        var place = try XCTUnwrap(mac.savedConfig().destinations.first { $0.id == "hot" })
        place.path = "/moved"
        try await engine.saveDestination(place, secret: nil)
        try await mac.wait("the files in the new folder") { try rows() == before }
        clouds.cold.hangs = false
        try await look.value
        XCTAssertEqual(try rows(), before)
        try await mac.settle()
        XCTAssertEqual(clouds.hot.uploads.filter { $0.hasPrefix("20") }, [])
    }
}

/// The connection to a folder that the files left. The server is there, and so is the folder.
private struct OldFolder: Destination, RootChecking {
    let inner: any Destination
    let isEmpty: @Sendable () -> Bool
    let listed: @Sendable () -> Void
    var id: String { inner.id }

    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress)
    }
    func verify(_ r: UploadRequest) async throws -> Bool { if isEmpty() { false } else { try await inner.verify(r) } }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await inner.download(key: key, to: url, progress: progress)
    }
    func list(prefix: String) async throws -> [RemoteObject] {
        guard isEmpty() else { return try await inner.list(prefix: prefix) }
        listed()
        return []
    }
    func rootExists() async throws -> Bool { true }
    func checkConnection() async throws { try await inner.checkConnection() }
    func delete(key: String) async throws { try await inner.delete(key: key) }
}
