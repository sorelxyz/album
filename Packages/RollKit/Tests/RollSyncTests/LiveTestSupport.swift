import Foundation
import Synchronization
import XCTest
@testable import RollSync

/// Runs a live upload, cancels it at the first saved resume state that `interruptWhen` accepts, resumes it from
/// the last saved state, then verifies, lists and (optionally) downloads it. Shared by the SFTP and S3 live tests.
enum LiveUploadScenario {
    struct Options {
        /// Cancel the first upload once a saved state passes this test.
        var interruptWhen: @Sendable (Data) -> Bool = { _ in true }
        /// The resumed upload must report at least this many bytes as already done in its first progress report.
        var minimumResumedBytes: Int64 = 1
        var download = true
    }

    static func run(
        destination: some Destination, byteCount: Int, keyPrefix: String, options: Options = Options()
    ) async throws {
        let directory = try TestFiles.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Live tests leave their objects behind: RollSync has no delete API.
        let key = "\(keyPrefix)/\(UUID().uuidString.lowercased()).bin"
        let request = try TestFiles.makeLargeRequest(byteCount: byteCount, in: directory, key: key)

        try await destination.checkConnection()

        let recorder = ResumeRecorder()
        let (interruptPoint, interruptContinuation) = AsyncStream<Void>.makeStream()
        let interruptWhen = options.interruptWhen
        let task = Task {
            try await destination.upload(
                request,
                resume: nil,
                saveResume: { data in
                    recorder.record(data)
                    if interruptWhen(data) { interruptContinuation.yield() }
                },
                progress: { _ in })
        }
        for await _ in interruptPoint { break }
        task.cancel()
        let interrupted = await task.result
        interruptContinuation.finish()
        let saved = try XCTUnwrap(recorder.last, "the upload saved resume state before it was cancelled")
        XCTAssertTrue(interruptWhen(saved), "the state to resume from passes the interrupt test")
        if case .success = interrupted {
            // The upload can finish before the cancel lands; the resume path below must then be a no-op.
            print("note: upload of \(key) finished before cancellation")
        }

        let progress = ProgressRecorder()
        try await destination.upload(
            request, resume: saved, saveResume: { recorder.record($0) }, progress: { progress.record($0) })
        let firstResumed = try XCTUnwrap(progress.values.first)
        XCTAssertGreaterThanOrEqual(
            firstResumed.bytesDone, options.minimumResumedBytes,
            "the resumed upload continued from server-side progress instead of starting over")
        let verified = try await destination.verify(request)
        XCTAssertTrue(verified)

        let listed = try await destination.list(prefix: keyPrefix + "/")
        XCTAssertTrue(listed.contains(RemoteObject(key: key, size: Int64(byteCount))))

        guard options.download else { return }
        let restored = directory.appendingPathComponent("restored.bin")
        try await destination.download(key: key, to: restored, progress: { _ in })
        XCTAssertEqual(try CRC64NVME.checksum(file: restored), request.crc64)
    }

    static func env(_ name: String) -> String? {
        guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else { return nil }
        return value
    }
}
