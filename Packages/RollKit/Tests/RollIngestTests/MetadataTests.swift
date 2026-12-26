import Foundation
import XCTest
@testable import RollIngest
import RollCore

final class MetadataTests: XCTestCase {
    func testReadsRW2Fields() async throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let meta = try await MetadataReader.read(url, kind: .photo)

        XCTAssertEqual(meta.cameraModel, "DC-S5M2X")
        XCTAssertNotNil(meta.lensModel)
        XCTAssertEqual(meta.lensModel, meta.lensModel?.trimmingCharacters(in: .whitespaces))
        XCTAssertGreaterThan(meta.focalLength ?? 0, 0)
        XCTAssertGreaterThan(meta.iso ?? 0, 0)
        XCTAssertNotNil(meta.aperture)
        XCTAssertNotNil(meta.shutterSeconds)
        XCTAssertNotNil(meta.cameraSerial)
        let offset = try XCTUnwrap(meta.timeZoneOffsetSeconds)
        XCTAssertEqual(offset, -8 * 3600)
        XCTAssertEqual(meta.pixelWidth, 6000)
        XCTAssertEqual(meta.pixelHeight, 4000)
        // 2023:09:12 12:35:46.996 at -08:00 is 20:35:46.996 UTC.
        XCTAssertEqual(meta.captureDate.timeIntervalSince1970, 1_694_550_946.996, accuracy: 0.001)
    }

    func testReadsVideoDuration() async throws {
        let url = try Fixtures.require(Fixtures.hevcClip)
        let meta = try await MetadataReader.read(url, kind: .video)
        XCTAssertEqual(meta.durationSeconds ?? 0, 3, accuracy: 0.2)
        XCTAssertGreaterThan(meta.pixelWidth ?? 0, 0)
        XCTAssertGreaterThan(meta.pixelHeight ?? 0, 0)
        XCTAssertNil(meta.iso)
    }

    func testFallsBackToModificationDate() async throws {
        let tmp = try makeTemporaryDirectory(self)
        let url = tmp.appendingPathComponent("broken.JPG")
        try Data("not an image".utf8).write(to: url)
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        let meta = try await MetadataReader.read(url, kind: .photo)
        XCTAssertEqual(meta.captureDate, date)
        XCTAssertNil(meta.cameraModel)
    }
}
