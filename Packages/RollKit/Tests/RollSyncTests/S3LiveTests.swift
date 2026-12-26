import Foundation
import XCTest
@testable import RollSync

/// Runs against a real S3 bucket (OVHcloud Object Storage) only when these are set:
/// `ROLL_TEST_S3_ENDPOINT`, `ROLL_TEST_S3_REGION`, `ROLL_TEST_S3_BUCKET`, `ROLL_TEST_S3_KEY`, `ROLL_TEST_S3_SECRET`.
/// Optional: `ROLL_TEST_S3_STORAGE_CLASS` (default `S3Settings.defaultStorageClass`).
///
/// Objects in `DEEP_ARCHIVE` must be restored before a GET succeeds, so with that class the test stops
/// after `verify` and `list`; every other class also runs the download step.
/// These tests leave objects in the bucket (RollSync has no delete API); use a separate test bucket.
final class S3LiveTests: XCTestCase {
    private func liveSettings(partSize: Int = 64 << 20, concurrency: Int = 4) throws -> (S3Settings, String) {
        let env = LiveUploadScenario.env
        guard let endpoint = env("ROLL_TEST_S3_ENDPOINT"),
              let region = env("ROLL_TEST_S3_REGION"),
              let bucket = env("ROLL_TEST_S3_BUCKET"),
              let key = env("ROLL_TEST_S3_KEY"),
              let secret = env("ROLL_TEST_S3_SECRET")
        else {
            throw XCTSkip("Set ROLL_TEST_S3_ENDPOINT, ROLL_TEST_S3_REGION, ROLL_TEST_S3_BUCKET, ROLL_TEST_S3_KEY and ROLL_TEST_S3_SECRET to run the live S3 tests.")
        }
        let settings = S3Settings(
            endpoint: endpoint, region: region, bucket: bucket, accessKeyID: key,
            storageClass: env("ROLL_TEST_S3_STORAGE_CLASS") ?? S3Settings.defaultStorageClass,
            partSize: partSize, concurrency: concurrency)
        return (settings, secret)
    }

    func testLiveUploadResumeVerify() async throws {
        // 70 MiB in 16 MiB parts (5 parts, 2 at a time): the upload is cancelled once at least one part is done,
        // so the resumed upload must take completed parts from ListParts and upload only the rest.
        let partSize = 16 << 20
        let (settings, secret) = try liveSettings(partSize: partSize, concurrency: 2)
        let destination = S3Destination(id: "s3-live", settings: settings, secretAccessKey: secret)

        var options = LiveUploadScenario.Options()
        options.interruptWhen = { data in ((try? S3ResumeState.decode(data))?.parts.count ?? 0) >= 1 }
        options.minimumResumedBytes = Int64(partSize)
        options.download = settings.storageClass != "DEEP_ARCHIVE"
        try await LiveUploadScenario.run(
            destination: destination, byteCount: 70 << 20, keyPrefix: "live-s3", options: options)
    }

    func testLiveSmallObjectUsesPutObject() async throws {
        let (settings, secret) = try liveSettings()
        let destination = S3Destination(id: "s3-live", settings: settings, secretAccessKey: secret)

        let directory = try TestFiles.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let request = try TestFiles.makeRequest(
            data: TestFiles.randomData(count: 200_000), in: directory,
            key: "live-s3/\(UUID().uuidString.lowercased()).json.age")
        try await destination.upload(request, resume: nil, saveResume: { _ in }, progress: { _ in })
        let verified = try await destination.verify(request)
        XCTAssertTrue(verified)
        // A second upload of the same object is a no-op, not a new version.
        try await destination.upload(request, resume: nil, saveResume: { _ in }, progress: { _ in })
    }

    /// The server, not only RollSync, must refuse a PutObject whose x-amz-checksum-crc64nvme is wrong.
    func testLiveWrongCRCIsRefusedByPutObject() async throws {
        let (settings, secret) = try liveSettings()
        // The test hook skips RollSync's own CRC check so the wrong value reaches the server.
        let destination = S3Destination(
            id: "s3-live", settings: settings, secretAccessKey: secret, checksLocalCRCBeforePut: false)

        let directory = try TestFiles.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var request = try TestFiles.makeRequest(
            data: TestFiles.randomData(count: 200_000), in: directory,
            key: "live-s3/bad-crc-\(UUID().uuidString.lowercased()).bin")
        request.crc64 ^= 1

        do {
            try await destination.upload(request, resume: nil, saveResume: { _ in }, progress: { _ in })
            XCTFail("the server must refuse a wrong CRC64NVME")
        } catch let error as DestinationError {
            XCTAssertEqual(error, .verificationMismatch)
        }
        let list = try await destination.list(prefix: request.key)
        XCTAssertEqual(list, [], "no object is stored after a refused PutObject")
    }

    /// The server must refuse CompleteMultipartUpload with a wrong full-object CRC64NVME. The refusal makes the next
    /// attempt start a new multipart upload, which then succeeds with the right CRC.
    func testLiveWrongCRCIsRefusedByCompleteAndTheNextAttemptRestarts() async throws {
        let (settings, secret) = try liveSettings(partSize: 5 << 20, concurrency: 3)
        let destination = S3Destination(id: "s3-live", settings: settings, secretAccessKey: secret)

        let directory = try TestFiles.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let good = try TestFiles.makeLargeRequest(
            byteCount: 12 << 20, in: directory, key: "live-s3/bad-complete-\(UUID().uuidString.lowercased()).bin")
        var bad = good
        bad.crc64 ^= 1

        let recorder = ResumeRecorder()
        do {
            try await destination.upload(bad, resume: nil, saveResume: { recorder.record($0) }, progress: { _ in })
            XCTFail("the server must refuse a wrong full-object CRC64NVME")
        } catch let error as DestinationError {
            XCTAssertEqual(error, .verificationMismatch)
        }
        let refused = try S3ResumeState.decode(try XCTUnwrap(recorder.last))
        XCTAssertTrue(refused.restartRequired, "the refused upload id is not used again")
        let missing = try await destination.verify(good)
        XCTAssertFalse(missing, "no object is stored after a refused Complete")

        try await destination.upload(good, resume: recorder.last, saveResume: { recorder.record($0) }, progress: { _ in })
        let restarted = try S3ResumeState.decode(try XCTUnwrap(recorder.last))
        XCTAssertNotEqual(restarted.uploadID, refused.uploadID, "the next attempt started a new multipart upload")
        let verified = try await destination.verify(good)
        XCTAssertTrue(verified)
    }
}
