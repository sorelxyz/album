import Foundation
import NIOCore
import SotoS3
import Synchronization
import XCTest
@testable import RollSync

/// `Destination.delete(key:)`: a missing object is success; S3 deletes every version of the key; a lock
/// refusal throws `.locked`, a refused key throws `.accessDenied`.
final class DestinationDeleteTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = try TestFiles.makeTempDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Local folder

    func testLocalFolderDeleteIsIdempotent() async throws {
        let root = directory.appendingPathComponent("remote", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let destination = LocalFolderDestination(id: "hot", root: root)
        let request = try TestFiles.makeRequest(data: Data("photo".utf8), in: directory, key: "2026/12/abc.age")
        try await destination.upload(request, resume: nil, saveResume: { _ in }, progress: { _ in })
        let stored = root.appendingPathComponent("2026/12/abc.age")
        // A `.partial` of an earlier upload of the same key is ours and goes too.
        try Data("part".utf8).write(to: URL(fileURLWithPath: stored.path + ".partial"))
        let other = root.appendingPathComponent("2026/12/abc.json.age")
        try Data("sidecar".utf8).write(to: other)

        try await destination.delete(key: "2026/12/abc.age")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.path + ".partial"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "only the named key goes")

        // Deleting a missing object is success.
        try await destination.delete(key: "2026/12/abc.age")
        try await destination.delete(key: "2026/11/never.age")
    }

    func testLocalFolderDeleteRefusesBadKeys() async throws {
        let destination = LocalFolderDestination(id: "hot", root: directory)
        do {
            try await destination.delete(key: "../outside.age")
            XCTFail("a key with .. must be refused")
        } catch DestinationError.misconfigured {}
    }

    // MARK: - S3

    func testS3DeletesEveryVersionOfTheKeyAndNothingElse() async throws {
        let client = StubS3Client { request in
            if request.method == .GET, request.isVersionList {
                return .xml(200, Self.versionList)
            }
            if request.isUploadList { return .xml(200, Self.emptyUploadList) }
            if request.method == .DELETE { return .empty }
            return .xml(404, Self.error("NoSuchKey", "The specified key does not exist."))
        }
        let destination = makeS3(client)

        try await destination.delete(key: "2026/12/abc.age")

        let deletes = client.requests.filter { $0.method == .DELETE }
        XCTAssertEqual(Set(deletes.map(\.versionID)), ["v1", "v2", "marker1"], "one DeleteObject per listed version id")
        XCTAssertEqual(deletes.count, 3)
        XCTAssertTrue(deletes.allSatisfy { $0.path.hasSuffix("/2026/12/abc.age") }, "\(deletes.map(\.path))")
        let list = try XCTUnwrap(client.requests.first { $0.isVersionList })
        XCTAssertEqual(list.query["prefix"], "2026/12/abc.age")
    }

    func testS3AbortsUnfinishedUploadsOfTheKey() async throws {
        let client = StubS3Client { request in
            if request.isVersionList { return .xml(200, Self.emptyVersionList) }
            if request.isUploadList {
                return .xml(200, """
                    <?xml version="1.0" encoding="UTF-8"?>
                    <ListMultipartUploadsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                    <Bucket>roll</Bucket><Prefix>2026/12/gone.age</Prefix><IsTruncated>false</IsTruncated>
                    <Upload><Key>2026/12/gone.age</Key><UploadId>u1</UploadId></Upload>
                    <Upload><Key>2026/12/gone.agex</Key><UploadId>u2</UploadId></Upload>
                    </ListMultipartUploadsResult>
                    """)
            }
            if request.method == .DELETE { return .empty }
            return .xml(404, Self.error("NoSuchKey", ""))
        }
        try await makeS3(client).delete(key: "2026/12/gone.age")
        let aborts = client.requests.filter { $0.method == .DELETE }
        XCTAssertEqual(aborts.map(\.uploadID), ["u1"], "only the key's own unfinished upload is aborted")
        XCTAssertTrue(aborts.allSatisfy { $0.path.hasSuffix("/2026/12/gone.age") })
        XCTAssertEqual(client.requests.first { $0.isUploadList }?.query["prefix"], "2026/12/gone.age")
    }

    /// The versions are gone: a failing look for unfinished uploads (or a failing abort) must not fail the delete.
    func testS3MultipartCleanupFailureDoesNotFailTheDelete() async throws {
        for failing in ["list", "abort"] {
            let client = StubS3Client { request in
                if request.isVersionList { return .xml(200, Self.versionList) }
                if request.isUploadList {
                    if failing == "list" { return .xml(403, Self.error("AccessDenied", "Access Denied")) }
                    return .xml(200, """
                        <?xml version="1.0" encoding="UTF-8"?>
                        <ListMultipartUploadsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
                        <Bucket>roll</Bucket><IsTruncated>false</IsTruncated>
                        <Upload><Key>2026/12/abc.age</Key><UploadId>u1</UploadId></Upload>
                        </ListMultipartUploadsResult>
                        """)
                }
                if request.method == .DELETE {
                    if request.uploadID != nil { return .xml(403, Self.error("AccessDenied", "Access Denied")) }
                    return .empty
                }
                return .xml(404, Self.error("NoSuchKey", ""))
            }
            try await makeS3(client).delete(key: "2026/12/abc.age")
            let versionDeletes = client.requests.filter { $0.method == .DELETE && $0.versionID != nil }
            XCTAssertEqual(versionDeletes.count, 3, failing)
        }
    }

    func testS3DeleteOfAMissingKeyIsSuccess() async throws {
        let client = StubS3Client { request in
            if request.isVersionList { return .xml(200, Self.emptyVersionList) }
            return .xml(404, Self.error("NoSuchKey", "The specified key does not exist."))
        }
        try await makeS3(client).delete(key: "2026/12/gone.age")
        XCTAssertTrue(client.requests.filter { $0.method == .DELETE }.isEmpty)
    }

    func testS3LockedVersionThrowsLockedWithTheRetainUntilDate() async throws {
        let client = StubS3Client { request in
            if request.isVersionList { return .xml(200, Self.versionList) }
            if request.isRetention {
                return .xml(200, """
                    <?xml version="1.0" encoding="UTF-8"?>
                    <Retention xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Mode>COMPLIANCE</Mode>\
                    <RetainUntilDate>2099-12-22T20:25:44.839Z</RetainUntilDate></Retention>
                    """)
            }
            if request.method == .DELETE {
                // The delete marker goes; the object versions are locked.
                if request.versionID == "marker1" { return .empty }
                return .xml(403, Self.error("AccessDenied", "Access Denied"))
            }
            return .xml(404, Self.error("NoSuchKey", ""))
        }
        do {
            try await makeS3(client).delete(key: "2026/12/abc.age")
            XCTFail("a locked version must throw")
        } catch DestinationError.locked(let until) {
            let expected = ISO8601DateFormatter.withFractionalSeconds.date(from: "2099-12-22T20:25:44.839Z")
            XCTAssertEqual(try XCTUnwrap(until).timeIntervalSince1970, try XCTUnwrap(expected).timeIntervalSince1970, accuracy: 1)
        }
        // Every version was tried: a lock on one does not stop the others.
        XCTAssertEqual(client.requests.filter { $0.method == .DELETE }.count, 3)
    }

    func testS3RefusedKeyThrowsAccessDenied() async throws {
        let client = StubS3Client { request in
            if request.isVersionList { return .xml(200, Self.versionList) }
            return .xml(403, Self.error("AccessDenied", "Access Denied"))
        }
        do {
            try await makeS3(client).delete(key: "2026/12/abc.age")
            XCTFail("a refused key must throw")
        } catch DestinationError.accessDenied {}
        XCTAssertEqual(client.requests.filter { $0.method == .DELETE }.count, 1, "the first refusal stops the call")
    }

    func testS3RefusedListThrowsAccessDenied() async throws {
        let client = StubS3Client { _ in .xml(403, Self.error("InvalidAccessKeyId", "The key does not exist.")) }
        do {
            try await makeS3(client).delete(key: "2026/12/abc.age")
            XCTFail("a refused key must throw")
        } catch DestinationError.accessDenied {}
    }

    // MARK: - Helpers

    private func makeS3(_ client: StubS3Client) -> S3Destination {
        S3Destination(
            id: "cold",
            settings: S3Settings(endpoint: "https://s3.example.test", region: "us-east-va", bucket: "roll", accessKeyID: "k"),
            secretAccessKey: "s", checksLocalCRCBeforePut: true, httpClient: client)
    }

    static func error(_ code: String, _ message: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <Error><Code>\(code)</Code><Message>\(message)</Message><RequestId>1</RequestId></Error>
        """
    }

    static let versionList = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        <Name>roll</Name><Prefix>2026/12/abc.age</Prefix><MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated>
        <Version><Key>2026/12/abc.age</Key><VersionId>v1</VersionId><IsLatest>false</IsLatest>\
        <LastModified>2026-12-22T20:25:44.000Z</LastModified><Size>10</Size></Version>
        <Version><Key>2026/12/abc.age</Key><VersionId>v2</VersionId><IsLatest>false</IsLatest>\
        <LastModified>2026-12-21T20:25:44.000Z</LastModified><Size>10</Size></Version>
        <Version><Key>2026/12/abc.agex</Key><VersionId>other</VersionId><IsLatest>true</IsLatest>\
        <LastModified>2026-12-21T20:25:44.000Z</LastModified><Size>10</Size></Version>
        <DeleteMarker><Key>2026/12/abc.age</Key><VersionId>marker1</VersionId><IsLatest>true</IsLatest>\
        <LastModified>2026-12-22T21:25:44.000Z</LastModified></DeleteMarker>
        </ListVersionsResult>
        """

    static let emptyUploadList = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListMultipartUploadsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        <Bucket>roll</Bucket><IsTruncated>false</IsTruncated>
        </ListMultipartUploadsResult>
        """

    static let emptyVersionList = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListVersionsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
        <Name>roll</Name><Prefix>2026/12/gone.age</Prefix><MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated>
        </ListVersionsResult>
        """
}

extension ISO8601DateFormatter {
    static var withFractionalSeconds: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}

/// A recorded S3 request.
struct StubS3Request: Sendable {
    var method: HTTPMethod
    var path: String
    var query: [String: String]
    var storageClass: String?
    var isVersionList: Bool { method == .GET && query.keys.contains("versions") }
    var isRetention: Bool { method == .GET && query.keys.contains("retention") }
    var isUploadList: Bool { method == .GET && query.keys.contains("uploads") }
    var versionID: String? { query["versionId"] }
    var uploadID: String? { query["uploadId"] }
}

/// An `AWSHTTPClient` that answers every request with `respond` and records it.
final class StubS3Client: AWSHTTPClient, Sendable {
    enum Answer: Sendable {
        /// An XML body with the HTTP status 200, 403 or 404.
        case xml(Int, String)
        /// 204 No Content.
        case empty
    }

    private let respond: @Sendable (StubS3Request) -> Answer
    private let recorded = Mutex<[StubS3Request]>([])

    init(_ respond: @escaping @Sendable (StubS3Request) -> Answer) {
        self.respond = respond
    }

    var requests: [StubS3Request] { recorded.withLock { $0 } }

    func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
        let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let stub = StubS3Request(
            method: request.method, path: components?.percentEncodedPath.removingPercentEncoding ?? "", query: query,
            storageClass: request.headers.first(name: "x-amz-storage-class"))
        recorded.withLock { $0.append(stub) }
        switch respond(stub) {
        case .xml(let code, let body):
            switch code {
            case 403: return AWSHTTPResponse(status: .forbidden, headers: ["Content-Type": "application/xml"], body: .init(string: body))
            case 404: return AWSHTTPResponse(status: .notFound, headers: ["Content-Type": "application/xml"], body: .init(string: body))
            default: return AWSHTTPResponse(status: .ok, headers: ["Content-Type": "application/xml"], body: .init(string: body))
            }
        case .empty:
            return AWSHTTPResponse(status: .noContent, headers: [:])
        }
    }

    func shutdown() async throws {}
}
