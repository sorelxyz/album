import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// The small copies when something goes wrong around them: the Mac stops in the middle of an encode, an import starts, the
/// disk is full, or a place is away. No test here encodes anything (`StandInCopies`).
final class SpaceCopiesTests: XCTestCase {
    private func pass(_ library: SpaceLibrary) async throws {
        let engine = try XCTUnwrap(library.mac.engine)
        await engine.spaceWorkWanted()
        try await library.mac.wait("the space work", timeout: 20) { await engine.isSpaceWorkDone }
    }

    private func row(_ library: SpaceLibrary, _ name: String) throws -> LocalCopy? {
        try XCTUnwrap(library.mac.engine).catalog.localCopy(assetID: library.mac.id(name))
    }

    /// The Mac stops while the encoder works on this file: what the catalog said at that moment is what the next start finds.
    private func crash(_ library: SpaceLibrary, during name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await library.mac.wait("the encode of \(name)", timeout: 20, file: file, line: line) { library.copies.started.last == name }
        let saved = try row(library, name), id = try library.mac.id(name)
        await library.mac.quit()
        let engine = try await library.mac.open(start: false)
        if let saved { try engine.catalog.saveLocalCopy(saved) } else { try engine.catalog.removeLocalCopy(assetID: id) }
        await library.mac.quit()
        library.copies.forget()
    }

    // MARK: - The Mac stops in the middle of an encode

    func testAVideoThatStoppedTheMacIsTriedOnceMoreAndLast() async throws {
        let library = try await SpaceLibrary(self, names: ["V1.MP4", "V2.MP4", "V3.MP4"])
        library.copies.setEndless(["V1.MP4"])
        library.copies.forget()
        try await library.open(limit: 0, start: true)
        try await crash(library, during: "V1.MP4")

        // The next start: the other videos come first, and this one not today.
        var engine = try await library.open(limit: 0, start: true)
        try await library.mac.wait("the other videos", timeout: 20) {
            try library.mac.asset("V2.MP4").localPath == nil && library.mac.asset("V3.MP4").localPath == nil
        }
        try await pass(library)
        XCTAssertEqual(library.copies.started, ["V2.MP4", "V3.MP4"])
        var status = await engine.spaceStatus()
        XCTAssertEqual(status.failedVideos, 0)
        XCTAssertEqual(status.blockedReason, SpaceBlock.interrupted(name: "V1.MP4").message)

        // The second time is the last one.
        library.mac.clock.advance(days: 1.1)
        try await pass0(library)
        try await crash(library, during: "V1.MP4")
        for build in ["1", "2"] {
            engine = try await library.open(limit: 0, start: true, change: { $0.build = build })
            library.mac.clock.advance(days: 30)
            try await pass(library)
            XCTAssertEqual(library.copies.started, [], "nobody tries it a third time")
            try library.assertStays("V1.MP4")
            status = await engine.spaceStatus()
            XCTAssertEqual(status.failedVideos, 1)
        }

        // Only a person asks for it again.
        library.copies.setEndless([])
        try await engine.retrySmallCopies()
        try await library.mac.wait("the video to leave", timeout: 20) { try library.mac.asset("V1.MP4").localPath == nil }
    }

    /// Asks for a pass that does not end.
    private func pass0(_ library: SpaceLibrary) async throws { await library.mac.engine?.spaceWorkWanted() }

    func testAPhotoThatStoppedTheMacIsTriedOnceMoreAndLast() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG"])
        try await library.open(limit: nil)
        try library.change("DELETE FROM localCopy")
        let first = try XCTUnwrap(try library.mac.engine?.catalog.nextPhotoWithoutCopy(
            version: library.maker.photoVersion, build: "1", now: library.mac.clock.now())).originalName
        library.copies.setEndless([first])
        library.copies.forget()
        try await library.open(limit: nil, start: true)
        try await crash(library, during: first)
        try await library.open(limit: nil, start: true)
        try await pass(library)
        XCTAssertEqual(Set(library.copies.started), Set(library.names).subtracting([first]))
        library.mac.clock.advance(days: 1.1)
        try await pass0(library)
        try await crash(library, during: first)
        try await library.open(limit: nil, start: true)
        library.mac.clock.advance(days: 30)
        try await pass(library)
        XCTAssertEqual(library.copies.started, [])
        let status = await library.mac.engine?.spaceStatus()
        XCTAssertEqual(status?.failedPhotos, 1)
        XCTAssertEqual(status?.editingCopiesReady, 2)
        library.copies.setEndless([])
        try await library.mac.engine?.retrySmallCopies()
        try await library.mac.wait("its copy", timeout: 20) { try row(library, first)?.state == .ready }
    }

    /// Only one video is encoded at a time, also one for a shared album. This one waits, so a stop of the Mac is not its fault.
    func testAVideoThatWaitsForItsTurnIsNotBlamed() async throws {
        let library = try await SpaceLibrary(self, names: ["V1.MP4"])
        library.copies.setEndless(["V1.MP4"])
        library.copies.setTurnTaken(true)
        library.copies.forget()
        try await library.open(limit: 0, start: true)
        try await library.mac.wait("the line") { library.copies.waitingForTurn == 1 }
        XCTAssertNil(try row(library, "V1.MP4"))
        library.copies.setTurnTaken(false)
        try await library.mac.wait("the encode") { library.copies.started.last == "V1.MP4" }
        XCTAssertEqual(try row(library, "V1.MP4")?.state, .interrupted)
    }

    /// A stop in the right order is no interruption: nothing is remembered, and what was there stays.
    func testAStopInOrderLeavesTheOldState() async throws {
        let library = try await SpaceLibrary(self, names: ["V1.MP4"])
        library.copies.setEndless(["V1.MP4"])
        try await library.open(limit: 0, start: true)
        try await library.mac.wait("the encode") { library.copies.started.last == "V1.MP4" }
        await library.mac.quit()
        try await library.open(limit: 0)
        XCTAssertNil(try row(library, "V1.MP4"))
        // The same with a row of an earlier try.
        let failed = LocalCopy(
            assetID: try library.mac.id("V1.MP4"), state: .failed, version: library.maker.videoVersion, reason: "no", build: "0",
            attempts: 3, nextAttemptAt: library.mac.clock.now().addingTimeInterval(-5), updatedAt: library.mac.clock.now())
        try library.mac.engine?.catalog.saveLocalCopy(failed)
        let before = try row(library, "V1.MP4")
        library.copies.forget()
        try await library.open(limit: 0, start: true)
        try await library.mac.wait("the encode") { library.copies.started.last == "V1.MP4" }
        await library.mac.quit()
        try await library.open(limit: 0)
        XCTAssertEqual(try row(library, "V1.MP4"), before)
    }

    // MARK: - A running encode stops

    func testAnEncodeStopsWithoutPower() async throws {
        let library = try await SpaceLibrary(self, names: ["V1.MP4"])
        library.copies.setEndless(["V1.MP4"])
        let onPower = Mutex(true)
        let engine = try await library.open(limit: 0, start: true, change: { $0.mayMakeCopies = { onPower.withLock { $0 } } })
        try await library.mac.wait("the encode") { library.copies.started.last == "V1.MP4" }
        XCTAssertEqual(library.copies.endedVideos, 0)
        onPower.withLock { $0 = false }
        try await library.mac.wait("the end of the encode", timeout: 5) { library.copies.endedVideos == 1 }
        try await pass(library)
        XCTAssertNil(try row(library, "V1.MP4"), "it was no failure")
        let status = await engine.spaceStatus()
        XCTAssertEqual(status.blockedReason, SpaceBlock.waitsForPower.message)
        library.copies.setEndless([])
        onPower.withLock { $0 = true }
        try await pass(library)
        try await library.mac.wait("the video to leave") { try library.mac.asset("V1.MP4").localPath == nil }
    }

    /// Writes nothing until the test says so.
    private struct SlowSink: RollIngest.FileSink {
        let file: FileHandle
        let isReleased: @Sendable () -> Bool

        func write(_ data: UnsafeRawBufferPointer) throws {
            let deadline = Date().addingTimeInterval(10)
            while !isReleased(), Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            try file.write(contentsOf: Data(data))
        }
    }

    func testAnEncodeStopsForAnImport() async throws {
        let library = try await SpaceLibrary(self, names: ["V1.MP4"])
        library.copies.setEndless(["V1.MP4"])
        let isReleased = Mutex(false)
        defer { isReleased.withLock { $0 = true } }
        let engine = try await library.open(limit: 0, start: true, change: {
            $0.copySinkFactory = { SlowSink(file: $0) { isReleased.withLock { $0 } } }
        })
        try await library.mac.wait("the encode") { library.copies.started.last == "V1.MP4" }
        let files = try TestPictures.files(["N.JPG"], in: library.mac.root.appendingPathComponent("New"))
        _ = try await engine.startFileImport(urls: files)
        try await library.mac.wait("the end of the encode", timeout: 5) { library.copies.endedVideos == 1 }
        try await library.mac.wait("no trace of it", timeout: 5) { try row(library, "V1.MP4") == nil }
        library.copies.setEndless([])
        isReleased.withLock { $0 = true }
        await engine.waitForImport()
        XCTAssertNotNil(try library.mac.asset("N.JPG").localPath)
        try await library.mac.wait("the video to leave") { try library.mac.asset("V1.MP4").localPath == nil }
    }

    /// The same during Fill in, which makes the copy from the original that it has just downloaded.
    func testAnEncodeOfFillInStopsWithoutPower() async throws {
        let library = try await SpaceLibrary(self, names: ["V1.MP4"])
        library.copies.setEndless(["V1.MP4"])
        library.copies.forget()
        let onPower = Mutex(true)
        let mac = try TestMac(self, clouds: library.clouds, name: "New Mac", clock: library.mac.clock)
        mac.config.originalsLimit = 0
        try await mac.open {
            $0.copies = library.maker
            $0.mayMakeCopies = { onPower.withLock { $0 } }
        }
        try await mac.recover(.passphrase(SpaceLibrary.passphrase))
        try await mac.wait("the encode") { library.copies.started.last == "V1.MP4" }
        onPower.withLock { $0 = false }
        try await mac.wait("the end of the encode", timeout: 5) { library.copies.endedVideos == 1 }
        let engine = try XCTUnwrap(mac.engine), id = try mac.id("V1.MP4")
        try await mac.wait("no trace of it", timeout: 5) { try engine.catalog.localCopy(assetID: id) == nil }
        library.copies.setEndless([])
        onPower.withLock { $0 = true }
        mac.clock.advance(days: 0.1)
        try await mac.settle()
        XCTAssertNotNil(engine.localCopies.readyURL(try mac.asset("V1.MP4")))
        XCTAssertNil(try mac.asset("V1.MP4").localPath)
    }

    // MARK: - No space

    private let gigabyte: Int64 = 1_000_000_000

    func testNoCopyIsMadeOnAnAlmostFullDisk() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "V1.MP4"])
        try await library.open(limit: nil)
        try library.change("DELETE FROM localCopy")
        library.copies.forget()
        let free = Mutex(19 * gigabyte)
        let engine = try await library.open(limit: nil, start: true, change: { $0.freeBytes = { _ in free.withLock { $0 } } })
        try await pass(library)
        XCTAssertEqual(library.copies.started, [])
        XCTAssertNil(try row(library, "A.JPG"))
        var status = await engine.spaceStatus()
        XCTAssertNil(status.blockedReason)
        XCTAssertEqual(status.copiesWait, SpaceBlock.lowSpace(gigabytes: 20).message)
        free.withLock { $0 = 30 * gigabyte }
        try await pass(library)
        XCTAssertEqual(library.copies.started, ["A.JPG"])
        status = await engine.spaceStatus()
        XCTAssertNil(status.copiesWait)
        let copy = engine.localCopies.url(try library.mac.asset("A.JPG"))
        XCTAssertEqual(status.copiesBytes, Int64(try Data(contentsOf: copy).count))
    }

    /// The way out of a full disk: the small copy of a photo needs about 1 MB, and its original leaves right after it. A video
    /// is another matter.
    func testAPhotoThatMakesRoomNeedsLessSpaceForItsCopy() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "V1.MP4"])
        try await library.open(limit: nil)
        try library.change("DELETE FROM localCopy")
        library.copies.forget()
        let free = Mutex(9 * gigabyte)
        let engine = try await library.open(limit: 0, start: true, change: { $0.freeBytes = { _ in free.withLock { $0 } } })
        try await pass(library)
        XCTAssertEqual(library.copies.started, [])
        var status = await engine.spaceStatus()
        XCTAssertEqual(status.blockedReason, SpaceBlock.lowSpace(gigabytes: 10).message)
        XCTAssertNil(status.copiesWait, "it is said once")
        free.withLock { $0 = 11 * gigabyte }
        try await pass(library)
        XCTAssertEqual(library.copies.started, ["A.JPG"])
        XCTAssertNil(try library.mac.asset("A.JPG").localPath)
        try library.assertStays("V1.MP4")
        status = await engine.spaceStatus()
        XCTAssertEqual(status.blockedReason, SpaceBlock.lowSpaceForVideos.message)
        free.withLock { $0 = 21 * gigabyte }
        try await pass(library)
        XCTAssertEqual(library.copies.started, ["A.JPG", "V1.MP4"])
        XCTAssertNil(try library.mac.asset("V1.MP4").localPath)
    }

    /// Originals with a small copy need no space to leave, so on a full disk they are first.
    func testOnAFullDiskTheOnesWithACopyLeaveFirst() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG"])
        try await library.open(limit: nil)
        for (day, name) in library.names.enumerated() {
            try library.change(
                "UPDATE asset SET lastUsedAt = ? WHERE id = ?",
                [library.mac.clock.now().addingTimeInterval(Double(day - 5) * 86_400), try library.mac.id(name)])
        }
        try library.change("DELETE FROM localCopy WHERE assetID = ?", [try library.mac.id("A.JPG")])
        library.copies.forget()
        // Two of the three have to leave.
        let limit = Int64(library.bytes["A.JPG"]!.count), gigabyte = gigabyte
        let engine = try await library.open(limit: limit, start: true, change: { $0.freeBytes = { _ in 12 * gigabyte } })
        try await pass(library)
        XCTAssertEqual(try library.names.filter { try library.mac.asset($0).localPath != nil }, ["A.JPG"])
        XCTAssertEqual(library.copies.started, [])
        let status = await engine.spaceStatus()
        XCTAssertNil(status.blockedReason)
    }

    func testAFullDiskIsNoFailureOfAPhoto() async throws {
        for error: any Error & Sendable in [POSIXError(.ENOSPC), CocoaError(.fileWriteOutOfSpace)] {
            let library = try await SpaceLibrary(self, names: ["A.JPG", "V1.MP4", "V2.MP4"])
            for name in library.names { library.copies.fail(name, with: error) }
            try await library.open(limit: nil)
            try library.change("DELETE FROM localCopy")
            library.copies.forget()
            let engine = try await library.open(limit: 0, start: true)
            try await library.mac.wait("a try") { !library.copies.started.isEmpty }
            try await pass(library)
            for name in library.names {
                XCTAssertNil(try row(library, name), "\(name) counts as failed")
                try library.assertStays(name)
            }
            let status = await engine.spaceStatus()
            XCTAssertEqual(status.failedVideos, 0)
            XCTAssertEqual(status.blockedReason, SpaceBlock.lowSpace(gigabytes: 20).message)
            // It is tried again later, not at once and for ever.
            let tries = library.copies.started.count
            try await Task.sleep(for: .seconds(3))
            XCTAssertEqual(library.copies.started.count, tries)
        }
    }

    // MARK: - The question before a limit

    func testTheQuestionPromisesOnlyWhatIsInBothPlaces() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG"])
        let engine = try await library.open(limit: nil)
        try library.change("UPDATE uploadJob SET status = 'pending' WHERE destinationID = 'cold' AND role = 'original' AND assetID = ?", [library.mac.id("A.JPG")])
        let size = { Int64(library.bytes[$0]!.count) }
        var preview = try await engine.previewOriginalsLimit(0)
        XCTAssertEqual(preview, SpacePreview(leaving: 2, leavingBytes: size("B.JPG") + size("C.JPG"), waiting: 1))
        // The limit is kept without it.
        preview = try await engine.previewOriginalsLimit(size("A.JPG"))
        XCTAssertEqual(preview, SpacePreview(leaving: 2, leavingBytes: size("B.JPG") + size("C.JPG")))
        // Why nothing leaves at first.
        await engine.changeLibraryState { $0.lastTest = nil }
        preview = try await engine.previewOriginalsLimit(0)
        XCTAssertEqual(preview.block, .recoveryTest(.neverTested))
        XCTAssertEqual(preview.leaving, 2)
        // With one place there are no two copies of anything.
        try await engine.changeConfig { $0.destinations.removeLast() }
        preview = try await engine.previewOriginalsLimit(0)
        XCTAssertEqual(preview, SpacePreview(waiting: 3, block: .needsTwoPlaces))
    }

    /// A full disk is a main reason for a limit. Without space for the small copies, the question must not promise that
    /// everything leaves.
    func testTheQuestionKnowsWhichOriginalsNeedASmallCopyFirst() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "V1.MP4"])
        let free = Mutex(19 * gigabyte), onPower = Mutex(true)
        let engine = try await library.open(limit: nil, change: {
            $0.freeBytes = { _ in free.withLock { $0 } }
            $0.mayMakeCopies = { onPower.withLock { $0 } }
        })
        let size = { Int64(library.bytes[$0]!.count) }
        func preview() async throws -> SpacePreview { try await engine.previewOriginalsLimit(0) }
        // A video never has a small copy before there is a limit.
        var expected = SpacePreview(
            leaving: 2, leavingBytes: size("A.JPG") + size("B.JPG"), afterCopies: 1, afterCopiesBytes: size("V1.MP4"),
            copiesBlock: .lowSpace(gigabytes: 20))
        var now = try await preview()
        XCTAssertEqual(now, expected)
        XCTAssertTrue(now.startsAtOnce)
        free.withLock { $0 = 21 * gigabyte }
        expected.copiesBlock = nil
        now = try await preview()
        XCTAssertEqual(now, expected)
        onPower.withLock { $0 = false }
        expected.copiesBlock = .waitsForPower
        now = try await preview()
        XCTAssertEqual(now, expected)

        // Nothing has a small copy.
        try library.change("DELETE FROM localCopy")
        expected = SpacePreview(
            afterCopies: 3, afterCopiesBytes: size("A.JPG") + size("B.JPG") + size("V1.MP4"), copiesBlock: .waitsForPower)
        now = try await preview()
        XCTAssertEqual(now, expected)
        XCTAssertFalse(now.startsAtOnce)
        onPower.withLock { $0 = true }
        for (gigabytes, block, starts) in [
            (Int64(21), SpaceBlock?.none, true), (19, .lowSpaceForVideos, true), (9, .lowSpace(gigabytes: 10), false),
        ] {
            free.withLock { $0 = gigabytes * gigabyte }
            expected.copiesBlock = block
            now = try await preview()
            XCTAssertEqual(now, expected, "\(gigabytes) GB")
            XCTAssertEqual(now.startsAtOnce, starts, "\(gigabytes) GB")
        }
        // Without a small copy that is missing there is nothing to say about them.
        try library.change("UPDATE asset SET localPath = NULL WHERE kind = 'video'")
        try library.change("INSERT INTO localCopy (assetID, state, version, build, attempts, updatedAt) SELECT id, 'ready', 1, '1', 0, importedAt FROM asset")
        now = try await preview()
        XCTAssertEqual(now, SpacePreview(leaving: 2, leavingBytes: size("A.JPG") + size("B.JPG")))
    }

    /// A place is away, does not answer in time, or is a drive whose files nobody looked at yet: nothing can leave now, and the
    /// question must not say that it does. The person waits for it, so it does not wait for the place as long as an upload.
    func testTheQuestionKnowsThatAPlaceIsAway() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        let engine = try await library.open(limit: nil)
        let bytes = library.bytes.values.reduce(0) { $0 + Int64($1.count) }
        func block(_ id: String) -> SpaceBlock { .noAnswer(place: DestinationSettings.placeName(id: id, kind: nil)) }
        func expected(_ block: SpaceBlock?) -> SpacePreview { SpacePreview(leaving: 2, leavingBytes: bytes, block: block) }
        var now: SpacePreview
        for cloud in library.clouds.all {
            cloud.isDown = true
            now = try await engine.previewOriginalsLimit(0)
            XCTAssertEqual(now, expected(block(cloud.id)))
            XCTAssertFalse(now.startsAtOnce)
            cloud.isDown = false
        }
        now = try await engine.previewOriginalsLimit(0)
        XCTAssertEqual(now, expected(nil))

        library.clouds.cold.onVerify { _ in try? await Task.sleep(for: .seconds(60)) }
        let start = ContinuousClock.now
        now = try await engine.previewOriginalsLimit(0)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(12), "the app waits 15 seconds for its helper")
        XCTAssertEqual(now, expected(block("cold")))
        library.clouds.cold.onVerify(nil)

        // Nothing would leave: nobody is asked.
        for cloud in library.clouds.all { cloud.forgetLog() }
        now = try await engine.previewOriginalsLimit(bytes)
        XCTAssertEqual(now, SpacePreview())
        XCTAssertEqual(library.clouds.all.flatMap(\.verifies), [])

        library.mac.wrap = { $0.id == "cold" ? NewlyConnectedDrive(inner: $0) : $0 }
        now = try await library.open(limit: nil).previewOriginalsLimit(0)
        XCTAssertEqual(now, expected(block("cold")))
    }

    // MARK: - The way to the places

    /// Puts open uploads of small copies into the queue of a place that is away.
    private func fillQueue(_ library: SpaceLibrary, of place: String, count: Int, file: URL) throws {
        let id = try library.mac.id("B.JPG"), now = library.mac.clock.now()
        for index in 0..<count {
            _ = try library.mac.engine?.catalog.enqueue(UploadJob(
                assetID: id, role: .editing, destinationID: place, remoteKey: "2020/01/x\(index).edit.age", localFile: file.path,
                byteCount: 1, sha256Hex: "00", crc64: 0, updatedAt: now))
        }
    }

    func testAPlaceThatIsAwayDoesNotStopTheOther() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        try await library.open(limit: nil)
        let key = RemoteKeys.editing(try library.mac.asset("A.JPG"))
        try library.change("DELETE FROM uploadJob WHERE role = 'editing' AND destinationID = 'hot'")
        try library.clouds.hot.remove(key)
        let waiting = library.mac.root.appendingPathComponent("waiting.age")
        try Data([1]).write(to: waiting)
        try fillQueue(library, of: "cold", count: Engine.openCopyUploads, file: waiting)
        library.clouds.cold.isDown = true
        try await library.open(limit: nil, start: true)
        try await library.mac.wait("the copy in the other place", timeout: 15) { library.clouds.hot.names().contains(key) }
    }

    /// The encrypted file of an upload is gone: it never ends, and it must not count for ever.
    func testAnUploadWithoutItsFileMakesRoomForAnother() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        try await library.open(limit: nil)
        let key = RemoteKeys.editing(try library.mac.asset("A.JPG"))
        try library.change("DELETE FROM uploadJob WHERE role = 'editing' AND destinationID = 'hot'")
        try library.clouds.hot.remove(key)
        try fillQueue(library, of: "hot", count: Engine.openCopyUploads, file: library.mac.root.appendingPathComponent("gone.age"))
        let engine = try await library.open(limit: nil, start: true)
        try await library.mac.wait("the copy", timeout: 15) { library.clouds.hot.names().contains(key) }
        let left = try engine.catalog.allJobs().filter { $0.remoteKey.hasPrefix("2020/01/x") }
        XCTAssertEqual(Set(left.map(\.status)), [.retired])
    }

    /// Small copies go on while the photos themselves are stuck. The alarm is about the photos.
    func testASmallCopyIsNoUploadForTheAlarm() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(limit: nil)
        let before = try engine.catalog.jobTotals(destinationIDs: ["hot"]).lastVerifiedAt["hot"]
        try library.change(
            "UPDATE uploadJob SET updatedAt = ? WHERE role = 'editing'", [library.mac.clock.now().addingTimeInterval(3600)])
        XCTAssertEqual(try engine.catalog.jobTotals(destinationIDs: ["hot"]).lastVerifiedAt["hot"], before)
    }
}
