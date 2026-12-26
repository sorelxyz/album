import Foundation
@testable import RollEngine
import RollSync
import XCTest

/// The S3 storage class: OVH Cold Archive (`DEEP_ARCHIVE`) exists only in Paris, so the class is a
/// setting, and the default is Infrequent Access (`STANDARD_IA`).
final class StorageClassTests: XCTestCase {
    func testDefaultsAgree() {
        XCTAssertEqual(DestinationSettings.defaultStorageClass, "STANDARD_IA")
        XCTAssertEqual(DestinationSettings.defaultStorageClass, S3Settings.defaultStorageClass)
    }

    func testEngineUsesTheSavedStorageClass() throws {
        let saved = DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.us-east-va.io.cloud.ovh.us", region: "us-east-va",
            bucket: "roll", accessKeyID: "k", storageClass: "STANDARD")
        let destination = try XCTUnwrap(Engine.defaultDestination(saved, "s") as? S3Destination)
        XCTAssertEqual(destination.settings.storageClass, "STANDARD")
    }

    func testEngineUsesTheDefaultWhenNoneIsSaved() throws {
        let saved = DestinationSettings(id: "cold", kind: .s3, bucket: "roll")
        let destination = try XCTUnwrap(Engine.defaultDestination(saved, "s") as? S3Destination)
        XCTAssertEqual(destination.settings.storageClass, "STANDARD_IA")
    }

    func testConfigWithoutStorageClassStillDecodes() throws {
        let json = #"{"id":"cold","kind":"s3","bucket":"roll"}"#
        let decoded = try JSONDecoder().decode(DestinationSettings.self, from: Data(json.utf8))
        XCTAssertNil(decoded.storageClass)

        var withClass = decoded
        withClass.storageClass = "DEEP_ARCHIVE"
        let roundTrip = try JSONDecoder().decode(DestinationSettings.self, from: JSONEncoder().encode(withClass))
        XCTAssertEqual(roundTrip.storageClass, "DEEP_ARCHIVE")
    }
}
