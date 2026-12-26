import Foundation
import XCTest
@testable import RollIngest
import RollCore

final class CardIdentifierTests: XCTestCase {
    /// Builds a fake card root with `DCIM/<folder>/<name>` copies of the RW2 fixture.
    private func makeCard(folder: String = "100_PANA", names: [String]) throws -> MountedVolume {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        let root = try makeTemporaryDirectory(self)
        let dir = root.appendingPathComponent("DCIM/\(folder)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in names {
            try FileManager.default.copyItem(at: rw2, to: dir.appendingPathComponent(name))
        }
        return MountedVolume(url: root, name: "LUMIX", volumeUUID: nil, isRemovable: true)
    }

    func testIdentifiesLumixLayout() throws {
        let volume = try makeCard(names: ["P1000001.RW2"])
        let card = try XCTUnwrap(CardIdentifier.identify(volume))
        XCTAssertEqual(card.cameraModel, "DC-S5M2X")
        let serial = try XCTUnwrap(card.cameraSerial)
        XCTAssertFalse(serial.isEmpty)
        XCTAssertEqual(card.volume, volume)
    }

    func testRejectsOtherModels() throws {
        let volume = try makeCard(names: ["P1000001.RW2"])
        XCTAssertNil(CardIdentifier.identify(volume, allowedModels: ["DC-S5M2"]))
    }

    func testIdentifiesVideoOnlyLumixCard() throws {
        let clip = try Fixtures.require(Fixtures.hevcClip)
        let root = try makeTemporaryDirectory(self)
        let dir = root.appendingPathComponent("DCIM/101_PANA", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: clip, to: dir.appendingPathComponent("P1010001.MOV"))
        let volume = MountedVolume(url: root, name: "LUMIX", volumeUUID: nil, isRemovable: true)

        let card = try XCTUnwrap(CardIdentifier.identify(volume))
        XCTAssertEqual(card.cameraModel, "LUMIX")
        XCTAssertNil(card.cameraSerial)
        let files = try CardScanner.scan(card)
        XCTAssertEqual(files.map(\.relativePath), ["DCIM/101_PANA/P1010001.MOV"])
        XCTAssertEqual(files.first?.kind, .video)

        // With a list of models, video-only cards from other DCF folders (not `NNN_PANA`) are not accepted.
        let other = try makeTemporaryDirectory(self)
        let otherDir = other.appendingPathComponent("DCIM/100MSDCF", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: clip, to: otherDir.appendingPathComponent("P1000001.MP4"))
        XCTAssertNil(CardIdentifier.identify(
            MountedVolume(url: other, name: "OTHER", volumeUUID: nil, isRemovable: true), allowedModels: ["DC-S5M2X"]))
    }

    func testRejectsNonCameraVolume() throws {
        let root = try makeTemporaryDirectory(self)
        let dir = root.appendingPathComponent("DCIM/Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dir.appendingPathComponent("holiday.jpg"))
        let odd = root.appendingPathComponent("DCIM/100_PANA", isDirectory: true)
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: odd.appendingPathComponent("IMG_0001.HEIC"))
        let volume = MountedVolume(url: root, name: "USB", volumeUUID: nil, isRemovable: true)
        XCTAssertNil(CardIdentifier.identify(volume))

        let empty = try makeTemporaryDirectory(self)
        XCTAssertNil(CardIdentifier.identify(
            MountedVolume(url: empty, name: "Empty", volumeUUID: nil, isRemovable: false)))
    }

    func testScanBuildsStableQuickKeys() throws {
        let volume = try makeCard(names: ["P1000001.RW2", "P1000002.RW2"])
        let card = try XCTUnwrap(CardIdentifier.identify(volume))

        let first = try CardScanner.scan(card)
        let second = try CardScanner.scan(card)
        XCTAssertEqual(first.count, 2)
        XCTAssertEqual(first.map(\.quickKey), second.map(\.quickKey))
        XCTAssertNotEqual(first[0].quickKey, first[1].quickKey)

        let file = first[0]
        XCTAssertEqual(file.relativePath, "DCIM/100_PANA/P1000001.RW2")
        XCTAssertEqual(file.kind, .photo)
        XCTAssertEqual(file.byteSize, 38_865_408)
        XCTAssertNotNil(file.captureDate)
        XCTAssertEqual(file.quickKey, "\(card.cameraSerial ?? "")|2023-09-12T12:35:46|996|38865408|P1000001.RW2")
        XCTAssertEqual(first.map(\.url.lastPathComponent), ["P1000001.RW2", "P1000002.RW2"])
    }

    func testScanIncludesVideosAndSkipsForeignFiles() throws {
        let clip = try Fixtures.require(Fixtures.hevcClip)
        let volume = try makeCard(names: ["P1000001.RW2"])
        let dir = volume.url.appendingPathComponent("DCIM/100_PANA")
        try FileManager.default.copyItem(at: clip, to: dir.appendingPathComponent("P1000002.MOV"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("._P1000001.RW2"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        let card = try XCTUnwrap(CardIdentifier.identify(volume))

        let files = try CardScanner.scan(card)
        XCTAssertEqual(files.map(\.url.lastPathComponent).sorted(), ["P1000001.RW2", "P1000002.MOV"])
        let video = try XCTUnwrap(files.first { $0.kind == .video })
        XCTAssertNotNil(video.captureDate)
        XCTAssertTrue(video.quickKey.hasSuffix("|P1000002.MOV"))
    }

    func testMountedVolumesIncludesRoot() {
        let volumes = CardWatcher.mountedVolumes()
        XCTAssertFalse(volumes.isEmpty)
        XCTAssertTrue(volumes.contains { $0.url.path == "/" })
    }
}
