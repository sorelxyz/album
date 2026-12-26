import CoreGraphics
@testable import RollCrypto
import Foundation
import GRDB
@testable import RollCore
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// The final fix wave of Milestone 2: snapshot fingerprint, purge clean-up and pause.
final class FinalFixTests: XCTestCase {
    // MARK: - Snapshot fingerprint (I1)

    /// Edits, faces, hidden people and covers are in the snapshot, so a change to any of them alone (a day without
    /// imports) must make the next daily snapshot run.
    func testEditAloneChangesTheSnapshotFingerprint() throws {
        let catalog = try Catalog.inMemory()
        let asset = try catalog.insertAsset(Self.asset("a"), subjects: [], collections: []).id!
        let other = try catalog.insertAsset(Self.asset("b"), subjects: [], collections: []).id!
        // The engine compares with the fingerprint of the last snapshot: each step must differ from the one before.
        var last = try catalog.snapshotFingerprint()
        func expectChange(_ what: String) throws {
            let fingerprint = try catalog.snapshotFingerprint()
            XCTAssertNotEqual(fingerprint, last, "the fingerprint did not change after: \(what)")
            last = fingerprint
        }

        var recipe = EditRecipe()
        recipe.light.exposure = 1
        try catalog.saveEdit(assetID: asset, recipe: recipe, now: Date(timeIntervalSince1970: 1_000))
        try expectChange("a new edit")
        recipe.light.exposure = 1.5
        try catalog.saveEdit(assetID: asset, recipe: recipe, now: Date(timeIntervalSince1970: 2_000))
        try expectChange("a changed edit")
        try catalog.deleteEdit(assetID: asset)
        try expectChange("a reverted edit")

        let box = CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        let faces = try catalog.saveFaces(
            assetID: asset, faces: [NewFace(rect: box, quality: 0.4, embedding: [1, 0], personID: nil)], scannedAt: Date())
        try expectChange("a face")
        let person = try XCTUnwrap(faces.first?.personID)
        try catalog.setPersonHidden(id: person, hidden: true)
        try expectChange("a hidden person")
        try catalog.saveFaces(
            assetID: other, faces: [NewFace(rect: box, quality: 0.9, embedding: [1, 0], personID: person)], scannedAt: Date())
        try expectChange("a second face with a better cover")
        try catalog.database.write { db in
            try db.execute(sql: "UPDATE person SET coverFaceID = ? WHERE id = ?", arguments: [faces[0].id, person])
        }
        try expectChange("a new cover face")
    }

    /// A new Mac can only stop the links that the last copy of the catalog knows. Without a link nothing is added, so the
    /// update to the version with links makes no extra copy.
    func testALinkChangesTheSnapshotFingerprint() throws {
        let catalog = try Catalog.inMemory()
        let photo = try catalog.insertAsset(Self.asset("a"), subjects: [], collections: ["Ski"]).id!
        let album = try XCTUnwrap(try catalog.albumForSharing(name: "Ski"))
        let without = try catalog.snapshotFingerprint()
        var last = without
        func expectChange(_ what: String) throws {
            let fingerprint = try catalog.snapshotFingerprint()
            XCTAssertNotEqual(fingerprint, last, "the fingerprint did not change after: \(what)")
            last = fingerprint
        }
        _ = try catalog.insertShare(
            ShareRecord(
                id: "s", collectionID: album.id, title: "Ski", createdAt: Date(timeIntervalSince1970: 1_000), allowsRAW: false,
                hasPassword: false, linkKey: Data([1]), salt: Data([2]), shareKey: Data([3]), endpoint: "https://s3.example.test",
                region: "r", bucket: "shares", publicAddress: "https://shares.s3.example.test"),
            items: [ShareItemRecord(shareID: "s", assetID: photo, position: 0, source: "o")])
        try expectChange("a new link")
        try catalog.insertShareFile(ShareFileRecord(
            id: "f", shareID: "s", assetID: photo, role: .preview, source: "o", width: 1, height: 1, bytes: 1))
        try expectChange("a file of the link")
        try catalog.markShareFileStored(id: "f")
        try expectChange("a stored file")
        try catalog.requestShareStop(id: "s")
        try expectChange("a link that is being stopped")
        try catalog.deleteShare(id: "s")
        XCTAssertEqual(try catalog.snapshotFingerprint(), without)
    }

    // MARK: - Purge removes faces, people links and edits (M4)

    func testPurgeRemovesFacesPeopleAndEditsOfThePurgedAsset() async throws {
        let h = try EngineHarness(self)
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        var hooks = EngineTestHooks(policyFactory: neverPause, idlePoll: .milliseconds(100))
        hooks.trashItem = { try trash.trash($0) }
        let engine = try Engine(
            config: h.config, keyVault: KeyVault(service: "app.roll.keys.enginetests", useDataProtectionKeychain: false),
            destinationFactory: { settings, _ in
                LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            }, clock: Date.init, watchCards: false, testHooks: hooks)
        addTeardownBlock { await engine.stop() }
        Task { await engine.start() }
        let card = try Self.distinctCard(h, names: ["P1000001.RW2", "P1000002.RW2"])
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        let assets = try catalog.search(SearchQuery())
        let gone = try XCTUnwrap(assets.first { $0.originalName == "P1000001.RW2" }?.id)
        let kept = try XCTUnwrap(assets.first { $0.originalName == "P1000002.RW2" }?.id)

        // Nora: a face on each photo, her cover on the photo that goes. Ben: a face only on that photo.
        let box = CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        let goneFaces = try catalog.saveFaces(assetID: gone, faces: [
            NewFace(rect: box, quality: 0.9, embedding: [1, 0], personID: nil),
            NewFace(rect: box, quality: 0.5, embedding: [0, 1], personID: nil),
        ], scannedAt: Date())
        let nora = try XCTUnwrap(goneFaces[0].personID)
        let ben = try XCTUnwrap(goneFaces[1].personID)
        let keptFaces = try catalog.saveFaces(
            assetID: kept, faces: [NewFace(rect: box, quality: 0.3, embedding: [1, 0], personID: nora)], scannedAt: Date())
        _ = try catalog.renameOrMergePerson(id: nora, name: "Nora")
        XCTAssertEqual(try catalog.coverFaceIDs(personIDs: [nora]), [goneFaces[0].id])
        var recipe = EditRecipe()
        recipe.light.exposure = 1
        try catalog.setEdit(assetID: gone, recipe: recipe, now: Date(), markThumbnailsStale: true)
        let thumbs = h.config.thumbsURL
        for face in goneFaces + keptFaces {
            let url = FaceScanner.cropFile(thumbsRoot: thumbs, faceID: face.id)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("jpeg".utf8).write(to: url)
        }

        try await engine.deleteAssets(ids: [gone])
        let result = try await engine.purgeDeleted(ids: [gone])
        XCTAssertEqual(result.purged, 1)

        XCTAssertTrue(try catalog.faces(assetID: gone).isEmpty, "the purged asset's faces are gone")
        XCTAssertEqual(try catalog.faces(personID: nora).map(\.id), keptFaces.map(\.id))
        XCTAssertEqual(try catalog.coverFaceIDs(personIDs: [nora]), [keptFaces[0].id], "Nora's cover moves to a kept face")
        let links = try await catalog.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assetPerson WHERE assetID = ?", arguments: [gone]) ?? -1
        }
        XCTAssertEqual(links, 0, "no assetPerson rows of the purged asset")
        let benExists = try await catalog.database.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM person WHERE id = ?)", arguments: [ben])
        }
        XCTAssertEqual(benExists, false, "an unnamed person with no face left is removed")
        XCTAssertNil(try catalog.edit(assetID: gone), "the edit row is gone")
        XCTAssertFalse(try catalog.staleThumbnailAssetIDs().contains(gone))
        for face in goneFaces {
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: FaceScanner.cropFile(thumbsRoot: thumbs, faceID: face.id).path), "face crop \(face.id) is removed")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: FaceScanner.cropFile(thumbsRoot: thumbs, faceID: keptFaces[0].id).path))
        XCTAssertEqual(try catalog.search(SearchQuery(text: "Nora")).compactMap(\.id), [kept])
    }

    // MARK: - Pause cancels the transfer in flight (M5)

    func testPauseCancelsTheTransferInFlightAndResumeContinuesIt() async throws {
        let h = try EngineHarness(self)
        let gate = ResumableGateDestination.Shared()
        let engine = try h.makeEngine(destination: { settings, _ in
            let local = LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            return settings.id == "hot" ? ResumableGateDestination(inner: local, shared: gate) : local
        })
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        func hotOriginal() throws -> UploadJob? {
            try catalog.allJobs().first { $0.destinationID == "hot" && $0.role == .original }
        }
        try await h.wait("the hot upload to start and save its resume state") {
            let saved = try hotOriginal()?.resumeState != nil
            return gate.started && saved
        }

        try await engine.setUploadsPaused(true)
        try await h.wait(timeout: 10, "the paused transfer to stop") { gate.cancelled }
        try await h.wait(timeout: 10, "the job to wait again") { try hotOriginal()?.status == .pending }
        let paused = try XCTUnwrap(try hotOriginal())
        XCTAssertNotNil(paused.resumeState, "the pause keeps the resume state")
        XCTAssertNil(paused.lastError, "a pause is not an error")
        XCTAssertEqual(gate.calls, 1)

        try await engine.setUploadsPaused(false)
        try await h.wait("the resumed job to verify") { try hotOriginal()?.status == .verified }
        XCTAssertEqual(gate.calls, 2)
        XCTAssertEqual(gate.resumedWith, Data("half".utf8), "Resume continues from the saved state")
    }

    // MARK: - Helpers

    /// A card whose files all have different content (one extra byte per file after the first).
    static func distinctCard(_ h: EngineHarness, names: [String]) throws -> MountedVolume {
        let card = try h.makeCard(names: names)
        for (index, name) in names.enumerated() where index > 0 {
            let handle = try FileHandle(forWritingTo: card.url.appendingPathComponent("DCIM/100_PANA/\(name)"))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(repeating: UInt8(index), count: 1))
            try handle.close()
        }
        return card
    }

    static func asset(_ hash: String) -> Asset {
        Asset(
            contentHash: hash, originalName: "P\(hash).RW2", kind: .photo, captureDate: Date(timeIntervalSince1970: 0),
            byteSize: 1, remoteID: "r" + hash)
    }
}

/// The first upload of an original saves resume state, reports progress and then waits until it is cancelled;
/// its next upload (with resume state) and every other upload go through `inner`.
final class ResumableGateDestination: Destination {
    struct Counts {
        var gatedKey: String?
        var started = false
        var cancelled = false
        /// Upload calls for the gated key.
        var calls = 0
        var resumedWith: Data?
    }

    final class Shared: Sendable {
        private let state = Mutex(Counts())
        var started: Bool { state.withLock { $0.started } }
        var cancelled: Bool { state.withLock { $0.cancelled } }
        var calls: Int { state.withLock { $0.calls } }
        var resumedWith: Data? { state.withLock { $0.resumedWith } }
        func change<T>(_ body: (inout Counts) -> T) -> T { state.withLock { body(&$0) } }
    }

    let id: String
    let inner: any Destination
    let shared: Shared

    init(inner: any Destination, shared: Shared) {
        id = inner.id
        self.inner = inner
        self.shared = shared
    }

    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        let gate = shared.change { counts -> Bool in
            let original = r.key.hasSuffix(".age") && !r.key.hasPrefix("catalog/") && !r.key.hasPrefix("keys/")
                && !r.key.hasSuffix(".json.age")
            if counts.gatedKey == nil, original { counts.gatedKey = r.key }
            guard counts.gatedKey == r.key else { return false }
            counts.calls += 1
            if let resume { counts.resumedWith = resume }
            return resume == nil && counts.calls == 1
        }
        guard gate else {
            try await inner.upload(r, resume: nil, saveResume: saveResume, progress: progress)
            return
        }
        try await saveResume(Data("half".utf8))
        progress(TransferProgress(bytesDone: r.byteCount / 2, bytesTotal: r.byteCount))
        shared.change { $0.started = true }
        do {
            while true {
                try await Task.sleep(for: .milliseconds(50))
                progress(TransferProgress(bytesDone: r.byteCount / 2, bytesTotal: r.byteCount))
            }
        } catch {
            shared.change { $0.cancelled = true }
            throw error
        }
    }

    func verify(_ r: UploadRequest) async throws -> Bool { try await inner.verify(r) }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await inner.download(key: key, to: url, progress: progress)
    }
    func list(prefix: String) async throws -> [RemoteObject] { try await inner.list(prefix: prefix) }
    func checkConnection() async throws { try await inner.checkConnection() }
    func delete(key: String) async throws { try await inner.delete(key: key) }
}
