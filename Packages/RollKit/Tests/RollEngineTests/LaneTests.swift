import Foundation
@testable import RollCore
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// Several files at a time to one destination: which ones run, and that a pause, a delete, an error or a stop reaches
/// each of them.
final class LaneTests: XCTestCase, @unchecked Sendable {
    private static let large = UploadWorker.largeFile + 1

    // MARK: Which files run

    func testThreeFilesAtATimeInTheOrderOfTheQueue() async throws {
        let t = try LaneHarness(self)
        try t.add(["a", "b", "c", "d", "e"])
        let worker = await t.start()
        try await t.wait("three uploads") { t.place.running == ["a", "b", "c"] }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(t.place.running, ["a", "b", "c"])

        t.place.finish("b")
        try await t.wait("the next one") { t.place.running == ["a", "c", "d"] }
        t.place.finishAll()
        try await t.waitUntilVerified()
        XCTAssertEqual(t.place.uploads.sorted(), ["a", "b", "c", "d", "e"], "every file goes up once")
        XCTAssertEqual(t.place.mostRunning, 3)
        await worker.stop()
    }

    func testS3AndLocalFoldersTakeOneFileAtATime() async throws {
        for kind in [DestinationKind.s3, .local] {
            let t = try LaneHarness(self, kind: kind)
            try t.add(["a", "b", "c"])
            let worker = await t.start()
            try await t.wait("the first upload") { t.place.running == ["a"] }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(t.place.running, ["a"])
            t.place.finishAll()
            try await t.waitUntilVerified()
            XCTAssertEqual(t.place.uploads, ["a", "b", "c"])
            XCTAssertEqual(t.place.mostRunning, 1)
            await worker.stop()
        }
    }

    func testASmallFileDoesNotWaitBehindLongVideos() async throws {
        let t = try LaneHarness(self)
        try t.add(["video1", "video2", "video3"], bytes: Self.large)
        try t.add(["photo1", "photo2"])
        let worker = await t.start()
        try await t.wait("a photo next to two videos") { t.place.running == ["video1", "video2", "photo1"] }
        t.place.finish("photo1")
        try await t.wait("the next photo") { t.place.running == ["video1", "video2", "photo2"] }
        t.place.finish("photo2")
        try await t.wait("the photo to end") { t.place.running == ["video1", "video2"] }

        // The third video leaves the last lane to a photo that comes later.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(t.place.running, ["video1", "video2"])
        try t.add(["photo3"])
        worker.wake()
        try await t.wait("the late photo") { t.place.running == ["video1", "video2", "photo3"] }
        t.place.finish("video1")
        try await t.wait("the third video") { t.place.running == ["video2", "photo3", "video3"] }
        t.place.finishAll()
        try await t.waitUntilVerified()
        await worker.stop()
    }

    // MARK: Pause, network, delete, stop

    func testAPauseStopsEveryFileAndResumeContinuesThem() async throws {
        let t = try LaneHarness(self)
        try t.add(["a", "b", "c", "d"])
        let worker = await t.start()
        try await t.wait("three uploads with a saved state") {
            t.place.running == ["a", "b", "c"] && t.jobs().prefix(3).allSatisfy { $0.resumeState != nil }
        }
        t.policy.setUserPaused(true)
        await worker.cancelForPause()
        try await t.wait("every upload to stop") { t.place.running.isEmpty }
        try await t.wait("the jobs to wait again") { t.jobs().allSatisfy { $0.status == .pending } }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(t.place.uploads, ["a", "b", "c"], "nothing starts during the pause")
        let paused = await worker.snapshot()
        XCTAssertEqual(paused.pause, .userPaused)
        XCTAssertEqual(paused.bytesPerSecond, 0)
        XCTAssertTrue(paused.inFlight.isEmpty)

        t.place.finishAll()
        t.policy.setUserPaused(false)
        worker.wake()
        try await t.waitUntilVerified()
        XCTAssertEqual(t.place.resumed, ["a", "b", "c"])
        await worker.stop()
    }

    func testLowDataModeStopsEveryFileAndAShortBreakDoesNot() async throws {
        let t = try LaneHarness(self, idlePoll: .milliseconds(800))
        try t.add(["a", "b", "c"])
        let worker = await t.start()
        try await t.wait("three uploads") { t.place.running.count == 3 }

        t.network.withLock { $0 = .unsatisfied }
        worker.wake()
        try await Task.sleep(for: .milliseconds(200))
        t.network.withLock { $0 = .satisfied(expensive: false, constrained: false) }
        worker.wake()
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(t.place.uploads.count, 3, "a short break stops nothing")
        XCTAssertEqual(t.place.running.count, 3)

        t.network.withLock { $0 = .satisfied(expensive: false, constrained: true) }
        try await t.wait("every upload to stop") { t.place.running.isEmpty }
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.pause, .expensiveNetwork)
        XCTAssertNil(snapshot.lastError, "waiting is not an error")

        t.place.finishAll()
        t.network.withLock { $0 = .satisfied(expensive: false, constrained: false) }
        worker.wake()
        try await t.waitUntilVerified()
        await worker.stop()
    }

    func testADeleteStopsOnlyItsOwnFile() async throws {
        let t = try LaneHarness(self)
        try t.add(["a", "b", "c", "d"])
        let worker = await t.start()
        try await t.wait("three uploads") { t.place.running == ["a", "b", "c"] }
        var deleted = try XCTUnwrap(t.jobs().first { $0.remoteKey == "b" })
        deleted.status = .cancelled
        try t.catalog.update(deleted)
        try await t.wait("the next file in its place") { t.place.running == ["a", "c", "d"] }
        t.place.finishAll()
        try await t.wait("the others to verify") { t.jobs().filter { $0.status == .verified }.count == 3 }
        XCTAssertEqual(t.jobs().first { $0.remoteKey == "b" }?.status, .cancelled)
        XCTAssertFalse(t.place.stored.contains("b"))
        let snapshot = await worker.snapshot()
        XCTAssertNil(snapshot.lastError)
        await worker.stop()
    }

    func testStopEndsEveryFileAndTheConnections() async throws {
        let t = try LaneHarness(self)
        try t.add(["a", "b", "c", "d"])
        let worker = await t.start()
        try await t.wait("three uploads") { t.place.running.count == 3 }
        await worker.stop()
        XCTAssertTrue(t.place.running.isEmpty, "stop returns after every upload ended")
        XCTAssertEqual(t.place.closed, 1)
        XCTAssertTrue(t.jobs().allSatisfy { $0.status == .pending })
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(t.place.uploads.count, 3)
    }

    // MARK: Errors

    func testAFileThatHangsBlocksOnlyItsLaneAndNeverRunsTwice() async throws {
        let t = try LaneHarness(self, watchdog: WatchdogTimings(
            firstByte: .milliseconds(400), stall: .milliseconds(400), tick: .milliseconds(50),
            minimumBytesPerSecond: 1 << 40))
        t.place.set("b", .hangs)
        try t.add(["a", "b", "c", "d", "e"])
        let worker = await t.start()
        try await t.wait("the watchdog to give up on it") {
            t.jobs().first { $0.remoteKey == "b" }?.status == .failed
        }
        try await t.wait("another file in its lane") { t.place.running == ["a", "b", "c", "d"] }
        // Its retry is due, but the first call still runs.
        t.now.withLock { $0 += 7200 }
        t.place.finish("a")
        try await t.wait("the next file") { t.place.running == ["b", "c", "d", "e"] }
        t.place.finish("c")
        try await t.wait("the file to end") { t.place.running == ["b", "d", "e"] }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(t.place.uploads.filter { $0 == "b" }.count, 1)
        let busy = await worker.busyJobIDs()
        XCTAssertTrue(busy.contains(try XCTUnwrap(t.jobs().first { $0.remoteKey == "b" }?.id)), "a purge waits for it")

        t.place.finishAll()
        try await t.waitUntilVerified()
        XCTAssertEqual(t.place.mostOfOneFile, 1)
        await worker.stop()
    }

    func testAWrongPasswordIsTriedWithOneFileAtATime() async throws {
        let t = try LaneHarness(self)
        for key in ["a", "b", "c", "d"] { t.place.set(key, .fails(.authenticationFailed)) }
        try t.add(["a", "b", "c", "d"])
        let worker = await t.start()
        try await t.wait("every file to fail") { t.jobs().allSatisfy { $0.status == .failed } }
        XCTAssertEqual(t.place.mostRunning, 1)
        var snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.reachable, false)

        // The password is right again: three at a time.
        for key in ["a", "b", "c", "d"] { t.place.set(key, .waits) }
        t.now.withLock { $0 += 7200 }
        try await t.wait("three uploads") { t.place.running == ["a", "b", "c"] }
        snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.reachable, true)
        XCTAssertNil(snapshot.lastError)
        t.place.finishAll()
        try await t.waitUntilVerified()
        await worker.stop()
    }

    func testOneBrokenConnectionDoesNotMakeThePlaceUnreachable() async throws {
        let t = try LaneHarness(self)
        t.place.set("b", .breaks)
        try t.add(["a", "b", "c", "d"])
        let worker = await t.start()
        try await t.wait("the upload to fail and the next to start") { t.place.running == ["a", "c", "d"] }
        try await t.wait("the others to say that the place is there") {
            let snapshot = await worker.snapshot()
            return snapshot.reachable == true && snapshot.lastError == nil
        }
        XCTAssertEqual(t.jobs().first { $0.remoteKey == "b" }?.status, .failed)
        t.place.set("b", .waits)
        t.now.withLock { $0 += 7200 }
        t.place.finishAll()
        try await t.waitUntilVerified()
        await worker.stop()
    }

    // MARK: A moved destination

    func testChecksOfAMovedPlaceNeverRunNextToUploads() async throws {
        let t = try LaneHarness(self)
        let old = ["old1", "old2", "old3", "old4"]
        try t.add(old, relocated: true)
        try t.add(["new1", "new2"])
        t.place.store(old + ["old5"])
        t.place.holdChecks(["old2", "old3", "old4"])
        let worker = await t.start()
        try await t.wait("three checks at a time") { t.place.checking == ["old2", "old3", "old4"] }
        t.place.holdChecks(["old4"])
        try await t.wait("two checks to end") { t.jobs().filter { $0.status == .verified }.count == 3 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(t.place.uploads.isEmpty, "an upload would make the folder that a check looks for")
        t.place.holdChecks([])
        try await t.wait("the uploads after the checks") { t.place.running == ["new1", "new2"] }

        // The other way round: a check waits for the uploads.
        try t.add(["old5"], relocated: true)
        worker.wake()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(t.jobs().last?.status, .pending)
        t.place.finishAll()
        try await t.waitUntilVerified()
        XCTAssertEqual(t.place.uploads, ["new1", "new2"])
        XCTAssertFalse(t.place.mixed)
        await worker.stop()
    }

    func testAMissingNewPlaceStopsWithoutTouchingAJob() async throws {
        let t = try LaneHarness(self)
        try t.add(["old1", "old2"], relocated: true)
        try t.add(["new1"])
        t.place.setRootExists(false)
        let worker = await t.start()
        try await t.wait("the pause") {
            if case .destinationError = await worker.snapshot().pause { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(t.place.uploads.isEmpty)
        XCTAssertTrue(t.jobs().allSatisfy { $0.status == .pending })
        await worker.stop()
    }

    // MARK: Progress

    func testBytesAndSpeedAddUp() async throws {
        let t = try LaneHarness(self)
        try t.add(["a", "b", "c"], bytes: 40_000_000)
        t.place.setSpeed(200_000)  // per 20 ms and file: at most 10 MB/s
        let worker = await t.start()
        try await t.wait("three uploads") { t.place.running.count == 3 }
        try await Task.sleep(for: .milliseconds(1500))
        let snapshot = await worker.snapshot()
        XCTAssertEqual(snapshot.inFlight.count, 3)
        XCTAssertTrue(snapshot.inFlight.values.allSatisfy { $0 > 1_000_000 })
        let sum = Double(snapshot.inFlight.values.reduce(0, +))
        XCTAssertGreaterThan(snapshot.bytesPerSecond, sum / 4, "the speed is the speed of all three")
        XCTAssertLessThan(snapshot.bytesPerSecond, 31_000_000)
        await worker.stop()
    }

    func testBytesOfAnEarlierAttemptAreNoSpeed() async throws {
        let live = LiveTransfers(window: .seconds(8))
        live.begin(1, resumed: true)
        XCTAssertFalse(live.report(1, bytes: 900_000_000), "nothing moved yet")
        live.begin(2, resumed: false)
        XCTAssertTrue(live.report(2, bytes: 1_000_000))
        XCTAssertFalse(live.report(1, bytes: 901_000_000))
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertFalse(live.report(2, bytes: 2_000_000))
        XCTAssertEqual(live.bytes, [1: 901_000_000, 2: 2_000_000])
        XCTAssertGreaterThan(live.bytesPerSecond, 1_000_000)
        XCTAssertLessThan(live.bytesPerSecond, 3_000_000)
        live.end(1)
        live.end(2)
        XCTAssertFalse(live.report(2, bytes: 3_000_000), "a late report of a call that was given up")
        XCTAssertTrue(live.bytes.isEmpty)
    }

    /// A checksum of a long video runs on the server after the last byte, without any report.
    func testTheWatchdogWaitsForTheChecksumAfterTheLastByte() async throws {
        let timings = WatchdogTimings(firstByte: .milliseconds(200), stall: .milliseconds(200), tick: .milliseconds(20))
        for (bytes, ends) in [(Int64(25_000_000), true), (0, false)] {
            let result = await Watchdog.run(timings, progressBased: true) { mark in
                if bytes > 0 { mark.allowChecksum(ofBytes: bytes) }
                mark.touch()
                try await Task.sleep(for: .milliseconds(700))
            }.result
            XCTAssertEqual((try? result.get()) != nil, ends)
        }
    }

    // MARK: With the engine

    private func sftp(_ path: String) -> DestinationSettings {
        DestinationSettings(
            id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: path,
            hostKey: FakeSFTP.presented)
    }

    /// Two places on one login share six connections. Their uploads leave two of them, so that a delete, a restore or a
    /// connection test does not wait for the end of a long video.
    func testTwoPlacesOnOneLoginLeaveRoomForOtherCalls() async throws {
        let h = try EngineHarness(self)
        var other = sftp("other")
        other.id = "cold"
        h.config.destinations = [sftp("roll"), other]
        let hot = LanePlace(id: "hot"), cold = LanePlace(id: "cold")
        let engine = try h.makeEngine(destination: { settings, _ in settings.id == "hot" ? hot : cold })
        let card = try h.makeCard(names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        try await h.importCard(card, into: engine)
        try await h.wait(timeout: 30, "uploads to both") { hot.running.count >= 2 && cold.running.count >= 2 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual([hot.mostRunning, cold.mostRunning], [2, 2])
        hot.finishAll()
        cold.finishAll()
        try await h.drain(engine)
        XCTAssertEqual([hot.mostRunning, cold.mostRunning], [2, 2])
    }

    /// The backup page adds up every file in flight. Another place: every upload to the old one stops, and all files
    /// go to the new one.
    func testTheEngineAddsUpAndAChangedPlaceGetsEverything() async throws {
        let h = try EngineHarness(self)
        h.config.destinations[0] = sftp("old")
        let old = LanePlace(id: "hot"), new = LanePlace(id: "hot")
        new.finishAll()
        let engine = try h.makeEngine(destination: { settings, _ in
            if settings.kind == .local {
                return LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            }
            return settings.path == "old" ? old : new
        })
        let card = try h.makeCard(names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        try await h.importCard(card, into: engine)
        try await h.wait(timeout: 30, "three uploads at once") { old.running.count == 3 }
        let verified = try engine.catalog.allJobs().filter { $0.destinationID == "hot" && $0.status == .verified }
        XCTAssertTrue(verified.isEmpty)
        try await h.wait(timeout: 10, "the sum of the files in flight") {
            let hot = await engine.backupProgress().hot
            return hot.bytesDone > 0 && hot.bytesDone <= hot.bytesTotal
        }

        try await engine.saveDestination(sftp("new"), secret: nil)
        XCTAssertTrue(old.running.isEmpty)
        let uploadsToOld = old.uploads.count
        try await h.drain(engine)
        XCTAssertEqual(old.uploads.count, uploadsToOld)
        let keys = Set(try engine.catalog.allJobs().filter { $0.destinationID == "hot" }.map(\.remoteKey))
        XCTAssertEqual(new.stored, keys)
        XCTAssertEqual(new.mostOfOneFile, 1)
        let hot = await engine.backupProgress().hot
        XCTAssertEqual(hot.bytesDone, hot.bytesTotal)
    }
}

/// A worker with a catalog and files in a temporary folder, and a place that a test controls.
private final class LaneHarness: @unchecked Sendable {
    let place = LanePlace(id: "hot")
    let catalog: Catalog
    let policy: PowerNetworkPolicy
    let network = Shared(NetworkState.satisfied(expensive: false, constrained: false))
    let now = Shared(Date(timeIntervalSince1970: 1_800_000_000))
    private let directory: URL
    private let kind: DestinationKind
    private let idlePoll: Duration
    private let watchdog: WatchdogTimings

    final class Shared<T: Sendable>: Sendable {
        private let value: Mutex<T>
        init(_ value: T) { self.value = Mutex(value) }
        func withLock<R: Sendable>(_ body: (inout T) -> R) -> R { value.withLock { body(&$0) } }
    }

    init(
        _ test: XCTestCase, kind: DestinationKind = .sftp, idlePoll: Duration = .milliseconds(50),
        watchdog: WatchdogTimings = .standard
    ) throws {
        self.kind = kind
        self.idlePoll = idlePoll
        self.watchdog = watchdog
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("LaneTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        catalog = try Catalog(path: directory.appendingPathComponent("catalog.sqlite"))
        policy = PowerNetworkPolicy(
            keysPresent: { true }, network: { [network] in network.withLock { $0 } },
            battery: { BatteryState(onBattery: false, level: 1) })
        let directory = self.directory
        test.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    }

    func add(_ keys: [String], bytes: Int64 = 1000, relocated: Bool = false) throws {
        for key in keys {
            let file = directory.appendingPathComponent(key)
            if !relocated {
                FileManager.default.createFile(atPath: file.path, contents: nil)
                try FileHandle(forWritingTo: file).truncate(atOffset: UInt64(bytes))
            }
            var job = UploadJob(
                assetID: nil, role: .original, destinationID: "hot", remoteKey: key, localFile: file.path,
                byteCount: bytes, sha256Hex: String(repeating: "0", count: 64), crc64: 0, updatedAt: now.withLock { $0 })
            if relocated { job.lastError = Catalog.relocatedMarker + "moved" }
            _ = try catalog.enqueue(job)
        }
    }

    func start() async -> UploadWorker {
        let worker = UploadWorker(
            settings: DestinationSettings(id: "hot", kind: kind, hostKey: FakeSFTP.presented), destination: place,
            catalog: catalog, staging: StagingStore(directory: directory, catalog: catalog), policy: policy,
            clock: { [now] in now.withLock { $0 } }, timings: watchdog, idlePoll: idlePoll, onChange: {})
        await worker.start()
        return worker
    }

    func jobs() -> [UploadJob] { (try? catalog.allJobs()) ?? [] }

    func wait(
        _ what: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what); running \(place.running)", file: file, line: line)
        throw CancellationError()
    }

    func waitUntilVerified(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait("every job to verify", file: file, line: line) { jobs().allSatisfy { $0.status == .verified } }
    }
}

/// A place whose uploads send a part, and then wait until the test lets them finish.
private final class LanePlace: Destination, RootChecking, ConnectionKeeping {
    enum Behaviour {
        case waits
        /// Sends nothing and does not listen to a cancellation, until the test lets it finish.
        case hangs
        case fails(DestinationError)
        /// Sends a part, then the connection is gone.
        case breaks
    }
    private struct State {
        var behaviour: [String: Behaviour] = [:]
        var running: [String] = []
        var checking: [String] = []
        var uploads: [String] = []
        var resumed: [String] = []
        var stored: Set<String> = []
        var finished: Set<String> = []
        var allFinish = false
        var heldChecks: Set<String> = []
        var rootExists = true
        var step: Int64 = 1
        var mostRunning = 0
        var mostOfOneFile = 0
        var mixed = false
        var closed = 0
    }
    let id: String
    private let state = Mutex(State())
    init(id: String) { self.id = id }

    /// The uploads that run now. Lanes that open together are tasks of their own: any of them can be the first one here.
    var running: Set<String> { state.withLock { Set($0.running) } }
    var checking: [String] { state.withLock { $0.checking } }
    var uploads: [String] { state.withLock { $0.uploads } }
    var resumed: Set<String> { state.withLock { Set($0.resumed) } }
    var stored: Set<String> { state.withLock { $0.stored } }
    var mostRunning: Int { state.withLock { $0.mostRunning } }
    var mostOfOneFile: Int { state.withLock { $0.mostOfOneFile } }
    var mixed: Bool { state.withLock { $0.mixed } }
    var closed: Int { state.withLock { $0.closed } }
    func set(_ key: String, _ behaviour: Behaviour) { state.withLock { $0.behaviour[key] = behaviour } }
    func finish(_ key: String) { state.withLock { _ = $0.finished.insert(key) } }
    func finishAll() { state.withLock { $0.allFinish = true } }
    func store(_ keys: [String]) { state.withLock { $0.stored.formUnion(keys) } }
    func holdChecks(_ keys: Set<String>) { state.withLock { $0.heldChecks = keys } }
    func setRootExists(_ exists: Bool) { state.withLock { $0.rootExists = exists } }
    /// Bytes per report (every 20 ms).
    func setSpeed(_ step: Int64) { state.withLock { $0.step = step } }

    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        let behaviour = state.withLock { s -> Behaviour in
            s.running.append(r.key)
            s.uploads.append(r.key)
            if resume != nil { s.resumed.append(r.key) }
            s.mostRunning = max(s.mostRunning, s.running.count)
            s.mostOfOneFile = max(s.mostOfOneFile, s.running.count { $0 == r.key })
            if !s.checking.isEmpty { s.mixed = true }
            return s.behaviour[r.key] ?? .waits
        }
        defer { state.withLock { s in _ = s.running.remove(at: s.running.firstIndex(of: r.key)!) } }
        if case .fails(let error) = behaviour { throw error }
        var sent: Int64 = 0
        while !state.withLock({ $0.allFinish || $0.finished.contains(r.key) }) {
            if case .hangs = behaviour {
                await withCheckedContinuation { done in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { done.resume() }
                }
                continue
            }
            sent = min(r.byteCount - 1, sent + state.withLock { $0.step })
            progress(TransferProgress(bytesDone: sent, bytesTotal: r.byteCount))
            try await saveResume(Data("half".utf8))
            if case .breaks = behaviour, sent > 3 { throw DestinationError.unreachable("connection reset") }
            try await Task.sleep(for: .milliseconds(20))
        }
        progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
        state.withLock { _ = $0.stored.insert(r.key) }
    }

    func verify(_ r: UploadRequest) async throws -> Bool {
        state.withLock { (s: inout State) -> Void in
            // A file that was not uploaded here is a check of a moved place.
            if s.uploads.contains(r.key) { return }
            s.checking.append(r.key)
            if !s.running.isEmpty { s.mixed = true }
        }
        defer { state.withLock { s in s.checking.removeAll { $0 == r.key } } }
        while state.withLock({ $0.heldChecks.contains(r.key) }) { try await Task.sleep(for: .milliseconds(10)) }
        return state.withLock { $0.stored.contains(r.key) }
    }

    func rootExists() async throws -> Bool { state.withLock { $0.rootExists } }
    func closeIdleConnections() { state.withLock { $0.closed += 1 } }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        throw DestinationError.misconfigured("not in this test")
    }
    func list(prefix: String) async throws -> [RemoteObject] { [] }
    func checkConnection() async throws {}
}
