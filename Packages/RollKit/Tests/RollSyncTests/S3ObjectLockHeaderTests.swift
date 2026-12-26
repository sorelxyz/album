import Foundation
import NIOCore
import SotoS3
import XCTest
@testable import RollSync

/// A bucket with Object Lock default retention returns `x-amz-object-lock-retain-until-date` in ISO 8601.
/// Soto decodes that header as an HTTP date and fails; `DropObjectLockDateHeader` removes it first.
final class S3ObjectLockHeaderTests: XCTestCase {
    /// Answers every request with the HEAD response that OVHcloud sent for a locked object.
    private struct LockedHeadClient: AWSHTTPClient {
        func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
            AWSHTTPResponse(status: .ok, headers: [
                "Content-Length": "200000",
                "x-amz-object-lock-mode": "COMPLIANCE",
                "x-amz-object-lock-retain-until-date": "2026-12-23T20:25:44.839Z",
                "x-amz-storage-class": "STANDARD_IA",
                "Last-Modified": "Tue, 22 Dec 2026 20:25:45 GMT",
            ])
        }
        func shutdown() async throws {}
    }

    private func head(middleware: (any AWSMiddlewareProtocol)?) async throws -> S3.HeadObjectOutput {
        let credentials = CredentialProviderFactory.static(accessKeyId: "k", secretAccessKey: "s")
        let client = if let middleware {
            AWSClient(credentialProvider: credentials, retryPolicy: .noRetry, middleware: middleware, httpClient: LockedHeadClient())
        } else {
            AWSClient(credentialProvider: credentials, retryPolicy: .noRetry, httpClient: LockedHeadClient())
        }
        defer { Task { try? await client.shutdown() } }
        let s3 = S3(client: client, region: .init(rawValue: "us-east-va"), endpoint: "https://s3.example.test")
        return try await s3.headObject(.init(bucket: "roll", key: "a"))
    }

    func testSotoFailsOnTheLockDateWithoutTheMiddleware() async {
        do {
            _ = try await head(middleware: nil)
            XCTFail("Soto decoded the ISO 8601 lock date; the middleware may no longer be needed")
        } catch {}
    }

    func testHeadSucceedsWithTheMiddleware() async throws {
        let output = try await head(middleware: DropObjectLockDateHeader())
        XCTAssertEqual(output.contentLength, 200_000)
        XCTAssertEqual(output.objectLockMode, .compliance)
        XCTAssertNil(output.objectLockRetainUntilDate)
    }
}
