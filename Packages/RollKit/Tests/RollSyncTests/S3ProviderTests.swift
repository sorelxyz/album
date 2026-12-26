import Foundation
import NIOCore
import NIOHTTP1
import SotoS3
import Synchronization
import XCTest
@testable import RollSync

/// A bucket of a provider that does not know everything that Amazon S3 knows.
private final class OtherS3: AWSHTTPClient, Sendable {
    typealias Answer = (status: Int, body: String)

    struct Rules: Sendable {
        enum Versions: Sendable { case none, notImplemented, listed }
        /// The answer to an upload request with a checksum header; nil takes it.
        var refusal: Answer?
        /// Also an upload without checksum headers gets `refusal`.
        var refusesEverything = false
        /// HEAD with `x-amz-checksum-mode` gets an empty 501.
        var refusesChecksumMode = false
        var versions = Versions.none
        /// DeleteObject answers "done" and keeps the object.
        var ignoresDeletes = false
        var refusesDeletes = false
        var lock = OtherS3.noLock
        /// HEAD with `x-amz-checksum-mode` gets the checksum of the object.
        var givesChecksums = false
        /// A delete without a version leaves the old version and a delete marker.
        var keepsVersions = false
        /// A delete is answered with a version id, though there are no versions.
        var inventsVersionIDs = false
        /// ListMultipartUploads gets a 500.
        var failsUploadLists = false
        /// AbortMultipartUpload gets a 500.
        var failsAborts = false
        /// The answer to CreateMultipartUpload does not arrive.
        var losesNewUploads = false
        /// This call gets no answer.
        var silent: String?
    }

    static func error(_ status: Int, _ code: String, _ message: String) -> Answer {
        (status, "<Error><Code>\(code)</Code><Message>\(message)</Message></Error>")
    }
    static let noLock = error(404, "ObjectLockConfigurationNotFoundError", "none")
    static let locked: Answer = (
        200, "<ObjectLockConfiguration><ObjectLockEnabled>Enabled</ObjectLockEnabled></ObjectLockConfiguration>")

    let rules: Mutex<Rules>
    let objects = Mutex<[String: Data]>([:])
    /// The keys of the uploads that nobody ended, by upload id.
    let openUploads = Mutex<[String: String]>([:])
    /// What is left of an object after a delete: "v1" is its old version, "m1" the delete marker.
    let oldVersions = Mutex<[String: [String]]>([:])
    private let parts = Mutex<[Int: Data]>([:])
    /// Such as "PUT 2026/12/a.age +checksum".
    private let calls = Mutex<[String]>([])

    init(_ rules: Rules = Rules()) { self.rules = Mutex(rules) }

    var log: [String] { calls.withLock { $0 } }
    func clearLog() { calls.withLock { $0 = [] } }

    private func answer(_ answer: Answer) -> AWSHTTPResponse {
        AWSHTTPResponse(
            status: .init(statusCode: answer.status), headers: ["Content-Type": "application/xml"],
            body: .init(string: answer.body))
    }

    func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
        let url = URLComponents(url: request.url, resolvingAgainstBaseURL: false)!
        var query: [String: String] = [:]
        for item in url.queryItems ?? [] { query[item.name] = item.value ?? "" }
        // Path style (`/b/key`) or virtual host (`b.host/key`).
        var key = String(url.path.drop { $0 == "/" })
        if key == "b" { key = "" } else if key.hasPrefix("b/") { key = String(key.dropFirst(2)) }
        let sendsChecksum = request.headers.contains {
            $0.name.lowercased().hasPrefix("x-amz-checksum") || $0.name.lowercased().hasPrefix("x-amz-sdk-checksum")
        }
        var name = request.method.rawValue
        for part in ["versions", "uploads", "uploadId", "object-lock", "list-type"] where query.keys.contains(part) { name += "?" + part }
        calls.withLock { $0.append("\(name) \(key)\(sendsChecksum ? " +checksum" : "")") }

        let rules = self.rules.withLock { $0 }
        if rules.silent == name { try await Task.sleep(for: .seconds(60)) }
        if request.method == .PUT || request.method == .POST, let refusal = rules.refusal,
           sendsChecksum || rules.refusesEverything {
            return answer(refusal)
        }
        let prefix = query["prefix"] ?? ""
        let listed = objects.withLock { $0.filter { $0.key.hasPrefix(prefix) } }

        switch name {
        case "GET?object-lock":
            return answer(rules.lock)
        case "GET?versions":
            guard rules.versions != .notImplemented else {
                return answer(Self.error(501, "NotImplemented", "This call is not implemented."))
            }
            var found = rules.versions == .none ? "" : listed.keys.map {
                "<Version><Key>\($0)</Key><VersionId>v1</VersionId></Version>"
            }.joined()
            for (key, ids) in oldVersions.withLock({ $0 }) where rules.versions == .listed && key.hasPrefix(prefix) {
                for id in ids {
                    let kind = id == "m1" ? "DeleteMarker" : "Version"
                    found += "<\(kind)><Key>\(key)</Key><VersionId>\(id)</VersionId></\(kind)>"
                }
            }
            return answer((200, "<ListVersionsResult><IsTruncated>false</IsTruncated>\(found)</ListVersionsResult>"))
        case "GET?uploads":
            if rules.failsUploadLists { return answer(Self.error(500, "InternalError", "again")) }
            let found = openUploads.withLock { $0 }.filter { $0.value.hasPrefix(prefix) }.map {
                "<Upload><Key>\($0.value)</Key><UploadId>\($0.key)</UploadId></Upload>"
            }.joined()
            return answer((200, "<ListMultipartUploadsResult><IsTruncated>false</IsTruncated>\(found)</ListMultipartUploadsResult>"))
        case "GET?list-type":
            let found = listed.map { "<Contents><Key>\($0.key)</Key><Size>\($0.value.count)</Size></Contents>" }.joined()
            return answer((200, "<ListBucketResult><IsTruncated>false</IsTruncated>\(found)</ListBucketResult>"))
        case "HEAD":
            if rules.refusesChecksumMode, sendsChecksum { return AWSHTTPResponse(status: .notImplemented, headers: [:]) }
            guard let data = objects.withLock({ $0[key] }) else {
                let hasMarker = oldVersions.withLock { $0[key]?.contains("m1") == true }
                return AWSHTTPResponse(status: .notFound, headers: hasMarker ? ["x-amz-delete-marker": "true"] : [:])
            }
            var headers: HTTPHeaders = ["Content-Length": "\(data.count)"]
            if rules.givesChecksums, sendsChecksum {
                headers.add(name: "x-amz-checksum-crc64nvme", value: CRC64NVME.base64(S3Destination.crc64(.init(bytes: data))))
            }
            return AWSHTTPResponse(status: .ok, headers: headers)
        case "GET":
            guard let data = objects.withLock({ $0[key] }) else { return answer(Self.error(404, "NoSuchKey", "none")) }
            return AWSHTTPResponse(status: .ok, headers: ["Content-Length": "\(data.count)"], body: .init(bytes: data))
        case "DELETE":
            if rules.refusesDeletes { return answer(Self.error(403, "AccessDenied", "Access Denied")) }
            if rules.keepsVersions {
                if let version = query["versionId"] {
                    oldVersions.withLock { $0[key]?.removeAll { $0 == version } }
                } else {
                    oldVersions.withLock { $0[key] = (objects.withLock { $0[key] } == nil ? [] : ["v1"]) + ["m1"] }
                    objects.withLock { $0[key] = nil }
                    return AWSHTTPResponse(status: .noContent, headers: ["x-amz-delete-marker": "true", "x-amz-version-id": "m1"])
                }
            }
            if !rules.ignoresDeletes { objects.withLock { $0[key] = nil } }
            return AWSHTTPResponse(status: .noContent, headers: rules.inventsVersionIDs ? ["x-amz-version-id": "17"] : [:])
        case "POST?uploads":
            let id = openUploads.withLock { open in
                let id = "u\(open.count + 1)"
                open[id] = key
                return id
            }
            if rules.losesNewUploads { throw URLError(.networkConnectionLost) }
            return answer((200, "<InitiateMultipartUploadResult><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>"))
        case "GET?uploadId":
            let listed = parts.withLock { $0 }.map {
                "<Part><PartNumber>\($0.key)</PartNumber><ETag>e\($0.value.count)</ETag><Size>\($0.value.count)</Size></Part>"
            }.joined()
            return answer((200, "<ListPartsResult><IsTruncated>false</IsTruncated>\(listed)</ListPartsResult>"))
        case "DELETE?uploadId":
            if rules.failsAborts { return answer(Self.error(500, "InternalError", "again")) }
            openUploads.withLock { $0[query["uploadId"]!] = nil }
            return AWSHTTPResponse(status: .noContent, headers: [:])
        case "POST?uploadId":
            let whole = parts.withLock { all in all.keys.sorted().reduce(into: Data()) { $0 += all[$1]! } }
            objects.withLock { $0[key] = whole }
            openUploads.withLock { $0[query["uploadId"]!] = nil }
            return answer((200, "<CompleteMultipartUploadResult><Key>\(key)</Key></CompleteMultipartUploadResult>"))
        case "PUT", "PUT?uploadId":
            let data = Data(buffer: try await request.body.collect(upTo: 1 << 26))
            if let number = query["partNumber"].flatMap({ Int($0) }) {
                parts.withLock { $0[number] = data }
            } else {
                objects.withLock { $0[key] = data }
            }
            return AWSHTTPResponse(status: .ok, headers: ["ETag": "\"e\(data.count)\""])
        default:
            return answer(Self.error(400, "InvalidRequest", name))
        }
    }

    func shutdown() async throws {}
}

/// Providers that refuse the checksum headers, or do not list versions.
final class S3ProviderTests: XCTestCase {
    private var directory: URL!
    private let key = "2026/12/a.age"

    override func setUpWithError() throws { directory = try TestFiles.makeTempDirectory() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func bucket(
        _ client: OtherS3, partSize: Int = 64 << 20, refusesChecksums: Bool = false, confirmsDeletes: Bool = true,
        storageClass: String = "STANDARD", now: @escaping @Sendable () -> Date = { Date() }
    ) -> S3Destination {
        S3Destination(
            id: "hot",
            settings: S3Settings(
                endpoint: "https://s3.example.test", region: "x", bucket: "b", accessKeyID: "k", storageClass: storageClass,
                partSize: partSize, refusesChecksums: refusesChecksums, confirmsDeletes: confirmsDeletes),
            secretAccessKey: "s", checksLocalCRCBeforePut: true, httpClient: client, now: now)
    }

    private func request(_ count: Int = 200_000, key: String? = nil) throws -> UploadRequest {
        try TestFiles.makeRequest(data: TestFiles.randomData(count: count), in: directory, key: key ?? self.key)
    }

    private func send(_ r: UploadRequest, to bucket: S3Destination) async throws {
        try await bucket.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
    }

    private func error(_ body: () async throws -> Void) async -> DestinationError? {
        do { try await body(); return nil } catch { return error as? DestinationError }
    }

    private static let refusals: [OtherS3.Answer] = [
        OtherS3.error(501, "NotImplemented", "Header 'x-amz-checksum-crc64nvme' with value 'AAAA' not implemented"),
        OtherS3.error(501, "NotImplemented", "A header you provided implies functionality that is not implemented"),
        OtherS3.error(400, "InvalidRequest", "Checksum algorithm provided is unsupported. Please try again with any of: [CRC32]"),
        OtherS3.error(400, "InvalidRequest", "The algorithm type you specified in x-amz-checksum- header is invalid."),
        OtherS3.error(400, "InvalidArgument", "x-amz-sdk-checksum-algorithm"),
        (501, ""),
    ]

    // MARK: - Checksum headers

    func testAServerThatRefusesTheChecksumGetsTheFileWithoutItAndIsReadBack() async throws {
        for refusal in Self.refusals {
            let client = OtherS3(.init(refusal: refusal))
            let bucket = bucket(client)
            XCTAssertEqual(bucket.learned(), PlaceFacts())
            let r = try request()
            try await send(r, to: bucket)
            XCTAssertEqual(client.objects.withLock { $0[r.key] }, try Data(contentsOf: r.localFile), refusal.body)
            XCTAssertEqual(bucket.learned(), PlaceFacts(verifiesByReading: true, refusesChecksums: true))

            client.clearLog()
            let verified = try await bucket.verify(r)
            XCTAssertTrue(verified)
            XCTAssertTrue(client.log.contains("GET \(key)"), "the bytes are read back: \(client.log)")
            // One bit differs.
            client.objects.withLock { $0[r.key]![100] ^= 1 }
            let changed = try await bucket.verify(r)
            XCTAssertFalse(changed)

            // The next file goes without a checksum at once.
            client.clearLog()
            try await send(try request(key: "2026/12/b.age"), to: bucket)
            XCTAssertEqual(client.log.filter { $0.hasPrefix("PUT") }, ["PUT 2026/12/b.age"])
        }
    }

    func testASavedRefusalIsNotTriedAgain() async throws {
        let client = OtherS3(.init(refusal: Self.refusals[0]))
        try await send(try request(), to: bucket(client, refusesChecksums: true))
        XCTAssertFalse(client.log.contains { $0.hasSuffix("+checksum") }, "\(client.log)")
    }

    func testALargeFileGoesInPartsWithoutChecksums() async throws {
        let client = OtherS3(.init(refusal: Self.refusals[0]))
        let bucket = bucket(client, partSize: 5 << 20)
        let r = try request(12 << 20)
        try await send(r, to: bucket)
        XCTAssertEqual(client.objects.withLock { $0[r.key] }, try Data(contentsOf: r.localFile))
        let verified = try await bucket.verify(r)
        XCTAssertTrue(verified)
        XCTAssertEqual(
            client.log.filter { $0.hasPrefix("PUT") && $0.hasSuffix("+checksum") }, [], "the first request showed it")
    }

    /// A checksum that does not match is a failure of the file, never a word about the server.
    func testAWrongChecksumIsNeverTakenForARefusal() async throws {
        for (code, message) in [
            ("BadDigest", "The CRC64NVME you specified did not match the calculated checksum."),
            ("XAmzContentChecksumMismatch", "The provided 'x-amz-checksum' header does not match what was computed."),
            ("InvalidRequest", "Checksum Type mismatch occurred, expected checksum Type: null, actual checksum Type: crc64nvme"),
            ("InvalidArgument", "The x-amz-checksum-crc64nvme header does not match."),
        ] {
            let client = OtherS3(.init(refusal: OtherS3.error(400, code, message)))
            let bucket = bucket(client)
            let r = try request()
            let refused = await error { try await send(r, to: bucket) }
            XCTAssertEqual(refused, .verificationMismatch, message)
            XCTAssertEqual(client.log.filter { $0.hasPrefix("PUT") }.count, 1, "not sent again without the checksum")
            XCTAssertEqual(bucket.learned(), PlaceFacts())
        }
    }

    /// Something else is not implemented: that waits for the user, and says nothing about checksums.
    func testAnotherRefusalStaysAnError() async throws {
        let client = OtherS3(.init(refusal: Self.refusals[1], refusesEverything: true))
        let bucket = bucket(client)
        let r = try request()
        let refused = await error { try await send(r, to: bucket) }
        guard case .misconfigured? = refused else { return XCTFail("tried for ever: \(String(describing: refused))") }
        XCTAssertEqual(bucket.learned(), PlaceFacts())
        XCTAssertEqual(client.log.filter { $0.hasPrefix("PUT") }.count, 2)
    }

    func testAServerThatRefusesToSayTheChecksumIsReadBack() async throws {
        let client = OtherS3(.init(refusesChecksumMode: true))
        let bucket = bucket(client)
        let r = try request()
        try await send(r, to: bucket)
        let verified = try await bucket.verify(r)
        XCTAssertTrue(verified)
        XCTAssertTrue(client.log.contains("GET \(key)"))
        client.objects.withLock { $0[r.key]![0] ^= 1 }
        let changed = try await bucket.verify(r)
        XCTAssertFalse(changed)
    }

    // MARK: - The connection test

    func testTheTestFindsTheRefusalWithAFileThatItRemoves() async throws {
        let client = OtherS3(.init(refusal: Self.refusals[0], versions: .listed))
        let facts = await bucket(client).facts(deleteLock: nil)
        XCTAssertEqual(facts, PlaceFacts(deleteLock: false, verifiesByReading: true, refusesChecksums: true))
        XCTAssertEqual(client.objects.withLock { $0 }, [:], "nothing is left behind")

        // A provider that takes the headers, and gives no checksum back.
        let other = OtherS3()
        let plain = await bucket(other).facts(deleteLock: nil)
        XCTAssertEqual(plain, PlaceFacts(deleteLock: false, verifiesByReading: true))
        XCTAssertEqual(other.objects.withLock { $0 }, [:])
    }

    /// Nobody could remove a test file from a locked bucket for days.
    func testNoTestFileGoesWhereALockIsOrMayBe() async throws {
        let unclear = OtherS3.error(403, "AccessDenied", "Access Denied")
        let cases: [(answer: OtherS3.Answer, saved: Bool?, writes: Bool)] = [
            (OtherS3.locked, nil, false), (OtherS3.locked, false, false), (OtherS3.locked, true, false),
            (unclear, nil, false), (unclear, true, false), (unclear, false, true),
            (OtherS3.noLock, true, false), (OtherS3.noLock, nil, true), (OtherS3.noLock, false, true),
        ]
        for (answer, saved, writes) in cases {
            let client = OtherS3(.init(refusal: Self.refusals[0], lock: answer))
            _ = await bucket(client).facts(deleteLock: saved)
            XCTAssertEqual(
                client.log.contains { $0.hasPrefix("PUT") }, writes, "\(answer.status), saved \(String(describing: saved))")
            XCTAssertEqual(client.objects.withLock { $0 }, [:])
        }
    }

    /// An earlier test could not remove its file: it is used and removed now, and never written over.
    func testAFileOfAnEarlierTestIsNotWrittenOver() async throws {
        let client = OtherS3(.init(refusesDeletes: true))
        _ = await bucket(client).facts(deleteLock: nil)
        XCTAssertEqual(client.objects.withLock { $0.count }, 1)
        client.rules.withLock { $0.refusesDeletes = false }
        client.clearLog()
        _ = await bucket(client).facts(deleteLock: nil)
        XCTAssertFalse(client.log.contains { $0.hasPrefix("PUT") }, "\(client.log)")
        XCTAssertEqual(client.objects.withLock { $0 }, [:])
    }

    /// One strange answer was saved as "refuses checksums". The test asks again, also where it may store no file.
    func testTheTestFindsOutThatChecksumsWork() async throws {
        for (lock, saved) in [(OtherS3.noLock, nil), (OtherS3.locked, true), (OtherS3.locked, nil)] as [(OtherS3.Answer, Bool?)] {
            let client = OtherS3(.init(lock: lock))
            let bucket = bucket(client, refusesChecksums: true)
            let facts = await bucket.facts(deleteLock: saved)
            XCTAssertEqual(facts.refusesChecksums, false)
            XCTAssertEqual(bucket.learned(), PlaceFacts(refusesChecksums: false))
            XCTAssertEqual(client.objects.withLock { $0 }, [:], "nothing is left behind")
            XCTAssertEqual(client.openUploads.withLock { $0 }, [:])
            if lock.status == 200 { XCTAssertFalse(client.log.contains { $0.hasPrefix("PUT") }, "\(client.log)") }
            client.clearLog()
            try await send(try request(), to: bucket)
            XCTAssertEqual(client.log.filter { $0.hasPrefix("PUT") }, ["PUT \(key) +checksum"])
        }
    }

    /// The test ran out of time after the server took the checksums: that is known, and is saved later.
    func testATestThatRunsOutOfTimeStillClearsTheRefusal() async throws {
        let client = OtherS3(.init(silent: "GET?object-lock"))
        let bucket = bucket(client, refusesChecksums: true)
        XCTAssertEqual(bucket.learned(), PlaceFacts(verifiesByReading: true, refusesChecksums: true))
        let test = Task { await bucket.facts(deleteLock: true) }
        for _ in 0..<500 where !client.log.contains("GET?object-lock ") { try await Task.sleep(for: .milliseconds(10)) }
        test.cancel()
        _ = await test.value
        XCTAssertEqual(bucket.learned(), PlaceFacts(refusesChecksums: false))
    }

    /// The upload that the test begins has to end. When it cannot, the next test ends it.
    func testTheTestLeavesNoOpenUpload() async throws {
        let client = OtherS3(.init(lock: OtherS3.locked, failsAborts: true))
        let bucket = bucket(client, refusesChecksums: true)
        let first = await bucket.facts(deleteLock: true)
        XCTAssertEqual(first.refusesChecksums, false)
        _ = await bucket.facts(deleteLock: true)
        XCTAssertEqual(client.openUploads.withLock { $0.count }, 1, "a test never adds a second one")
        // The upload of another file is not touched.
        client.openUploads.withLock { $0["other"] = S3Destination.probeKey + ".age" }
        client.rules.withLock { $0.failsAborts = false }
        _ = await bucket.facts(deleteLock: true)
        XCTAssertEqual(client.openUploads.withLock { $0 }, ["other": S3Destination.probeKey + ".age"])
        // Nothing is open any more, so nothing is asked.
        client.clearLog()
        _ = await bucket.facts(deleteLock: true)
        XCTAssertFalse(client.log.contains { $0.contains("uploads") || $0.contains("uploadId") }, "\(client.log)")

        // The upload began, and the answer was lost.
        let lost = OtherS3(.init(lock: OtherS3.locked, losesNewUploads: true))
        let facts = await self.bucket(lost, refusesChecksums: true).facts(deleteLock: true)
        XCTAssertEqual(facts.refusesChecksums, true, "no answer is no answer")
        XCTAssertEqual(lost.openUploads.withLock { $0 }, [:])
    }

    /// The upload of a test before a restart is still there, and only the search for it fails.
    func testAnOpenUploadOfAnEarlierTestIsLookedForAgain() async throws {
        let client = OtherS3(.init(lock: OtherS3.locked, failsUploadLists: true))
        client.openUploads.withLock { $0["old"] = S3Destination.probeKey }
        let bucket = bucket(client, refusesChecksums: true)
        let facts = await bucket.facts(deleteLock: true)
        XCTAssertEqual(facts.refusesChecksums, false)
        XCTAssertEqual(client.openUploads.withLock { Array($0.keys) }, ["old"], "its own upload is gone")
        client.rules.withLock { $0.failsUploadLists = false }
        _ = await bucket.facts(deleteLock: true)
        XCTAssertEqual(client.openUploads.withLock { $0 }, [:])
    }

    /// It still refuses, or gives no clear answer: what is saved stays.
    func testTheTestKeepsARefusalThatIsStillTrue() async throws {
        for refusal in Self.refusals + [OtherS3.error(500, "InternalError", "again"), OtherS3.error(403, "AccessDenied", "no")] {
            for lock in [OtherS3.noLock, OtherS3.locked] {
                let client = OtherS3(.init(refusal: refusal, lock: lock))
                let bucket = bucket(client, refusesChecksums: true)
                let facts = await bucket.facts(deleteLock: nil)
                XCTAssertEqual(facts.refusesChecksums, true, refusal.body)
                XCTAssertEqual(client.objects.withLock { $0 }, [:])
                XCTAssertEqual(client.openUploads.withLock { $0 }, [:])
            }
        }
    }

    /// An upload that began without checksums ends without them, also when the test finds out meanwhile that they work.
    func testALargeFileThatBeganWithoutChecksumsEndsWithoutThem() async throws {
        let client = OtherS3()
        let r = try request(12 << 20)
        let state = Mutex<Data?>(nil)
        let before = bucket(client, partSize: 5 << 20, refusesChecksums: true)
        struct Stop: Error {}
        _ = await error {
            try await before.upload(r, resume: nil, saveResume: { data in
                let isFirst = state.withLock { saved in defer { saved = data }; return saved == nil }
                if !isFirst { throw Stop() }
            }, progress: { _ in })
        }
        client.clearLog()
        let after = bucket(client, partSize: 5 << 20)
        try await after.upload(r, resume: try XCTUnwrap(state.withLock { $0 }), saveResume: { _ in }, progress: { _ in })
        XCTAssertFalse(client.log.contains { $0.hasPrefix("POST?uploads") }, "it goes on: \(client.log)")
        XCTAssertEqual(client.log.filter { !$0.hasPrefix("HEAD") && $0.hasSuffix("+checksum") }, [])
        XCTAssertEqual(client.objects.withLock { $0[r.key] }, try Data(contentsOf: r.localFile))
    }

    /// The network layer tries a 501 four times, with waits. One file finds it out, and the others do not ask.
    func testWhatAServerDoesNotKnowIsAskedOnce() async throws {
        let client = OtherS3(.init(refusesChecksumMode: true, versions: .notImplemented))
        let bucket = bucket(client)
        for name in ["a", "b", "c"] {
            let r = try request(key: "2026/12/\(name).age")
            try await send(r, to: bucket)
            let verified = try await bucket.verify(r)
            XCTAssertTrue(verified)
            try await bucket.delete(key: r.key)
        }
        XCTAssertEqual(client.objects.withLock { $0 }, [:])
        XCTAssertEqual(client.log.filter { $0.hasPrefix("HEAD") && $0.hasSuffix("+checksum") }.count, 1)
        XCTAssertEqual(client.log.filter { $0.hasPrefix("GET?versions") }.count, 1)
        // A connection test asks again.
        client.rules.withLock { ($0.refusesChecksumMode, $0.versions) = (false, .listed) }
        _ = await bucket.facts(deleteLock: true)
        client.clearLog()
        client.objects.withLock { $0[key] = Data([1]) }
        try await bucket.delete(key: key)
        XCTAssertEqual(client.log.filter { $0.hasPrefix("GET?versions") }.count, 1)
    }

    /// A 501 can be a passing error. The files are read back meanwhile, and the server is asked again after some minutes.
    func testAPassing501ToTheChecksumQuestionIsForgotten() async throws {
        let client = OtherS3(.init(refusesChecksumMode: true, givesChecksums: true))
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let bucket = bucket(client, now: { clock.withLock { $0 } })
        let r = try request()
        try await send(r, to: bucket)
        client.rules.withLock { $0.refusesChecksumMode = false }
        client.clearLog()
        var verified = try await bucket.verify(r)
        XCTAssertTrue(verified)
        XCTAssertEqual(client.log, ["HEAD \(key)", "GET \(key)"])

        clock.withLock { $0 += S3Destination.askAgainAfter }
        client.clearLog()
        verified = try await bucket.verify(r)
        XCTAssertTrue(verified)
        XCTAssertEqual(client.log, ["HEAD \(key) +checksum"], "no byte is read back")
    }

    /// A file in an archive cannot be read back. One 501 only means "later"; a server that says it again some minutes later
    /// means it.
    func testAPassing501InAnArchiveIsTriedAgain() async throws {
        let client = OtherS3(.init(refusesChecksumMode: true, givesChecksums: true))
        let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        let bucket = bucket(client, storageClass: "DEEP_ARCHIVE", now: { clock.withLock { $0 } })
        let r = try request()
        let data = try Data(contentsOf: r.localFile)
        client.objects.withLock { $0[r.key] = data }
        for _ in 0..<2 {
            let later = await error { _ = try await bucket.verify(r) }
            XCTAssertEqual(later, .unreachable(S3Destination.noChecksumYetMessage))
        }
        client.rules.withLock { $0.refusesChecksumMode = false }
        let verified = try await bucket.verify(r)
        XCTAssertTrue(verified, "asked again at once")

        client.rules.withLock { $0.refusesChecksumMode = true }
        let later = await error { _ = try await bucket.verify(r) }
        XCTAssertEqual(later, .unreachable(S3Destination.noChecksumYetMessage))
        clock.withLock { $0 += S3Destination.askAgainAfter }
        let never = await error { _ = try await bucket.verify(r) }
        XCTAssertEqual(never, .misconfigured(S3Destination.unreadableArchiveMessage))
        XCTAssertFalse(client.log.contains { $0.hasPrefix("GET") }, "\(client.log)")

        // A server that answers, and has no checksum: that is clear at once.
        let without = self.bucket(OtherS3(), storageClass: "DEEP_ARCHIVE")
        try await send(r, to: without)
        let clear = await error { _ = try await without.verify(r) }
        XCTAssertEqual(clear, .misconfigured(S3Destination.unreadableArchiveMessage))
    }

    // MARK: - Delete

    /// "Not implemented" for a moment: the delete then only hides the file, and its old version stays. That is no success, and
    /// the next try lists the versions again.
    func testAPassing501DoesNotLeaveOldVersions() async throws {
        let client = stored(.init(versions: .notImplemented, keepsVersions: true))
        let bucket = bucket(client)
        // Nothing there: the server is taken for one that lists no versions.
        try await bucket.delete(key: "2026/12/none.age")
        client.clearLog()
        for _ in 0..<2 {
            let refused = await error { try await bucket.delete(key: key) }
            guard case .unreachable? = refused else { return XCTFail("the old version is there: \(String(describing: refused))") }
        }
        XCTAssertEqual(client.oldVersions.withLock { $0[key] }, ["v1", "m1"])
        client.rules.withLock { $0.versions = .listed }
        try await bucket.delete(key: key)
        XCTAssertEqual(client.oldVersions.withLock { $0[key] }, [])
        XCTAssertEqual(client.objects.withLock { Array($0.keys) }, [key + "x"])
    }

    private func stored(_ rules: OtherS3.Rules) -> OtherS3 {
        let client = OtherS3(rules)
        client.objects.withLock { $0 = [key: Data([1]), key + "x": Data([2])] }
        return client
    }

    func testAProviderWithoutVersionsDeletesTheObject() async throws {
        for versions in [OtherS3.Rules.Versions.notImplemented, .none, .listed] {
            let client = stored(.init(versions: versions))
            try await bucket(client).delete(key: key)
            XCTAssertEqual(client.objects.withLock { Array($0.keys) }, [key + "x"], "\(versions): only this object")
            // Gone already is success.
            try await bucket(client).delete(key: key)
        }
    }

    /// Only a delete marker says that something older is left.
    func testAVersionIDAloneIsNoOldVersion() async throws {
        for versions in [OtherS3.Rules.Versions.notImplemented, .none] {
            let client = stored(.init(versions: versions, inventsVersionIDs: true))
            try await bucket(client).delete(key: key)
            XCTAssertEqual(client.objects.withLock { Array($0.keys) }, [key + "x"], "\(versions)")
        }
    }

    func testAnObjectThatStaysIsNoSuccess() async throws {
        for versions in [OtherS3.Rules.Versions.notImplemented, .none, .listed] {
            let bucket = bucket(stored(.init(versions: versions, ignoresDeletes: true)))
            let refused = await error { try await bucket.delete(key: key) }
            guard case .unreachable? = refused else {
                XCTFail("\(versions): the object is still there, \(String(describing: refused))")
                continue
            }
        }
        let refusing = bucket(stored(.init(versions: .notImplemented, refusesDeletes: true)))
        let refused = await error { try await refusing.delete(key: key) }
        XCTAssertEqual(refused, .accessDenied)
    }

    /// With a lock the delete is as it was: only by version, and nothing else is asked.
    func testAPlaceWithALockDeletesOnlyByVersion() async throws {
        let client = stored(.init(versions: .notImplemented))
        let bucket = bucket(client, confirmsDeletes: false)
        let refused = await error { try await bucket.delete(key: key) }
        XCTAssertNotNil(refused)
        XCTAssertFalse(client.log.contains { $0.hasPrefix("DELETE") || $0.hasPrefix("HEAD") }, "\(client.log)")
        XCTAssertEqual(client.objects.withLock { $0.count }, 2)

        client.rules.withLock { $0.versions = .listed }
        client.clearLog()
        try await bucket.delete(key: key)
        XCTAssertFalse(client.log.contains { $0.hasPrefix("HEAD") }, "\(client.log)")
    }
}
