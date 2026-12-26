import Foundation
import Synchronization
import XCTest
@testable import RollSync

/// Uploads to an in-process server that behaves like a Storage Box (`SFTPBox`): connections that are used again, the
/// long pipeline, and what a cut, a cancellation or an old `.partial` leaves behind.
final class SFTPReuseTests: XCTestCase, @unchecked Sendable {
    private var box: SFTPBox!
    private var directory: URL!

    override func setUp() async throws {
        box = try await SFTPBox.start()
        directory = try TestFiles.makeTempDirectory()
    }

    override func tearDown() async throws {
        box.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func request(_ name: String, bytes: Int = 100_000, folder: String = "2026/12") throws -> UploadRequest {
        try TestFiles.makeRequest(
            data: TestFiles.randomData(count: bytes), in: directory, key: "\(folder)/\(name).age")
    }

    private func store(_ r: UploadRequest, on destination: SFTPDestination, resume: Data? = nil) async throws {
        try await destination.upload(r, resume: resume, saveResume: { _ in }, progress: { _ in })
    }

    /// The object is complete, and no `.partial` of it is left.
    private func assertStored(_ r: UploadRequest, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: box.file(r.key)), try Data(contentsOf: r.localFile), file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.file(r.key + ".partial").path), file: file, line: line)
    }

    private func assertUnreachable(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("the call must fail", file: file, line: line)
        } catch DestinationError.unreachable {
        } catch {
            XCTFail("expected unreachable, got \(error)", file: file, line: line)
        }
    }

    // MARK: Connections are used again

    func testUploadsChecksAndListsUseOneLogin() async throws {
        let destination = box.destination()
        for index in 0..<4 {
            let r = try request("photo\(index)")
            try await store(r, on: destination)
            let verified = try await destination.verify(r)
            XCTAssertTrue(verified)
            try assertStored(r)
        }
        let listed = try await destination.list(prefix: "2026/")
        XCTAssertEqual(listed.count, 4)
        XCTAssertEqual(box.log.logins, 1)
        XCTAssertEqual(box.log.connections, 1)
        XCTAssertEqual(box.count(.exec), 8, "both checksums of every file: the .partial before its rename, and verify")
        XCTAssertEqual(box.count(.mkdir), 3, "a folder is made once")
    }

    func testParallelUploadsUseTheirConnectionsAgain() async throws {
        let destination = box.destination()
        box.setDelay(.milliseconds(5))
        for round in 0..<3 {
            let requests = try (0..<3).map { try request("r\(round)-\($0)") }
            try await withThrowingTaskGroup(of: Void.self) { group in
                for r in requests { group.addTask { try await self.store(r, on: destination) } }
                try await group.waitForAll()
            }
            for r in requests { try assertStored(r) }
        }
        XCTAssertEqual(box.log.logins, 3)
        XCTAssertEqual(destination.pool.count, 3)
    }

    func testNeverMoreThanSixConnectionsWithTheConnectionTest() async throws {
        let destination = box.destination()
        box.setDelay(.milliseconds(5))
        let requests = try (0..<14).map { try request("many\($0)") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, r) in requests.enumerated() {
                group.addTask { try await self.store(r, on: destination) }
                if index % 3 == 0 { group.addTask { try await destination.checkConnection() } }
            }
            try await group.waitForAll()
        }
        for r in requests { try assertStored(r) }
        XCTAssertLessThanOrEqual(box.client.mostOpen, 6)
        XCTAssertEqual(destination.connectionLimit.available, SFTPDestination.maxConnections)
    }

    func testTheConnectionTestLogsInAgain() async throws {
        let destination = box.destination()
        try await store(try request("first"), on: destination)
        box.setPassword("changed")
        do {
            try await destination.checkConnection()
            XCTFail("the password is wrong now")
        } catch {
            XCTAssertEqual(error as? DestinationError, .authenticationFailed)
        }
        XCTAssertEqual(box.log.refusedLogins, 1)
    }

    func testAnUnusedConnectionCloses() async throws {
        let destination = box.destination(timings: .init(idleTimeout: .milliseconds(300)))
        try await store(try request("first"), on: destination)
        XCTAssertEqual(box.log.open, 1)
        try await waitUntil { self.box.log.open == 0 }
        XCTAssertEqual(destination.pool.count, 0)
        try await store(try request("second"), on: destination)
        XCTAssertEqual(box.log.logins, 2)
    }

    func testADestinationThatGoesAwayClosesItsConnections() async throws {
        var destination: SFTPDestination? = box.destination()
        try await store(try request("first"), on: destination!)
        XCTAssertEqual(box.log.open, 1)
        destination = nil
        try await waitUntil { self.box.log.open == 0 }

        let other = box.destination()
        try await store(try request("second"), on: other)
        other.closeIdleConnections()
        try await waitUntil { self.box.log.open == 0 }
    }

    func testAfterAnErrorTheNextCallLogsInAgain() async throws {
        let destination = box.destination()
        let r = try request("first")
        box.onRequest { $0.kind == .exec ? .fail(1) : .normal }
        await assertUnreachable { try await self.store(r, on: destination) }
        XCTAssertEqual(destination.pool.count, 0)
        try await waitUntil { self.box.log.open == 0 }

        box.onRequest { _ in .normal }
        try await store(r, on: destination)
        try assertStored(r)
        XCTAssertEqual(box.log.logins, 2)
    }

    func testAConnectionTheServerClosedIsReplacedWithoutAnError() async throws {
        let destination = box.destination()
        try await store(try request("first"), on: destination)
        box.cutAll()
        try await waitUntil { self.box.log.open == 0 }
        try await Task.sleep(for: .milliseconds(50))
        let r = try request("second")
        try await store(r, on: destination)
        try assertStored(r)
        XCTAssertEqual(box.log.logins, 2)
    }

    func testAKeptConnectionThatNoLongerAnswersIsReplaced() async throws {
        let destination = box.destination(timings: .init(tryAfter: .zero, tryTimeout: .milliseconds(300)))
        try await store(try request("first"), on: destination)
        // The network went away without a word: nothing comes back on the first connection.
        box.onRequest { $0.connection == 1 ? .silence : .normal }
        let r = try request("second")
        let start = ContinuousClock.now
        try await store(r, on: destination)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        try assertStored(r)
        try await waitUntil { self.box.log.open == 1 }
        XCTAssertEqual(destination.pool.count, 1, "the new connection is kept")
    }

    func testAConnectionThatListedManyFoldersIsGivenUp() async throws {
        let destination = box.destination()
        try await store(try request("first", folder: "keys"), on: destination)
        for _ in 0..<40 { _ = try await destination.list(prefix: "keys/") }
        XCTAssertEqual(box.log.logins, 2)
        XCTAssertEqual(box.log.mostOpen, 1)
    }

    // MARK: Pipeline and resume

    func testManyWritesAreOnTheWayButNeverMoreThanTheWindow() async throws {
        let destination = box.destination()
        box.setDelay(.milliseconds(60))
        let r = try request("video", bytes: 20_000_000)
        let recorder = ResumeRecorder()
        try await destination.upload(r, resume: nil, saveResume: { recorder.record($0) }, progress: { _ in })
        try assertStored(r)
        XCTAssertGreaterThan(box.log.mostUnanswered, 4 << 20, "the old pipeline had 512,000 bytes")
        XCTAssertLessThanOrEqual(box.log.mostUnanswered, 8 << 20)
        XCTAssertEqual(try SFTPResumeState.decode(XCTUnwrap(recorder.last)).offset, 20_000_000)
    }

    /// The first build had 16 × 32,000 bytes in flight. Its state is `{"offset":n}`, and the bytes after it can have holes.
    func testAPartialOfTheFirstBuildGoesOn() async throws {
        let destination = box.destination()
        let r = try request("old", bytes: 12_000_000)
        let data = try Data(contentsOf: r.localFile)
        let saved = 8_388_608
        var partial = data.prefix(saved + 512_000)
        partial.replaceSubrange((saved + 32_000)..<(saved + 96_000), with: Data(count: 64_000))
        try write(partial, asPartialOf: r)

        let progress = ProgressRecorder()
        try await destination.upload(
            r, resume: Data("{\"offset\":\(saved)}".utf8), saveResume: { _ in }, progress: { progress.record($0) })
        XCTAssertEqual(progress.values.first?.bytesDone, Int64(saved), "nothing before the saved offset is sent again")
        try assertStored(r)
    }

    /// Without a saved state the end of the `.partial` is not trusted: neither the window of the first build nor ours.
    func testAPartialWithoutAStateGoesOnBeforeItsHoles() async throws {
        for hole in [512_000, SFTPDestination.maxWritesInFlight * SFTPDestination.writeSize] {
            let destination = box.destination()
            let r = try request("hole\(hole)", bytes: 12_000_000)
            var partial = try Data(contentsOf: r.localFile).prefix(10_000_000)
            partial.replaceSubrange((10_000_000 - hole)..<(10_000_000 - 32_000), with: Data(count: hole - 32_000))
            try write(partial, asPartialOf: r)
            let progress = ProgressRecorder()
            try await destination.upload(r, resume: nil, saveResume: { _ in }, progress: { progress.record($0) })
            XCTAssertGreaterThan(try XCTUnwrap(progress.values.first?.bytesDone), 1_000_000)
            try assertStored(r)
        }
    }

    /// A state that is wrong is found by the checksum before the rename, and the next try starts again.
    func testAWrongPartialIsNeverRenamed() async throws {
        let destination = box.destination()
        let r = try request("wrong", bytes: 3_000_000)
        try write(TestFiles.randomData(count: 3_000_000), asPartialOf: r)
        let recorder = ResumeRecorder()
        do {
            try await destination.upload(
                r, resume: SFTPResumeState(offset: 2_000_000).encoded(), saveResume: { recorder.record($0) },
                progress: { _ in })
            XCTFail("the checksum of the .partial is wrong")
        } catch {
            XCTAssertEqual(error as? DestinationError, .verificationMismatch)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.file(r.key).path))
        XCTAssertEqual(box.count(.rename), 0)
        try await store(r, on: destination, resume: recorder.last)
        try assertStored(r)
    }

    func testAnotherFileUnderTheKeyIsNeverReplaced() async throws {
        let destination = box.destination()
        let r = try request("taken")
        try FileManager.default.createDirectory(
            at: box.file(r.key).deletingLastPathComponent(), withIntermediateDirectories: true)
        let other = TestFiles.randomData(count: 100_000)
        try other.write(to: box.file(r.key))
        do {
            try await store(r, on: destination)
            XCTFail("the key is taken")
        } catch {
            XCTAssertEqual(error as? DestinationError, .remoteFileChanged)
        }
        XCTAssertEqual(try Data(contentsOf: box.file(r.key)), other)
        let verified = try await destination.verify(r)
        XCTAssertFalse(verified)
    }

    /// An upload that was stopped after its rename checks the whole object first. That takes minutes for a long video,
    /// and the engine gives up on a call that reports nothing.
    func testTheCheckOfAFinishedObjectIsReportedBeforeItRuns() async throws {
        let destination = box.destination()
        let r = try request("finished")
        try await store(r, on: destination)
        let checks = box.count(.exec)
        box.onRequest { $0.kind == .exec ? .silence : .normal }
        let progress = ProgressRecorder()
        let upload = Task {
            try await destination.upload(r, resume: nil, saveResume: { _ in }, progress: { progress.record($0) })
        }
        try await waitUntil { self.box.count(.exec) > checks }
        XCTAssertEqual(progress.values.last?.bytesDone, r.byteCount)
        upload.cancel()
        _ = await upload.result
    }

    // MARK: Cuts

    func testACutWithThreeUploadsOnTheWay() async throws {
        let destination = box.destination()
        box.setDelay(.milliseconds(30))
        let requests = try (0..<3).map { try request("cut\($0)", bytes: 30_000_000) }
        let saved = requests.map { _ in ResumeRecorder() }
        let uploads = zip(requests, saved).map { r, recorder in
            Task { try await destination.upload(r, resume: nil, saveResume: { recorder.record($0) }, progress: { _ in }) }
        }
        try await waitUntil { saved.allSatisfy { $0.last != nil } }
        box.cutAll()
        for upload in uploads { await assertUnreachable { try await upload.value } }
        XCTAssertEqual(destination.pool.count, 0)
        XCTAssertEqual(destination.connectionLimit.available, SFTPDestination.maxConnections)
        XCTAssertEqual(box.count(.rename), 0)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (r, recorder) in zip(requests, saved) {
                group.addTask {
                    let progress = ProgressRecorder()
                    try await destination.upload(r, resume: recorder.last, saveResume: { _ in }, progress: { progress.record($0) })
                    XCTAssertGreaterThanOrEqual(progress.values.first?.bytesDone ?? 0, 4 << 20)
                }
            }
            try await group.waitForAll()
        }
        for r in requests { try assertStored(r) }
        XCTAssertEqual(box.log.logins, 6)
    }

    func testARenameWhoseReplyIsLostIsNotAnError() async throws {
        let destination = box.destination()
        let r = try request("lost")
        box.onRequest { $0.kind == .rename ? .doAndCut : .normal }
        await assertUnreachable { try await self.store(r, on: destination) }
        box.onRequest { _ in .normal }
        let writes = box.count(.write)
        try await store(r, on: destination)
        try assertStored(r)
        XCTAssertEqual(box.count(.write), writes, "the object was complete")
    }

    // MARK: Cancellation

    /// Starts an upload, cancels it when the server got a request of this kind (and answers nothing), and returns the
    /// saved state.
    private func cancelUpload(
        of r: UploadRequest, on destination: SFTPDestination, at kind: SFTPBox.Request.Kind, answer: SFTPBox.Answer
    ) async throws -> Data? {
        box.onRequest { $0.kind == kind ? answer : .normal }
        let recorder = ResumeRecorder()
        let before = box.count(kind)
        let upload = Task {
            try await destination.upload(r, resume: nil, saveResume: { recorder.record($0) }, progress: { _ in })
        }
        try await waitUntil { self.box.count(kind) > before }
        let start = ContinuousClock.now
        upload.cancel()
        do {
            try await upload.value
            XCTFail("a cancelled upload must throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertEqual(destination.pool.count, 0, "a connection with a request on the way is never kept")
        XCTAssertEqual(destination.connectionLimit.available, SFTPDestination.maxConnections)
        try await waitUntil { self.box.log.open == 0 }
        box.onRequest { _ in .normal }
        return recorder.last
    }

    func testCancelDuringTheChecksum() async throws {
        let destination = box.destination()
        let r = try request("checksum", bytes: 5_000_000)
        let saved = try await cancelUpload(of: r, on: destination, at: .exec, answer: .silence)
        let writes = box.count(.write)
        try await store(r, on: destination, resume: saved)
        try assertStored(r)
        XCTAssertLessThanOrEqual(box.count(.write) - writes, 3, "only the last 64 KiB are sent again")
    }

    func testCancelDuringARenameThatHappens() async throws {
        let destination = box.destination()
        let r = try request("renamed")
        let saved = try await cancelUpload(of: r, on: destination, at: .rename, answer: .doInSilence)
        let writes = box.count(.write)
        try await store(r, on: destination, resume: saved)
        try assertStored(r)
        XCTAssertEqual(box.count(.write), writes)
    }

    func testCancelDuringARenameThatDoesNotHappen() async throws {
        let destination = box.destination()
        let r = try request("not-renamed")
        let saved = try await cancelUpload(of: r, on: destination, at: .rename, answer: .silence)
        try await store(r, on: destination, resume: saved)
        try assertStored(r)
    }

    func testCancelOfACheck() async throws {
        let destination = box.destination()
        let r = try request("check")
        try await store(r, on: destination)
        box.onRequest { $0.kind == .exec ? .silence : .normal }
        let check = Task { try await destination.verify(r) }
        try await waitUntil { self.box.count(.exec) == 2 }
        check.cancel()
        do {
            _ = try await check.value
            XCTFail("a cancelled check must throw")
        } catch is CancellationError {}
        try await waitUntil { self.box.log.open == 0 }
        XCTAssertEqual(destination.connectionLimit.available, SFTPDestination.maxConnections)
    }

    // MARK: Folders

    func testThreeUploadsMakeTheSameFolder() async throws {
        let destination = box.destination()
        // Every upload hears "no such folder" before the first one makes it.
        box.setDelay(.milliseconds(80))
        let requests = try (0..<3).map { try request("same\($0)", folder: "2027/01") }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for r in requests { group.addTask { try await self.store(r, on: destination) } }
            try await group.waitForAll()
        }
        for r in requests { try assertStored(r) }
        XCTAssertGreaterThan(box.count(.mkdir), 3, "the uploads did meet")
    }

    func testAFolderThatWasRemovedIsMadeAgain() async throws {
        let destination = box.destination()
        try await store(try request("first"), on: destination)
        try FileManager.default.removeItem(at: box.root.appendingPathComponent("roll"))
        let r = try request("second")
        try await store(r, on: destination)
        try assertStored(r)
        XCTAssertEqual(box.log.logins, 1)
    }

    private func write(_ data: Data, asPartialOf r: UploadRequest) throws {
        let file = box.file(r.key + ".partial")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }
}
