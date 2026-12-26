import Foundation
import XCTest
@testable import RollSync

final class LocalDestinationTests: XCTestCase {
    private var directory: URL!
    private var root: URL!

    override func setUpWithError() throws {
        directory = try TestFiles.makeTempDirectory()
        root = directory.appendingPathComponent("remote", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testUploadVerifyDownload() async throws {
        let data = TestFiles.randomData(count: 3 << 20)
        let request = try TestFiles.makeRequest(data: data, in: directory, key: "2026/12/abc.age")
        let destination = LocalFolderDestination(id: "local", root: root)
        let recorder = ResumeRecorder()

        try await destination.upload(request, resume: nil, saveResume: { recorder.record($0) }, progress: { _ in })

        let verified = try await destination.verify(request)
        XCTAssertTrue(verified)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("2026/12/abc.age.partial").path))
        XCTAssertFalse(recorder.saved.isEmpty, "the upload saves resume state as it goes")

        let listed = try await destination.list(prefix: "2026/")
        XCTAssertEqual(listed, [RemoteObject(key: "2026/12/abc.age", size: Int64(data.count))])

        let restored = directory.appendingPathComponent("restored.bin")
        try await destination.download(key: request.key, to: restored, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: restored), data)
    }

    func testResumeAfterInterruptedUpload() async throws {
        let data = TestFiles.randomData(count: 3 << 20)
        let request = try TestFiles.makeRequest(data: data, in: directory, key: "2026/12/resume.age")
        let recorder = ResumeRecorder()

        let failing = LocalFolderDestination(id: "local", root: root, failAfterBytes: 1_500_000)
        do {
            try await failing.upload(request, resume: nil, saveResume: { recorder.record($0) }, progress: { _ in })
            XCTFail("the upload must fail after 1,500,000 bytes")
        } catch let error as DestinationError {
            guard case .unreachable = error else { return XCTFail("unexpected error \(error)") }
        }
        let finalURL = root.appendingPathComponent("2026/12/resume.age")
        XCTAssertFalse(FileManager.default.fileExists(atPath: finalURL.path))
        let saved = try XCTUnwrap(recorder.last, "the interrupted upload saved resume state")

        let progress = ProgressRecorder()
        let destination = LocalFolderDestination(id: "local", root: root)
        try await destination.upload(request, resume: saved, saveResume: { recorder.record($0) }, progress: { progress.record($0) })

        let resumedVerified = try await destination.verify(request)
        XCTAssertTrue(resumedVerified)
        XCTAssertEqual(try Data(contentsOf: finalURL), data)
        // The second call started from the saved offset (one full 1 MiB chunk), not from zero.
        let first = try XCTUnwrap(progress.values.first)
        XCTAssertEqual(first.bytesDone, 1 << 20)
        XCTAssertEqual(progress.values.last?.bytesDone, Int64(data.count))
    }

    func testVerifyDetectsChangedRemote() async throws {
        let data = TestFiles.randomData(count: 2 << 20)
        let request = try TestFiles.makeRequest(data: data, in: directory, key: "2026/12/changed.age")
        let destination = LocalFolderDestination(id: "local", root: root)
        try await destination.upload(request, resume: nil, saveResume: { _ in }, progress: { _ in })
        let storedVerified = try await destination.verify(request)
        XCTAssertTrue(storedVerified)

        let stored = root.appendingPathComponent(request.key)
        let handle = try FileHandle(forWritingTo: stored)
        try handle.seek(toOffset: 1000)
        try handle.write(contentsOf: Data([0x00, 0x01, 0x02, 0x03]))
        try handle.close()

        let changedVerified = try await destination.verify(request)
        XCTAssertFalse(changedVerified)
    }

    func testUploadNeverOverwritesADifferentRemoteObject() async throws {
        let first = try TestFiles.makeRequest(data: TestFiles.randomData(count: 4096), in: directory, key: "2026/12/same.age")
        let destination = LocalFolderDestination(id: "local", root: root)
        try await destination.upload(first, resume: nil, saveResume: { _ in }, progress: { _ in })

        // Uploading the same object again is a no-op.
        try await destination.upload(first, resume: nil, saveResume: { _ in }, progress: { _ in })

        let second = try TestFiles.makeRequest(data: TestFiles.randomData(count: 4096), in: directory, key: "2026/12/same.age")
        do {
            try await destination.upload(second, resume: nil, saveResume: { _ in }, progress: { _ in })
            XCTFail("a different object under the same key must not be overwritten")
        } catch let error as DestinationError {
            XCTAssertEqual(error, .remoteFileChanged)
        }
        let result5 = try await destination.verify(first)
        XCTAssertTrue(result5)
    }

    func testRejectsUnsafeKeys() async throws {
        let destination = LocalFolderDestination(id: "local", root: root)
        for key in ["../escape.age", "/abs.age", "a//b.age", "", "dir/", "a/./b", "x y.age", String(repeating: "a", count: 250)] {
            let request = try TestFiles.makeRequest(data: Data([1, 2, 3]), in: directory, key: key)
            do {
                try await destination.upload(request, resume: nil, saveResume: { _ in }, progress: { _ in })
                XCTFail("key \(key) must be rejected")
            } catch let error as DestinationError {
                guard case .misconfigured = error else { return XCTFail("unexpected error \(error) for \(key)") }
            }
        }
    }

    func testCheckConnectionFailsForMissingRoot() async throws {
        let destination = LocalFolderDestination(id: "local", root: directory.appendingPathComponent("missing"))
        do {
            try await destination.checkConnection()
            XCTFail("a missing root is unreachable")
        } catch let error as DestinationError {
            guard case .unreachable = error else { return XCTFail("unexpected error \(error)") }
        }
        try await LocalFolderDestination(id: "local", root: root).checkConnection()
    }
}
