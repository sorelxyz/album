import Foundation
@testable import RollEngine
import RollSync
import XCTest

/// The saved settings: the config of the first releases keeps its meaning, and the new fields are optional.
final class StorageSettingsTests: XCTestCase {
    // MARK: - Cameras

    private func models(_ json: String) throws -> [String] {
        try JSONDecoder().decode(EngineConfig.self, from: Data("""
            {"appSupport": "file:///tmp/a/", "libraryRoot": "file:///tmp/l/"\(json)}
            """.utf8)).allowedCameraModels
    }

    /// The first releases saved their only camera; that is not a choice of the user.
    func testTheFormerDefaultCameraMeansAnyCamera() throws {
        XCTAssertEqual(try models(#", "allowedCameraModels": ["DC-S5M2X"]"#), [])
        XCTAssertEqual(try models(""), [])
        XCTAssertEqual(try models(#", "allowedCameraModels": []"#), [])
        XCTAssertEqual(try models(#", "allowedCameraModels": ["DC-S5M2X", "ILCE-7M4"]"#), ["DC-S5M2X", "ILCE-7M4"])
        XCTAssertEqual(try models(#", "allowedCameraModels": ["ILCE-7M4"]"#), ["ILCE-7M4"])
        XCTAssertEqual(EngineConfig.makeDefault().allowedCameraModels, [])
    }

    // MARK: - Places

    /// `config.json` as the releases before external drives wrote it (Hetzner Storage Box and OVHcloud), with other
    /// names.
    private static let firstReleases = """
        {
          "allowedCameraModels": ["DC-S5M2X"], "appSupport": "file:///tmp/a/", "libraryRoot": "file:///tmp/l/",
          "evictionEnabled": false, "keepLocalDays": 30, "localCacheBytes": 536870912000, "recipients": ["r1", "r2"],
          "uploadsPaused": false,
          "destinations": [
            {"id": "hot", "kind": "sftp", "host": "u1.your-storagebox.de", "port": 23, "username": "u1", "path": "roll",
             "hostKey": "ssh-ed25519 AAAA"},
            {"id": "cold", "kind": "s3", "endpoint": "https://s3.us-east-va.io.cloud.ovh.us", "region": "us-east-va",
             "bucket": "photos", "accessKeyID": "key", "storageClass": "STANDARD_IA"}
          ]
        }
        """

    func testTheConfigOfTheFirstReleasesBehavesAsBefore() throws {
        let config = try JSONDecoder().decode(EngineConfig.self, from: Data(Self.firstReleases.utf8))
        XCTAssertEqual(config.allowedCameraModels, [], "any camera")
        XCTAssertFalse(config.evictionEnabled)
        let hot = try XCTUnwrap(config.destinations.first), cold = try XCTUnwrap(config.destinations.last)
        XCTAssertEqual(hot, DestinationSettings(
            id: "hot", kind: .sftp, host: "u1.your-storagebox.de", port: 23, username: "u1", path: "roll",
            hostKey: "ssh-ed25519 AAAA"))
        XCTAssertEqual(cold, DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.us-east-va.io.cloud.ovh.us", region: "us-east-va",
            bucket: "photos", accessKeyID: "key", storageClass: "STANDARD_IA"))

        // The bucket has a lock: a delete needs the pasted key. The box has none.
        XCTAssertTrue(cold.needsDeleteKey)
        XCTAssertFalse(hot.needsDeleteKey)
        XCTAssertTrue(hot.isReadableAtOnce && cold.isReadableAtOnce)
        XCTAssertEqual([hot, cold].map(\.placeName), ["Cloud copy 1", "Cloud copy 2"])

        // The same servers, asked for checksums as before.
        let box = try XCTUnwrap(Engine.defaultDestination(hot, "pw") as? SFTPDestination)
        XCTAssertEqual(box.settings, SFTPSettings(
            host: "u1.your-storagebox.de", sftpPort: 23, sshPort: 23, username: "u1", rootPath: "roll",
            hostPublicKey: "ssh-ed25519 AAAA"))
        XCTAssertFalse(box.settings.verifiesByReading)
        let bucket = try XCTUnwrap(Engine.defaultDestination(cold, "pw") as? S3Destination)
        XCTAssertEqual(bucket.settings, S3Settings(
            endpoint: "https://s3.us-east-va.io.cloud.ovh.us", region: "us-east-va", bucket: "photos",
            accessKeyID: "key", storageClass: "STANDARD_IA"))

        // Saved again, it holds nothing that an older app would not know.
        let again = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        for field in ["volumeID", "volumeName", "deleteLock", "verifiesByReading", "refusesChecksums"] {
            XCTAssertFalse(again.contains(field), field)
        }
    }

    func testDeleteLock() {
        func s3(_ id: String, _ lock: Bool?) -> Bool {
            DestinationSettings(id: id, kind: .s3, deleteLock: lock).needsDeleteKey
        }
        XCTAssertTrue(s3("cold", nil), "saved before the field: the bucket counts as locked")
        XCTAssertFalse(s3("cold", false))
        XCTAssertTrue(s3("cold", true))
        XCTAssertFalse(s3("hot", nil))
        XCTAssertTrue(s3("hot", true))
        XCTAssertFalse(DestinationSettings(id: "cold", kind: .sftp).needsDeleteKey)
        XCTAssertFalse(DestinationSettings(id: "cold", kind: .local, volumeID: "U").needsDeleteKey)
    }

    func testArchiveClassesAreNotReadableAtOnce() {
        for (storageClass, readable) in [
            ("DEEP_ARCHIVE", false), ("GLACIER", false), ("GLACIER_IR", true), ("STANDARD", true), ("STANDARD_IA", true),
        ] {
            XCTAssertEqual(
                DestinationSettings(id: "cold", kind: .s3, storageClass: storageClass).isReadableAtOnce, readable, storageClass)
        }
        XCTAssertTrue(DestinationSettings(id: "cold", kind: .s3).isReadableAtOnce)
        XCTAssertTrue(DestinationSettings(id: "hot", kind: .local, volumeID: "U").isReadableAtOnce)
    }

    func testPlaceNames() {
        let drive = DestinationSettings(id: "cold", kind: .local, path: "Album Backup", volumeID: "U", volumeName: "Photos")
        let bucket = DestinationSettings(id: "hot", kind: .s3)
        XCTAssertEqual(drive.placeName, "Drive copy 2")
        XCTAssertEqual(bucket.placeName, "Cloud copy 1")
        XCTAssertEqual(DestinationSettings(id: "nas", kind: .sftp).placeName, "nas")
        XCTAssertEqual([bucket, drive].placeName("cold"), "Drive copy 2")
        XCTAssertEqual([bucket].placeName("cold"), "Cloud copy 2", "a place that is not set up yet")
    }

    /// What a server cannot do is saved, crosses to the helper, and reaches the code that talks to it.
    func testABucketThatRefusesChecksumsIsRemembered() throws {
        var bucket = DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.example.test", region: "r", bucket: "b", accessKeyID: "k",
            deleteLock: false, refusesChecksums: true)
        XCTAssertEqual(try JSONDecoder().decode(DestinationSettings.self, from: JSONEncoder().encode(bucket)), bucket)
        var made = try XCTUnwrap(Engine.defaultDestination(bucket, "pw") as? S3Destination)
        XCTAssertTrue(made.settings.refusesChecksums && made.settings.confirmsDeletes)
        // A place with a lock deletes as before.
        bucket.deleteLock = nil
        bucket.refusesChecksums = nil
        made = try XCTUnwrap(Engine.defaultDestination(bucket, "pw") as? S3Destination)
        XCTAssertFalse(made.settings.refusesChecksums || made.settings.confirmsDeletes)
    }

    func testADriveCrossesToTheHelperAndBack() throws {
        let drive = DestinationSettings(
            id: "hot", kind: .local, path: "Album Backup", volumeID: "U", volumeName: "Photos", deleteLock: false,
            verifiesByReading: true)
        XCTAssertEqual(try JSONDecoder().decode(DestinationSettings.self, from: JSONEncoder().encode(drive)), drive)
        var moved = drive
        moved.volumeID = "V"
        XCTAssertFalse(moved.sameLocation(as: drive), "another drive with the same folder is another place")
        moved = drive
        moved.volumeName = "Renamed"
        moved.deleteLock = nil
        moved.verifiesByReading = nil
        XCTAssertTrue(moved.sameLocation(as: drive))
    }
}
