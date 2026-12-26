import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import RollCore
import UniformTypeIdentifiers
import XCTest
@testable import RollIngest

/// Import cancel and drag-in at the ingest level: a cancelled copy leaves nothing behind, and dropped files and
/// folders are sorted into supported and unsupported files.
final class ImportCancelIngestTests: XCTestCase {
    // MARK: - Cancelled copy

    func testCancelledCopyRemovesThePartialAndThrows() throws {
        let tmp = try makeTemporaryDirectory(self)
        let source = tmp.appendingPathComponent("big.bin")
        // Three copier blocks, so the copy asks more than once.
        try Data(repeating: 7, count: VerifiedCopier.blockSize * 2 + 100).write(to: source)
        let destDir = tmp.appendingPathComponent("dest", isDirectory: true)
        var asked = 0

        XCTAssertThrowsError(try VerifiedCopier.copy(
            from: source, toDirectory: destDir, fileName: "big.bin", progress: { _ in },
            isCancelled: {
                asked += 1
                return asked > 1
            })
        ) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destDir.path), [])
    }

    func testCopyThatIsNeverCancelledFinishes() throws {
        let tmp = try makeTemporaryDirectory(self)
        let source = tmp.appendingPathComponent("small.bin")
        try Data(repeating: 1, count: 1000).write(to: source)
        let destDir = tmp.appendingPathComponent("dest", isDirectory: true)
        let result = try VerifiedCopier.copy(
            from: source, toDirectory: destDir, fileName: "small.bin", progress: { _ in }, isCancelled: { false })
        XCTAssertEqual(result.byteCount, 1000)
    }

    func testSHA256OfAFile() throws {
        let tmp = try makeTemporaryDirectory(self)
        let source = tmp.appendingPathComponent("a.bin")
        try Data("roll".utf8).write(to: source)
        let (hash, count) = try VerifiedCopier.sha256(of: source)
        XCTAssertEqual(hash, SHA256.hash(data: Data("roll".utf8)).map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(count, 4)
        // A cancelled hash stops.
        XCTAssertThrowsError(try VerifiedCopier.sha256(of: source, isCancelled: { true })) { error in
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    // MARK: - Dropped files

    func testDroppedFoldersAreSortedIntoSupportedAndUnsupportedFiles() throws {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        let mov = try Fixtures.require(Fixtures.hevcClip)
        let mp4 = try Fixtures.require(Fixtures.h264Clip)
        let tmp = try makeTemporaryDirectory(self)
        let folder = tmp.appendingPathComponent("Trip", isDirectory: true)
        let sub = folder.appendingPathComponent("Day 2", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: rw2, to: folder.appendingPathComponent("a.rw2"))
        try FileManager.default.copyItem(at: mov, to: sub.appendingPathComponent("clip.MOV"))
        try Self.writeJPEG(to: sub.appendingPathComponent("b.jpeg"))
        try Data("notes".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        try Data().write(to: folder.appendingPathComponent(".DS_Store"))
        // A single file next to the folder, and the same folder twice: each file counts once.
        let single = tmp.appendingPathComponent("single.mp4")
        try FileManager.default.copyItem(at: mp4, to: single)

        let found = DroppedFiles.collect([folder, single, folder])

        XCTAssertEqual(found.files.map(\.url.lastPathComponent).sorted(), ["a.rw2", "b.jpeg", "clip.MOV", "single.mp4"])
        XCTAssertEqual(found.unsupported, 1, "notes.txt; .DS_Store is a hidden file and is not counted")
        let byName = Dictionary(uniqueKeysWithValues: found.files.map { ($0.url.lastPathComponent, $0) })
        XCTAssertEqual(byName["a.rw2"]?.kind, .photo)
        XCTAssertEqual(byName["b.jpeg"]?.kind, .photo)
        XCTAssertEqual(byName["clip.MOV"]?.kind, .video)
        XCTAssertEqual(byName["single.mp4"]?.kind, .video)
        XCTAssertNotNil(byName["a.rw2"]?.captureDate, "the RW2 capture date comes from its EXIF")
        XCTAssertEqual(byName["a.rw2"]?.byteSize, Int64(try Data(contentsOf: rw2).count))
    }

    func testUnreadableFoldersAndFilesAreCounted() throws {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        let tmp = try makeTemporaryDirectory(self)
        let drop = tmp.appendingPathComponent("Drop", isDirectory: true)
        let locked = drop.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: rw2, to: locked.appendingPathComponent("hidden.RW2"))
        try FileManager.default.copyItem(at: rw2, to: drop.appendingPathComponent("ok.RW2"))
        let closed = drop.appendingPathComponent("closed.RW2")
        try FileManager.default.copyItem(at: rw2, to: closed)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: closed.path)
        }

        let found = DroppedFiles.collect([drop])

        XCTAssertEqual(found.files.map(\.url.lastPathComponent), ["ok.RW2"])
        XCTAssertEqual(found.unreadable, 2, "the locked folder and the closed file")
        XCTAssertEqual(found.unsupported, 0)
        // A missing item is not unreadable: it is gone.
        XCTAssertEqual(DroppedFiles.collect([tmp.appendingPathComponent("gone.jpg")]).unreadable, 0)
    }

    func testSymlinksToFilesImportAndSymlinkedFoldersAreNotFollowed() throws {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        let tmp = try makeTemporaryDirectory(self)
        let outside = tmp.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: rw2, to: outside.appendingPathComponent("target.RW2"))
        let drop = tmp.appendingPathComponent("Drop", isDirectory: true)
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: drop.appendingPathComponent("link.RW2"), withDestinationURL: outside.appendingPathComponent("target.RW2"))
        try FileManager.default.createSymbolicLink(at: drop.appendingPathComponent("folder link"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: drop.appendingPathComponent("broken.RW2"), withDestinationURL: outside.appendingPathComponent("none.RW2"))

        let found = DroppedFiles.collect([drop])

        XCTAssertEqual(found.files.map(\.url.lastPathComponent), ["target.RW2"])
        XCTAssertEqual(found.unsupported, 2, "the folder link and the broken link")
        // A dropped symlink to a file imports its target too.
        let direct = DroppedFiles.collect([drop.appendingPathComponent("link.RW2")])
        XCTAssertEqual(direct.files.map(\.url.lastPathComponent), ["target.RW2"])
    }

    func testCountListsWithoutReadingHeaders() throws {
        let tmp = try makeTemporaryDirectory(self)
        for name in ["a.JPG", "b.mov", "c.txt"] { try Data("x".utf8).write(to: tmp.appendingPathComponent(name)) }
        XCTAssertEqual(DroppedFiles.count([tmp]), 2)
    }

    func testSupportedExtensions() {
        for name in ["a.RW2", "a.jpg", "a.JPEG", "a.heic", "a.HEIF", "a.dng", "a.mov", "a.MP4"] {
            XCTAssertNotNil(DroppedFiles.kind(ofFileName: name), name)
        }
        for name in ["a.txt", "a.xmp", "a", "a.psd", "a.mp3"] {
            XCTAssertNil(DroppedFiles.kind(ofFileName: name), name)
        }
    }

    func testNothingSupportedGivesNoFiles() throws {
        let tmp = try makeTemporaryDirectory(self)
        let text = tmp.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: text)
        let found = DroppedFiles.collect([text, tmp.appendingPathComponent("missing.jpg")])
        XCTAssertEqual(found.files, [])
        XCTAssertEqual(found.unsupported, 1)
    }

    /// A small JPEG with no EXIF.
    static func writeJPEG(to url: URL, shade: CGFloat = 0.5) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: shade, green: shade, blue: shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}
