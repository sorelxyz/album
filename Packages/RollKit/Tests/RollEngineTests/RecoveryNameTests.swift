import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import XCTest

/// Folders and files on this Mac are named after ids and hashes. These also come from a cloud, where a name can be anything.
final class RecoveryNameTests: XCTestCase {
    static let noIDs = [
        "..", ".", "", "/", "a/b", "../../catalog", "r1", "0123456789ABCDEFGHJKMNPQRS", "0123456789abcdefghjkmnpqrst",
        "0123456789abcdefghjkmnpqr", "0123456789abcdefghijklmno1", "0123456789abcdefghjkmnpq é", "0123456789abcdefghjkmnp/..",
    ]

    func testOnlyTheFormOfAnIdIsAnId() {
        for id in Self.noIDs { XCTAssertFalse(RemoteID.isValid(id), id) }
        XCTAssertTrue(RemoteID.isValid("0123456789abcdefghjkmnpqrs"))
        for _ in 0..<200 {
            let id = RemoteID.make()
            XCTAssertTrue(RemoteID.isValid(id), id)
        }
        for byte in [UInt8.min, .max] { XCTAssertTrue(RemoteID.isValid(RemoteID.encode(Array(repeating: byte, count: 16)))) }
    }

    /// The library of an earlier version: every id in it, in its catalog and in its clouds, has the form.
    func testTheIdsOfAnEarlierVersionAreIds() throws {
        let old = try OldLibrary(self)
        let assets = try Catalog.openReadOnly(path: old.mac.config.catalogURL).allAssets()
        XCTAssertGreaterThan(assets.count, 8)
        for asset in assets { XCTAssertTrue(RemoteID.isValid(asset.remoteID), asset.remoteID) }
        for name in old.clouds.hot.names() where RemoteLayout.folder(ofRemoteKey: name) != nil {
            XCTAssertTrue(BackupListing.isPhoto(RemoteKeys.name(ofKey: name)), name)
        }
    }

    func testNoPathLeavesItsFolder() {
        let root = URL(fileURLWithPath: "/private/tmp/root", isDirectory: true)
        for name in Self.noIDs {
            let pair = StagingStore.StemPair(id: name, folder: "2025/06", directory: root)
            let files = [
                ImportPipeline.thumbnailURL(root: root, contentHash: name, tier: .small),
                LocalCopies.url(appSupport: root, contentHash: name, kind: .photo),
                LocalCopies.url(appSupport: root, contentHash: name, kind: .video),
                pair.originalFile, pair.sidecarFile, root.appendingPathComponent(Asset.fileName("..", id: name)),
            ]
            for file in files { XCTAssertTrue(root.isFolder(of: file), "\(name): \(file.path)") }
            XCTAssertNil(CacheManager.restoredFolder(name, in: root), name)
        }
        for path in ["/private/tmp/root", "/private/tmp/root/", "/private/tmp/root/a/..", "/private/tmp/root/..", "/private/tmp/rootless/a", "/"] {
            XCTAssertFalse(root.isFolder(of: URL(fileURLWithPath: path)), path)
        }
        XCTAssertTrue(root.isFolder(of: URL(fileURLWithPath: "/private/tmp/root/a/b")))
    }

    /// Objects with the names `...age` and `...json.age`, and a photo with such an id in a catalog copy: Album takes neither. It
    /// counts them as unknown files, and leaves the objects where they are.
    func testAnIdFromACloudIsNoPhoto() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let picture = try TestPictures.jpeg(seed: 700)
        var hasher = SHA256Hasher()
        hasher.update(picture)
        var asset = try old.asset("P1015.JPG")
        (asset.contentHash, asset.byteSize, asset.originalName) = (hasher.hex(), Int64(picture.count), "OUT.JPG")
        let recipients = [try old.daily.recipient]
        let original = try Age.encrypt(picture, recipients: recipients)
        let details = try Age.encrypt(Sidecar(asset: asset, collections: [], subjects: []).encoded(), recipients: recipients)
        let objects = ["2025/06/...age", "2025/06/...json.age"]
        for cloud in old.clouds.all { for (name, data) in zip(objects, [original, details]) { try data.write(to: cloud.file(name)) } }
        _ = try old.addCopy(minutesLater: 60) { queue in
            try queue.write { try $0.execute(sql: "UPDATE asset SET remoteID = '.' WHERE originalName = 'P1016.JPG'") }
        }

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        let assets = try engine.catalog.allAssets()
        XCTAssertEqual(assets.filter { !RemoteID.isValid($0.remoteID) }.map(\.originalName), [])
        XCTAssertFalse(assets.contains { $0.originalName == "OUT.JPG" })
        XCTAssertEqual(try engine.catalog.allJobs().filter { $0.assetID != nil && !BackupListing.isPhoto(RemoteKeys.name(ofKey: $0.remoteKey)) }, [])
        // P1016 comes back from its own objects, under its own name.
        XCTAssertEqual(try mac.names(), OldLibrary.names)
        XCTAssertEqual(try engine.catalog.libraryRow()?.unknownFiles, 2)
        let message = await engine.recoveryStatus().message
        XCTAssertEqual(message?.contains(Engine.unknownFilesMessage(2)), true, message ?? "no message")

        try await engine.deleteAssets(ids: assets.compactMap(\.id))
        let purge = try await engine.purgeDeleted(ids: nil)
        XCTAssertNil(purge.message)
        for file in [mac.config.catalogURL, mac.config.configURL] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), file.path)
        }
        for cloud in old.clouds.all { XCTAssertEqual(objects.flatMap { cloud.names($0) }, objects) }
    }

    /// Whatever the catalog of this Mac says: a purge removes nothing but the files of the photo.
    func testAPurgeStaysInItsFolders() async throws {
        let old = try OldLibrary(self)
        let engine = try await old.mac.open()
        try await old.mac.settle()
        let ids = try engine.catalog.allAssets().filter { $0.originalName.hasPrefix("P101") && $0.deletedAt == nil && $0.purgedAt == nil }.compactMap(\.id)
        XCTAssertGreaterThan(ids.count, 3)
        try await engine.catalog.database.write { db in
            for (id, name) in zip(ids, ["..", ".", "", "../../Library"]) {
                try db.execute(sql: "UPDATE asset SET remoteID = ?, contentHash = ? WHERE id = ?", arguments: [name, name, id])
            }
        }
        let support = old.mac.config.appSupport
        try FileManager.default.createDirectory(at: old.mac.config.restoredURL.appendingPathComponent("keep"), withIntermediateDirectories: true)
        let kept = Set(regularFiles(under: old.mac.root)).filter { !$0.contains("thumbs/") && !$0.contains("spool") && !$0.contains("editing/") }
        try await engine.deleteAssets(ids: Array(ids.prefix(4)))
        _ = try await engine.purgeDeleted(ids: Array(ids.prefix(4)))
        for folder in [support, old.mac.config.restoredURL.appendingPathComponent("keep"), old.mac.config.thumbsURL, old.mac.library] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), folder.path)
        }
        let photos = Set(try engine.catalog.allAssets().filter { ids.prefix(4).contains($0.id ?? 0) }.map(\.originalName))
        let gone = kept.subtracting(regularFiles(under: old.mac.root)).filter { name in !photos.contains { name.hasSuffix($0) } }
        XCTAssertEqual(gone.filter { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }, [])
    }
}
