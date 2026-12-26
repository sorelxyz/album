import CoreGraphics
import Foundation
import ImageIO
import RollCore
@testable import RollEngine
import RollIngest
import UniformTypeIdentifiers
import XCTest

/// Cameras that write no serial number: two photos can have the same quick key, so a card file counts as "already in the
/// library" only when its content is there.
final class CamerasEngineTests: XCTestCase {
    private static let size = 20_000

    /// A JPEG of exactly `size` bytes with the same EXIF for every shade: the same quick key, other content.
    private func photo(serial: String? = nil, shade: CGFloat) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        var exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: "2026:12:20 07:12:00"]
        exif[kCGImagePropertyExifBodySerialNumber] = serial
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "ILCE-7M4"], kCGImagePropertyExifDictionary: exif,
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        var result = data as Data
        XCTAssertLessThan(result.count, Self.size)
        result.append(Data(count: Self.size - result.count))
        return result
    }

    private func card(_ h: EngineHarness, _ label: String, _ files: [String: Data]) throws -> MountedVolume {
        let root = h.root.appendingPathComponent(label, isDirectory: true)
        for (name, data) in files {
            let url = root.appendingPathComponent("DCIM/100MSDCF/\(name)")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        return MountedVolume(url: root, name: "SONY", volumeUUID: nil, isRemovable: true)
    }

    private func newCount(_ engine: Engine, _ volume: MountedVolume) async -> Int? {
        await engine.cards().first { $0.id == volume.cardID }?.newCount
    }

    func testANewPhotoWithTheKeyOfAKnownOneIsImported() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let first = try card(h, "first", ["DSC00001.JPG": photo(shade: 0.2)])
        try await h.importCard(first, into: engine)
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 1)

        let second = try card(h, "second", ["DSC00001.JPG": photo(shade: 0.8)])
        await engine.handleMountedForTesting(second)
        let items = try await engine.reviewItems(cardID: second.cardID)
        XCTAssertEqual(items.map(\.alreadyBackedUp), [false], "another photo, whatever its name and date say")
        try await Task.sleep(for: .milliseconds(300))
        let new = await newCount(engine, second)
        XCTAssertEqual(new, 1)

        try await h.importCard(second, into: engine)
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 2, "the second photo is in the library")
        XCTAssertEqual(regularFiles(under: h.library).count, 2)
        // Both cards now show nothing new: the first photo is found by its content.
        for volume in [first, second] {
            await engine.handleUnmounted(volume.url)
            await engine.handleMountedForTesting(volume)
            try await h.wait(timeout: 10, "the check of the content") { await newCount(engine, volume) == 0 }
        }
    }

    func testAKnownPhotoIsRecognisedByItsContent() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let volume = try card(h, "card", ["DSC00001.JPG": photo(shade: 0.2), "DSC00002.JPG": photo(shade: 0.4)])
        try await h.importCard(volume, into: engine)
        let after = await newCount(engine, volume)
        XCTAssertEqual(after, 0, "imported now, in this session")

        await engine.handleUnmounted(volume.url)
        await engine.handleMountedForTesting(volume)
        try await h.wait(timeout: 10, "the check of the content") { await newCount(engine, volume) == 0 }
        let items = try await engine.reviewItems(cardID: volume.cardID)
        XCTAssertEqual(items.map(\.alreadyBackedUp), [true, true])
        // Kept again: nothing is copied a second time, and the album is added.
        try await h.importCard(volume, into: engine, collections: ["Trip"])
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 2)
        XCTAssertEqual(try engine.catalog.search(SearchQuery(tokens: [.collection("Trip")])).count, 2)
        XCTAssertEqual(regularFiles(under: h.library).count, 2)
    }

    /// The card was formatted, and the camera wrote another photo with the same name to the same volume.
    func testAnotherPhotoAtTheSamePathIsNew() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let volume = try card(h, "card", ["DSC00001.JPG": photo(shade: 0.2)])
        try await h.importCard(volume, into: engine)
        try await h.drain(engine)
        let safe = await engine.importStatus(cardID: volume.cardID)
        XCTAssertEqual(safe?.fullyBackedUp, 1)

        await engine.handleUnmounted(volume.url)
        try photo(shade: 0.8).write(to: volume.url.appendingPathComponent("DCIM/100MSDCF/DSC00001.JPG"))
        await engine.handleMountedForTesting(volume)
        try await Task.sleep(for: .milliseconds(300))
        let new = await newCount(engine, volume)
        XCTAssertEqual(new, 1)
        let status = await engine.importStatus(cardID: volume.cardID)
        XCTAssertEqual(status?.deletableNow, 0)
        let result = try await engine.cleanCard(cardID: volume.cardID, includeOlderBackedUp: true)
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(regularFiles(under: volume.url).count, 1)
        try await h.importCard(volume, into: engine)
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 2)
    }

    /// A kept photo is not "safe" before its own import, only because another one with its key is.
    func testAKeptPhotoIsNotSafeBecauseOfItsKey() async throws {
        let h = try EngineHarness(self)
        let hold = Flag(false)
        let engine = try h.makeEngine(copySinkFactory: { handle in
            while hold.isSet { usleep(10_000) }
            return PassingSink(handle: handle)
        })
        try await h.importCard(try card(h, "first", ["DSC00001.JPG": photo(shade: 0.2)]), into: engine)
        try await h.drain(engine)

        let second = try card(h, "second", ["DSC00001.JPG": photo(shade: 0.8)])
        await engine.handleMountedForTesting(second)
        hold.set(true)
        try await engine.startImport(
            cardID: second.cardID, decisions: [ReviewDecision(itemID: "DCIM/100MSDCF/DSC00001.JPG", keep: true, collections: [])])
        let during = await engine.importStatus(cardID: second.cardID)
        XCTAssertEqual(during?.kept, 1)
        XCTAssertEqual(during?.localVerified, 0)
        XCTAssertEqual(during?.fullyBackedUp, 0)
        XCTAssertEqual(during?.deletableNow, 0)
        hold.set(false)
        await engine.waitForImport()
        try await h.drain(engine)
        let after = await engine.importStatus(cardID: second.cardID)
        XCTAssertEqual(after?.fullyBackedUp, 1)
        XCTAssertEqual(after?.deletableNow, 1)
    }

    /// Photos of an earlier session count as "older, backed up" only when their content is in the library.
    func testOlderFilesCountByTheirContent() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let first = try card(h, "first", ["DSC00001.JPG": photo(shade: 0.2)])
        try await h.importCard(first, into: engine)
        try await h.drain(engine)
        let copy = try card(h, "copy", ["DSC00001.JPG": photo(shade: 0.2)])
        let other = try card(h, "other", ["DSC00001.JPG": photo(shade: 0.8)])
        await engine.handleMountedForTesting(copy)
        await engine.handleMountedForTesting(other)
        try await h.wait(timeout: 10, "the check of the content") { await newCount(engine, copy) == 0 }
        try await Task.sleep(for: .milliseconds(300))
        let same = await engine.importStatus(cardID: copy.cardID)
        XCTAssertEqual(same?.olderBackedUp, 1)
        let different = await engine.importStatus(cardID: other.cardID)
        XCTAssertEqual(different?.olderBackedUp, 0)
        let cleaned = try await engine.cleanCard(cardID: copy.cardID, includeOlderBackedUp: true)
        XCTAssertEqual(cleaned.deleted, 1)
        let refused = try await engine.cleanCard(cardID: other.cardID, includeOlderBackedUp: true)
        XCTAssertEqual(refused.deleted, 0)
        XCTAssertEqual(regularFiles(under: other.url).count, 1)
    }

    /// One card from two cameras: the keys of all its photos have the serial number of the first one.
    func testThePhotoOfTheSecondCameraStaysWhenTheFirstIsGone() async throws {
        let h = try EngineHarness(self)
        try FileManager.default.removeItem(at: h.cold)
        let engine = try h.makeEngine()
        let volume = try card(
            h, "card", ["DSC00001.JPG": photo(serial: "111", shade: 0.2), "DSC00002.JPG": photo(serial: "222", shade: 0.8)])
        try await h.importCard(volume, into: engine)
        await engine.handleUnmounted(volume.url)
        try FileManager.default.removeItem(at: volume.url.appendingPathComponent("DCIM/100MSDCF/DSC00001.JPG"))
        await engine.handleMountedForTesting(volume)

        try await h.wait(timeout: 10, "the numbers") { await engine.importStatus(cardID: volume.cardID)?.onCard != nil }
        let status = await engine.importStatus(cardID: volume.cardID)
        XCTAssertEqual([status?.onCard, status?.notInAlbum, status?.inAlbumNotSafe], [1, 0, 1])
        let result = try await engine.emptyCard(
            cardID: volume.cardID, notInAlbum: 0, mark: XCTUnwrap(status?.notInAlbumMark))
        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
        XCTAssertEqual(regularFiles(under: volume.url).count, 1)
    }

    /// "Delete all" for such a camera: what is in Album is found by its content, also before the search for it is done.
    func testDeleteAllKnowsPhotosByTheirContent() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let first = try card(h, "first", ["DSC00001.JPG": photo(shade: 0.2)])
        try await h.importCard(first, into: engine)
        try await h.drain(engine)
        var mark = 0
        func counts(_ volume: MountedVolume) async -> [Int?] {
            let status = await engine.importStatus(cardID: volume.cardID)
            mark = status?.notInAlbumMark ?? 0
            return [status?.onCard, status?.notInAlbum, status?.inAlbumNotSafe]
        }

        // The same key as the photo in Album, other content: it is only on this card.
        let other = try card(h, "other", ["DSC00001.JPG": photo(shade: 0.8)])
        await engine.handleMountedForTesting(other)
        try await h.wait(timeout: 10, "the check of the content") { await counts(other) == [1, 1, 0] }
        do {
            _ = try await engine.emptyCard(cardID: other.cardID, notInAlbum: 0, mark: mark)
            XCTFail("must be refused")
        } catch { XCTAssertEqual(error as? EngineError, .moreFilesOnlyOnCard(1)) }
        let gone = try await engine.emptyCard(cardID: other.cardID, notInAlbum: 1, mark: mark)
        XCTAssertEqual(gone, CleanResult(deleted: 1, refused: 0, skippedNotKept: 0, deletedNotInAlbum: 1))
        // The photo in Album has the same key: nobody took its card file away.
        let row = try await engine.catalog.database.read { try CardFile.fetchAll($0) }
        XCTAssertEqual(row.map(\.cleanedAt), [nil])

        // The photo itself, from another card. While nobody looked, it is not "only on this card".
        let copy = try card(h, "copy", ["DSC00001.JPG": photo(shade: 0.2)])
        let count = try CardCount(
            CardScanner.scan(XCTUnwrap(CardIdentifier.identify(copy))), cameraSerial: "", withoutSerial: SerialCheck.Known(),
            catalog: engine.catalog, content: { _ in nil })
        XCTAssertEqual([count.inAlbum.count, count.onlyOnCard.count, count.unread.count], [0, 0, 1])
        await engine.handleMountedForTesting(copy)
        try await h.wait(timeout: 10, "the check of the content") { await counts(copy) == [1, 0, 0] }
        let safe = try await engine.emptyCard(cardID: copy.cardID, notInAlbum: 0, mark: mark)
        XCTAssertEqual(safe, CleanResult(deleted: 1, refused: 0, skippedNotKept: 0))
    }

    /// A card with photos that the user deleted: they are not new, and they are not in the library.
    func testACardSaysWhichPhotosWereDeleted() async throws {
        for serial in ["77", nil] {
            let h = try EngineHarness(self)
            let engine = try h.makeEngine(change: { $0.trashItem = { try FileManager.default.removeItem(at: $0) } })
            let volume = try card(h, "card", [
                "DSC00001.JPG": photo(serial: serial, shade: 0.2), "DSC00002.JPG": photo(serial: serial, shade: 0.5),
                "DSC00003.JPG": photo(serial: serial, shade: 0.8),
            ])
            try await h.importCard(volume, into: engine)
            try await h.drain(engine)
            let assets = try engine.catalog.search(SearchQuery())
            func id(_ name: String) throws -> Int64 { try XCTUnwrap(assets.first { $0.originalName == name }?.id) }
            try await engine.deleteAssets(ids: [id("DSC00002.JPG"), id("DSC00003.JPG")])
            _ = try await engine.purgeDeleted(ids: [id("DSC00003.JPG")])
            await engine.handleUnmounted(volume.url)
            await engine.handleMountedForTesting(volume)
            try await h.wait(timeout: 10, "the check of the content") { await newCount(engine, volume) == 0 }

            let items = try await engine.reviewItems(cardID: volume.cardID).sorted { $0.fileName < $1.fileName }
            XCTAssertEqual(items.map(\.alreadyBackedUp), [true, true, true])
            XCTAssertEqual(items.map(\.deleted), [nil, .inRecentlyDeleted, .forGood], "serial number: \(serial ?? "none")")
            let summary = await engine.cards().first { $0.id == volume.cardID }
            XCTAssertEqual(summary.map { [$0.alreadyBackedUpCount, $0.deletedCount] }, [3, 2])
        }
    }

    /// With a serial number nothing changes: the key is enough, and no file is read whole.
    func testASerialNumberIsStillEnough() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let volume = try card(h, "card", ["DSC00001.JPG": photo(serial: "77", shade: 0.2)])
        try await h.importCard(volume, into: engine)
        await engine.handleUnmounted(volume.url)
        await engine.handleMountedForTesting(volume)
        let items = try await engine.reviewItems(cardID: volume.cardID)
        XCTAssertEqual(items.map(\.alreadyBackedUp), [true])
    }
}

/// Writes through.
private struct PassingSink: RollIngest.FileSink {
    let handle: FileHandle
    func write(_ data: UnsafeRawBufferPointer) throws { try handle.write(contentsOf: Data(data)) }
}
