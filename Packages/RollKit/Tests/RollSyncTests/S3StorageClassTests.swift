import Foundation
import XCTest
@testable import RollSync

/// A recovery reads the keys, the library information and the catalog copies first. In an archive they would take hours.
final class S3StorageClassTests: XCTestCase {
    func testWhatARecoveryReadsFirstNeverGoesToAnArchive() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("s3-class-\(UUID().uuidString)")
        try Data("content".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let expected = [
            "DEEP_ARCHIVE": ["STANDARD", "STANDARD", "STANDARD", "DEEP_ARCHIVE", "DEEP_ARCHIVE"],
            "GLACIER": ["STANDARD", "STANDARD", "STANDARD", "GLACIER", "GLACIER"],
            "STANDARD_IA": Array(repeating: "STANDARD_IA", count: 5),
        ]
        for (setting, classes) in expected {
            var sent: [String?] = []
            for key in [
                "keys/recovery-daily-a.age", "library/000001-aaaa.json.age", "catalog/roll-1.sqlite.age", "2026/12/a.age",
                "2026/12/a.json.age",
            ] {
                let client = StubS3Client { _ in .xml(404, DestinationDeleteTests.error("NoSuchKey", "")) }
                let destination = S3Destination(
                    id: "cold",
                    settings: S3Settings(
                        endpoint: "https://s3.example.test", region: "r", bucket: "roll", accessKeyID: "k", storageClass: setting),
                    secretAccessKey: "s", checksLocalCRCBeforePut: false, httpClient: client)
                let request = UploadRequest(localFile: file, key: key, byteCount: 7, sha256Hex: "", crc64: 0)
                // The stub refuses the upload; what was asked for is what counts.
                try? await destination.upload(request, resume: nil, saveResume: { _ in }, progress: { _ in })
                sent.append(client.requests.first { $0.method == .PUT }?.storageClass)
            }
            XCTAssertEqual(sent, classes, setting)
        }
    }
}
