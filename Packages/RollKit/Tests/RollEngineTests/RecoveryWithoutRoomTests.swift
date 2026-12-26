import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// The disk has no room to download the next photos of a recovery, and the originals on this Mac are over the limit. The removal
/// makes the room: neither may wait for the other.
final class RecoveryWithoutRoomTests: XCTestCase {
    private static let gigabyte: Int64 = 1_000_000_000

    /// These photos are only in the backup, as in a library that a recovery has just loaded.
    private func takeAway(_ names: [String], from library: SpaceLibrary, keepsPictures: Bool = false, keepsCopies: Bool = false) throws {
        let engine = try XCTUnwrap(library.mac.engine)
        for name in names {
            let asset = try library.mac.asset(name), id = try XCTUnwrap(asset.id)
            try FileManager.default.removeItem(atPath: XCTUnwrap(asset.localPath))
            try library.change("UPDATE asset SET localPath = NULL, localVerified = 0 WHERE id = ?", [id])
            if !keepsCopies {
                if let copy = engine.localCopies.readyURL(asset) { try FileManager.default.removeItem(at: copy) }
                try library.change("DELETE FROM localCopy WHERE assetID = ?", [id])
            }
            try engine.catalog.saveRecoveryItem(RecoveryItem(assetID: id, state: .fill, keepsThumbnails: keepsPictures))
        }
    }

    private func originals(_ name: String, _ library: SpaceLibrary) throws -> [String] {
        let key = try RemoteKeys.original(library.mac.asset(name))
        return library.clouds.all.flatMap(\.downloads).filter { $0 == key }
    }

    /// A.JPG can leave. A video of `videoSize` (nil: its real, small size) is in the backup. `message` is nil when it has room.
    private func assertTheOriginalLeaves(
        freeBytes: Int64, videoSize: Int64?, hasPicture: Bool = false, says message: String? = nil, file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "V.MP4"]), mac = library.mac
        let free = Mutex(freeBytes)
        let engine = try await library.open(change: { $0.freeBytes = { _ in free.withLock { $0 } } })
        let path = try library.path(), video = try mac.id("V.MP4"), size = try mac.asset("V.MP4").byteSize
        try takeAway(["V.MP4"], from: library, keepsPictures: hasPicture)
        if let videoSize { try library.change("UPDATE asset SET byteSize = ? WHERE id = ?", [videoSize, video]) }
        library.clouds.all.forEach { $0.forgetLog() }
        await engine.start()
        try await mac.wait("A.JPG to leave", timeout: 15, file: file, line: line) { try mac.asset("A.JPG").localPath == nil }
        try library.assertGone(from: path, file: file, line: line)
        guard let message else {
            return XCTAssertNil(try engine.catalog.recoveryItem(assetID: video), "it is finished", file: file, line: line)
        }
        XCTAssertEqual(try originals("V.MP4", library), [], file: file, line: line)

        try await mac.wait("the lanes", file: file, line: line) { await engine.fillLanesInUse == 0 }
        let item = try XCTUnwrap(engine.catalog.recoveryItem(assetID: video), file: file, line: line)
        XCTAssertEqual(item.state, .fill, file: file, line: line)
        XCTAssertTrue(item.needsSpace, file: file, line: line)
        XCTAssertEqual(item.attempts, 0, "waiting is no failure", file: file, line: line)
        let status = await engine.recoveryStatus(), health = await engine.status().health
        XCTAssertEqual(status.message, message, file: file, line: line)
        XCTAssertEqual(health, .attention(message), file: file, line: line)

        // The room that the originals made. The video comes by itself, and is finished as every video over the limit.
        free.withLock { $0 = 500 * Self.gigabyte }
        try library.change("UPDATE asset SET byteSize = ? WHERE id = ?", [size, video])
        mac.clock.advance(days: 0.01)
        try await mac.wait("the video", timeout: 20, file: file, line: line) { try engine.catalog.recoveryItem(assetID: video) == nil }
        XCTAssertEqual(try originals("V.MP4", library).count, 1, file: file, line: line)
        XCTAssertNotNil(engine.localCopies.readyURL(try mac.asset("V.MP4")), file: file, line: line)
        let after = await engine.recoveryStatus()
        XCTAssertEqual(after, .idle, file: file, line: line)
    }

    func testAVideoThatHasRoomHoldsNoOriginalBack() async throws {
        try await assertTheOriginalLeaves(freeBytes: 19 * Self.gigabyte, videoSize: nil, hasPicture: true)
    }

    /// The grid shows it, but it cannot be downloaded to make its small copy.
    func testAVideoWithItsPictureWaitsForSpace() async throws {
        try await assertTheOriginalLeaves(
            freeBytes: 19 * Self.gigabyte, videoSize: 7 * Self.gigabyte, hasPicture: true, says: FillInSpace.message)
    }

    /// There is room for a smaller photo, but not for this video.
    func testAVideoThatIsTooLargeWaitsForSpace() async throws {
        try await assertTheOriginalLeaves(
            freeBytes: 21 * Self.gigabyte, videoSize: 7 * Self.gigabyte,
            says: "Some photos and videos need more free space than this Mac has. Album brings them back when there is more room.")
    }

    func testAPhotoWaitsForSpaceOnAFullDisk() async throws {
        try await assertTheOriginalLeaves(
            freeBytes: Self.gigabyte, videoSize: nil,
            says: "The Mac disk is full. The other photos wait, and come back when there is more room.")
    }

    /// On a full disk every photo that needs a download waits, not only the one that was tried. What needs none goes on.
    func testOnlyTheDownloadsWaitOnAFullDisk() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG", "V1.MP4", "V2.MP4", "V3.MP4", "V4.MP4"]), mac = library.mac
        let free = Mutex(Self.gigabyte)
        let engine = try await library.open(change: { $0.freeBytes = { _ in free.withLock { $0 } } })
        let path = try library.path(), videos = ["V1.MP4", "V2.MP4", "V3.MP4", "V4.MP4"]
        try takeAway(videos, from: library)
        // B.JPG is only left to check. So is C.JPG, but nobody knows the checksum of its original in the clouds.
        for name in ["B.JPG", "C.JPG"] {
            try engine.catalog.saveRecoveryItem(RecoveryItem(assetID: mac.id(name), state: .check, keepsThumbnails: true))
            try library.change("UPDATE uploadJob SET status = 'unchecked' WHERE assetID = ?", [try mac.id(name)])
        }
        try library.change("UPDATE uploadJob SET sha256Hex = '' WHERE role = 'original' AND assetID = ?", [try mac.id("C.JPG")])
        library.clouds.all.forEach { $0.forgetLog() }
        await engine.start()
        try await mac.wait("A.JPG to leave", timeout: 15) { try mac.asset("A.JPG").localPath == nil }
        try library.assertGone(from: path)
        try await mac.wait("the lanes") { await engine.fillLanesInUse == 0 }
        func items() throws -> [String: RecoveryItem] {
            try Dictionary(uniqueKeysWithValues: (videos + ["B.JPG", "C.JPG"]).compactMap { name in
                try engine.catalog.recoveryItem(assetID: mac.id(name)).map { (name, $0) }
            })
        }
        let waiting = try items()
        XCTAssertEqual(waiting.filter(\.value.needsSpace).keys.sorted(), ["C.JPG"] + videos)
        XCTAssertEqual(waiting["B.JPG"]?.state, .done)
        XCTAssertEqual(waiting.values.map(\.attempts).max(), 0)
        XCTAssertEqual(try videos.flatMap { try originals($0, library) }, [])
        // A photo that a recovery works on never leaves, whatever the limit says.
        try library.assertStays("C.JPG")

        // The user opens a video. There is a little room now, and it does not wait for the next try of the others.
        free.withLock { $0 = 3 * Self.gigabyte }
        let url = try await engine.originalURL(assetID: mac.id("V3.MP4"))
        XCTAssertEqual(try Data(contentsOf: url), library.bytes["V3.MP4"])
        XCTAssertEqual(try items().filter(\.value.needsSpace).keys.sorted(), ["C.JPG", "V1.MP4", "V2.MP4", "V4.MP4"])

        free.withLock { $0 = 500 * Self.gigabyte }
        mac.clock.advance(days: 0.01)
        try await mac.wait("the end of the recovery", timeout: 20) { try items().isEmpty }
        for name in videos { XCTAssertEqual(try originals(name, library).count, 1, name) }
        let jobs = try engine.catalog.jobs(assetID: mac.id("C.JPG")).filter { $0.role == .original }
        XCTAssertEqual(jobs.map(\.status), [.verified, .verified])
        XCTAssertFalse(jobs.contains { $0.sha256Hex.isEmpty })
    }

    /// Then there is room to download, but not to keep: every photo gets its picture at its next try, and not one in ten minutes.
    func testEveryPictureComesWhenThereIsRoomToDownload() async throws {
        let names = (1...7).map { "V\($0).MP4" }
        let library = try await SpaceLibrary(self, names: names), mac = library.mac
        let free = Mutex(Self.gigabyte)
        let engine = try await library.open(limit: nil, change: { hooks in
            hooks.freeBytes = { _ in free.withLock { $0 } }
            // Without small copies every original must come back.
            hooks.copies = nil
        })
        try takeAway(names, from: library)
        library.clouds.all.forEach { $0.forgetLog() }
        await engine.start()
        try await mac.wait("the first try", timeout: 15) {
            // Also of the other lanes: they count their ten minutes from the end of their own try.
            guard await engine.fillLanesInUse == 0 else { return false }
            return try engine.catalog.recoveryItems().values.allSatisfy(\.needsSpace)
        }
        free.withLock { $0 = 15 * Self.gigabyte }
        mac.clock.advance(days: 0.01)
        try await mac.wait("every picture", timeout: 15) { try engine.catalog.recoveryItems().values.allSatisfy(\.keepsThumbnails) }
        XCTAssertEqual(try engine.catalog.recoveryItems().values.filter(\.needsSpace).count, names.count)
        let message = await engine.recoveryStatus().message
        XCTAssertEqual(message, FillInSpace.message)
        for name in names { XCTAssertEqual(try originals(name, library).count, 1, name) }
    }

    /// A photo with its small copy is only read once for its checksum, and that waits until a large video is finished. The user
    /// opens it: it comes at once.
    func testAPhotoThatWaitsForItsCheckComesWhenItIsOpened() async throws {
        let library = try await SpaceLibrary(self), mac = library.mac
        let engine = try await library.open(change: { $0.freeBytes = { _ in 19 * Self.gigabyte } })
        let id = try mac.id("A.JPG")
        try takeAway(["A.JPG"], from: library, keepsPictures: true, keepsCopies: true)
        try library.change("UPDATE uploadJob SET status = 'unchecked', sha256Hex = '' WHERE role = 'original' AND assetID = ?", [id])
        let claims = await engine.spaceClaims, video = SpaceClaims.Amount(disk: 18 * Self.gigabyte)
        let isTaken = try await claims.claim(video, room: { _ in .init(free: 19 * Self.gigabyte) }, rule: { _ in true })
        XCTAssertTrue(isTaken)
        await engine.start()
        try await mac.wait("the lane") { await engine.fillLanesInUse == 1 }
        try await Task.sleep(for: .milliseconds(500))
        let lanes = await engine.fillLanesInUse
        XCTAssertEqual(lanes, 1, "it waits for the video")
        let isOpen = Mutex(false)
        let opened = Task {
            defer { isOpen.withLock { $0 = true } }
            return try await engine.originalURL(assetID: id)
        }
        defer { claims.release(video) }
        try await mac.wait("the opened photo", timeout: 10) { isOpen.withLock { $0 } }
        let url = try await opened.value
        XCTAssertEqual(try Data(contentsOf: url), library.bytes["A.JPG"])
    }
}
