import Foundation
import XCTest
@testable import RollIngest
import RollCore

/// Every file on the card that Roll does not import is counted, and a folder that cannot be read
/// fails the scan (final review I4).
final class OtherFilesTests: XCTestCase {
    private var locked: [URL] = []

    override func tearDown() {
        for url in locked { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
        super.tearDown()
    }

    private func makeCard() throws -> (MountedVolume, URL) {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        let root = try makeTemporaryDirectory(self)
        let dir = root.appendingPathComponent("DCIM/100_PANA", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: rw2, to: dir.appendingPathComponent("P1000001.RW2"))
        return (MountedVolume(url: root, name: "LUMIX", volumeUUID: nil, isRemovable: true), root)
    }

    private func write(_ root: URL, _ relative: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }

    private func lock(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        locked.append(url)
    }

    func testOtherFilesAreCountedAndSystemFilesAreNot() throws {
        let (volume, root) = try makeCard()
        let others = [
            "DCIM/100_PANA/P1000001.XMP",
            "DCIM/100_PANA/notes.txt",
            "DCIM/Holiday/P1000009.RW2",
            "DCIM/README",
            "PRIVATE/AVCHD/BDMV/STREAM/00000.MTS",
            "AD_LUMIX/DCIM/x.dat",
            "top.jpg",
        ]
        let ignored = [
            ".Spotlight-V100/Store-V2/x", ".Trashes/501/old.RW2", ".fseventsd/0001", ".TemporaryItems/t",
            "System Volume Information/IndexerVolumeGuid", "MISC/IDX.DAT", ".DS_Store", "DCIM/.DS_Store",
            "DCIM/100_PANA/._P1000001.RW2", "._top.jpg", ".metadata_never_index", ".VolumeIcon.icns",
        ]
        for path in others + ignored { try write(root, path) }
        let card = try XCTUnwrap(CardIdentifier.identify(volume))

        XCTAssertEqual(try CardScanner.otherFiles(card), others.sorted())
        XCTAssertEqual(try CardScanner.scan(card).map(\.relativePath), ["DCIM/100_PANA/P1000001.RW2"])
    }

    func testACardWithOnlyMediaHasNoOtherFiles() throws {
        let (volume, _) = try makeCard()
        let card = try XCTUnwrap(CardIdentifier.identify(volume))
        XCTAssertEqual(try CardScanner.otherFiles(card), [])
    }

    func testAnUnreadableDCFFolderFailsTheScan() throws {
        let (volume, root) = try makeCard()
        try write(root, "DCIM/101_PANA/P1010001.RW2")
        let card = try XCTUnwrap(CardIdentifier.identify(volume))
        try lock(root.appendingPathComponent("DCIM/101_PANA"))

        XCTAssertThrowsError(try CardScanner.scan(card))
        XCTAssertThrowsError(try CardScanner.otherFiles(card))
    }

    func testAnUnreadableOtherFolderFailsTheCount() throws {
        let (volume, root) = try makeCard()
        try write(root, "PRIVATE/AVCHD/00000.MTS")
        let card = try XCTUnwrap(CardIdentifier.identify(volume))
        try lock(root.appendingPathComponent("PRIVATE"))

        XCTAssertThrowsError(try CardScanner.otherFiles(card))
        // An unreadable system folder is never read.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("PRIVATE").path)
        try write(root, ".Spotlight-V100/Store-V2/x")
        try lock(root.appendingPathComponent(".Spotlight-V100"))
        XCTAssertEqual(try CardScanner.otherFiles(card), ["PRIVATE/AVCHD/00000.MTS"])
    }
}
