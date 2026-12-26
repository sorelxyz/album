import Foundation
import NIOCore
import NIOHTTP1
import SotoS3
import Synchronization
import XCTest
@testable import RollSync

/// A bucket with one object, on a server that may give no checksums.
private final class PlainS3: AWSHTTPClient, Sendable {
    struct Behaviour: Sendable {
        var stored: Data?
        /// The `x-amz-checksum-crc64nvme` of a HEAD answer.
        var checksum: String?
        var headStatus: HTTPResponseStatus = .ok
        var getStatus: HTTPResponseStatus = .ok
        var getError = ""
        /// The connection ends after this many bytes of the object.
        var endsAfter: Int?
        var lockStatus: HTTPResponseStatus = .notFound
        var lockBody = ""
    }
    let state: Mutex<Behaviour>
    private let calls = Mutex<[String]>([])
    init(_ behaviour: Behaviour) { state = Mutex(behaviour) }

    var log: [String] { calls.withLock { $0 } }

    func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
        let query = request.url.query ?? ""
        let name = query.contains("object-lock") ? "LOCK" : query.contains("list-type") ? "LIST" : request.method.rawValue
        calls.withLock { $0.append(name) }
        let now = state.withLock { $0 }
        let xml: HTTPHeaders = ["Content-Type": "application/xml"]
        switch name {
        case "LOCK":
            return AWSHTTPResponse(status: now.lockStatus, headers: xml, body: .init(string: now.lockBody))
        case "LIST":
            let body = now.stored == nil ? "" : "<Contents><Key>keys/daily.age</Key><Size>9</Size></Contents>"
            return AWSHTTPResponse(status: .ok, headers: xml, body: .init(
                string: "<ListBucketResult><IsTruncated>false</IsTruncated>\(body)</ListBucketResult>"))
        case "HEAD":
            guard now.headStatus == .ok else { return AWSHTTPResponse(status: now.headStatus, headers: [:]) }
            guard let stored = now.stored else { return AWSHTTPResponse(status: .notFound, headers: [:]) }
            var headers: HTTPHeaders = ["Content-Length": "\(stored.count)"]
            if let checksum = now.checksum { headers.add(name: "x-amz-checksum-crc64nvme", value: checksum) }
            return AWSHTTPResponse(status: .ok, headers: headers)
        case "GET":
            guard now.getStatus == .ok, let stored = now.stored else {
                return AWSHTTPResponse(
                    status: now.getStatus, headers: xml, body: .init(string: "<Error><Code>\(now.getError)</Code><Message>m</Message></Error>"))
            }
            let sent = stored.prefix(now.endsAfter ?? stored.count)
            let chunks = stride(from: 0, to: sent.count, by: 40_000).map {
                ByteBuffer(bytes: sent[$0..<min($0 + 40_000, sent.count)])
            }
            return AWSHTTPResponse(
                status: .ok, headers: ["Content-Length": "\(stored.count)"],
                body: .init(asyncSequence: AsyncStream { c in chunks.forEach { c.yield($0) }; c.finish() }, length: nil))
        default:
            let bytes = try await request.body.collect(upTo: 1 << 24)
            state.withLock { $0.stored = Data(bytes.readableBytesView) }
            return AWSHTTPResponse(status: .ok, headers: [:])
        }
    }

    func shutdown() async throws {}
}

final class ReadBackTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws { directory = try TestFiles.makeTempDirectory() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private let data = TestFiles.randomData(count: 300_000)

    private func request() throws -> UploadRequest {
        try TestFiles.makeRequest(data: data, in: directory, key: "2026/12/a.age")
    }

    private func bucket(_ client: PlainS3, storageClass: String = "STANDARD") -> S3Destination {
        S3Destination(
            id: "cold",
            settings: S3Settings(
                endpoint: "https://s3.example.test", region: "x", bucket: "b", accessKeyID: "k", storageClass: storageClass),
            secretAccessKey: "s", checksLocalCRCBeforePut: true, httpClient: client)
    }

    private func error(_ body: () async throws -> Void) async -> DestinationError? {
        do { try await body(); return nil } catch { return error as? DestinationError }
    }

    // MARK: - S3

    func testAnObjectWithoutAChecksumIsReadBack() async throws {
        let client = PlainS3(.init())
        let bucket = bucket(client)
        let r = try request()
        try await bucket.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
        XCTAssertFalse(client.log.contains("GET"), "the upload leaves the check to verify")

        let read = ProgressRecorder()
        let verified = try await bucket.verify(r, progress: { read.record($0) })
        XCTAssertTrue(verified)
        XCTAssertTrue(client.log.contains("GET"))
        XCTAssertEqual(read.values.last, TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))

        // One bit differs, the size is right.
        var wrong = data
        wrong[150_000] ^= 1
        client.state.withLock { $0.stored = wrong }
        let different = try await bucket.verify(r)
        XCTAssertFalse(different)
        let refused = await error { try await bucket.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in }) }
        XCTAssertEqual(refused, .remoteFileChanged)
        XCTAssertEqual(client.state.withLock { $0.stored }, wrong, "nothing is replaced")
    }

    func testAChecksumOfTheServerIsUsedAndADifferentOneIsAFailure() async throws {
        let r = try request()
        let client = PlainS3(.init(stored: data, checksum: CRC64NVME.base64(r.crc64)))
        let bucket = bucket(client)
        let verified = try await bucket.verify(r)
        XCTAssertTrue(verified)

        // The bytes are right, but the server says otherwise: never "not supported", never read back.
        client.state.withLock { $0.checksum = CRC64NVME.base64(r.crc64 ^ 1) }
        let different = try await bucket.verify(r)
        XCTAssertFalse(different)
        XCTAssertEqual(client.log, ["HEAD", "HEAD"])
    }

    func testAnErrorIsNeverTakenForNoChecksum() async throws {
        let r = try request()
        let client = PlainS3(.init(stored: data, headStatus: .internalServerError))
        let bucket = bucket(client)
        guard case .unreachable = await error({ _ = try await bucket.verify(r) }) else {
            return XCTFail("a server error is an error")
        }
        XCTAssertEqual(client.log, ["HEAD"])

        // The read-back fails half way: an error, not "the object is different".
        client.state.withLock { $0.headStatus = .ok; $0.endsAfter = 120_000 }
        guard case .unreachable = await error({ _ = try await bucket.verify(r) }) else {
            return XCTFail("a connection that ends early is an error")
        }
    }

    func testAnArchiveWithoutChecksumsSaysWhatIsWrong() async throws {
        let r = try request()
        let client = PlainS3(.init(stored: data, getStatus: .forbidden, getError: "InvalidObjectState"))
        let bucket = bucket(client, storageClass: "DEEP_ARCHIVE")
        let refused = await error { _ = try await bucket.verify(r) }
        XCTAssertEqual(refused, .misconfigured(S3Destination.unreadableArchiveMessage))
        XCTAssertEqual(client.log, ["HEAD"], "an archive is never asked for the file")
    }

    // MARK: - What the connection test learns

    func testTheProbeReadsTheLockAndTheChecksums() async throws {
        let enabled = """
            <ObjectLockConfiguration><ObjectLockEnabled>Enabled</ObjectLockEnabled></ObjectLockConfiguration>
            """
        let client = PlainS3(.init(stored: data, checksum: "AAAA", lockStatus: .ok, lockBody: enabled))
        let bucket = bucket(client)
        var facts = await bucket.facts(deleteLock: nil)
        XCTAssertEqual(facts, PlaceFacts(deleteLock: true, verifiesByReading: false))
        XCTAssertTrue(client.log.allSatisfy { ["LOCK", "LIST", "HEAD"].contains($0) }, "nothing is written")

        client.state.withLock {
            $0.checksum = nil
            $0.lockStatus = .notFound
            $0.lockBody = "<Error><Code>ObjectLockConfigurationNotFoundError</Code><Message>m</Message></Error>"
        }
        facts = await bucket.facts(deleteLock: nil)
        XCTAssertEqual(facts, PlaceFacts(deleteLock: false, verifiesByReading: true))

        // No answer to either question is no answer. The place counts as before.
        let callsBefore = client.log.count
        for (status, code) in [(HTTPResponseStatus.forbidden, "AccessDenied"), (.notImplemented, "NotImplemented"),
                               (.notFound, "NoSuchBucket"), (.internalServerError, "InternalError")] {
            client.state.withLock {
                $0.headStatus = .forbidden
                $0.lockStatus = status
                $0.lockBody = "<Error><Code>\(code)</Code><Message>m</Message></Error>"
            }
            facts = await bucket.facts(deleteLock: nil)
            XCTAssertEqual(facts, PlaceFacts(), code)
        }
        client.state.withLock { $0.stored = nil; $0.headStatus = .ok }
        facts = await bucket.facts(deleteLock: nil)
        XCTAssertNil(facts.verifiesByReading, "an empty bucket says nothing about checksums")
        XCTAssertTrue(
            client.log.dropFirst(callsBefore).allSatisfy { ["LOCK", "LIST", "HEAD"].contains($0) },
            "nothing is written where a lock may be (S3ProviderTests has the rest)")
    }

    // MARK: - SFTP

    private func withBox(_ body: (SFTPBox) async throws -> Void) async throws {
        let box = try await SFTPBox.start()
        defer { box.stop() }
        try await body(box)
    }

    func testAServerWithoutSha256sumIsReadBack() async throws {
        for refusal in [SFTPBox.Answer.fail(127), .refuse] {
            try await withBox { box in
                box.onRequest { $0.kind == .exec ? refusal : .normal }
                let server = box.destination()
                let r = try TestFiles.makeRequest(
                    data: TestFiles.randomData(count: 3_000_000), in: self.directory, key: "2026/12/a.age")
                try await server.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
                let read = ProgressRecorder()
                let verified = try await server.verify(r, progress: { read.record($0) })
                XCTAssertTrue(verified)
                XCTAssertEqual(read.values.last?.bytesDone, r.byteCount)
                XCTAssertEqual(box.count(.exec), 1, "asked once, then remembered")

                var bytes = try Data(contentsOf: box.file(r.key))
                bytes[1_234_567] ^= 1
                try bytes.write(to: box.file(r.key))
                let different = try await server.verify(r)
                XCTAssertFalse(different)
                let refused = await self.error {
                    try await server.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
                }
                XCTAssertEqual(refused, .remoteFileChanged)
                XCTAssertEqual(try Data(contentsOf: box.file(r.key)), bytes, "nothing is replaced")
            }
        }
    }

    func testAWrongPartialIsFoundByReading() async throws {
        try await withBox { box in
            box.onRequest { $0.kind == .exec ? .fail(127) : .normal }
            // The part on the server is not what this Mac sent.
            let data = TestFiles.randomData(count: 9_000_000)
            let r = try TestFiles.makeRequest(data: data, in: self.directory, key: "2026/12/a.age")
            let partial = box.file(r.key + ".partial")
            try FileManager.default.createDirectory(
                at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: 9_000_000).write(to: partial)
            let refused = await self.error {
                try await box.destination().upload(
                    r, resume: SFTPResumeState(offset: 9_000_000).encoded(), saveResume: { _ in }, progress: { _ in })
            }
            XCTAssertEqual(refused, .verificationMismatch)
            XCTAssertFalse(FileManager.default.fileExists(atPath: box.file(r.key).path), "it never gets its name")
        }
    }

    func testAFailingSha256sumIsNeverTakenForAMissingOne() async throws {
        try await withBox { box in
            let server = box.destination()
            let r = try self.request()
            try await server.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
            for code in [UInt32(1), 2, 126, 255] {
                box.onRequest { $0.kind == .exec ? .fail(code) : .normal }
                let refused = await self.error { _ = try await server.verify(r) }
                XCTAssertEqual(refused, .unreachable("sha256sum failed with exit code \(code)."))
            }
            box.onRequest { $0.kind == .exec ? .cut : .normal }
            guard case .unreachable = await self.error({ _ = try await server.verify(r) }) else {
                return XCTFail("a connection that ends is an error")
            }
            XCTAssertEqual(box.count(.read), 0, "nothing was read back")
        }
    }

    func testASavedAnswerSkipsTheCommand() async throws {
        try await withBox { box in
            var settings = box.settings()
            settings.verifiesByReading = true
            let server = SFTPDestination(id: "hot", settings: settings, password: "pw")
            let r = try self.request()
            try await server.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
            let verified = try await server.verify(r)
            XCTAssertTrue(verified)
            XCTAssertEqual(box.count(.exec), 0)
        }
    }

    /// `roll` and `/home/u/roll` can be one folder. Only the server knows.
    func testTheServerSaysTheFullPathOfAFolder() async throws {
        try await withBox { box in
            let server = box.destination()
            var path = try await server.realPath(of: "roll")
            XCTAssertNil(path, "an answer that is no full path says nothing")
            box.setHome("/home/u")
            path = try await server.realPath(of: "roll/")
            XCTAssertEqual(path, "/home/u/roll")
            path = try await server.realPath(of: "/home/u/roll")
            XCTAssertEqual(path, "/home/u/roll")
            path = try await server.realPath(of: "")
            XCTAssertEqual(path, "/home/u")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: box.root.path), [], "nothing is made")
        }
    }

    func testTheProbeAsksForAChecksumWithoutLeavingAFile() async throws {
        try await withBox { box in
            let server = box.destination()
            try await server.checkConnection()
            box.onRequest { $0.kind == .exec ? .fail(127) : .normal }
            var facts = await server.facts(deleteLock: nil)
            XCTAssertEqual(facts, PlaceFacts(verifiesByReading: true))

            // With a file of the backup there, its checksum is the answer.
            let r = try TestFiles.makeRequest(data: self.data, in: self.directory, key: "keys/daily.age")
            box.onRequest { _ in .normal }
            try await server.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
            facts = await server.facts(deleteLock: nil)
            XCTAssertEqual(facts, PlaceFacts(verifiesByReading: false))

            // A server that lets nobody run commands: not proven, but the form can offer the other way.
            box.onRequest { $0.kind == .exec ? .fail(1) : .normal }
            facts = await server.facts(deleteLock: nil)
            XCTAssertEqual(facts, PlaceFacts(answersNoCommands: true))
            let hasty = SFTPDestination(
                id: "hot", settings: box.settings(), password: "pw", timings: .init(probeTimeout: .milliseconds(200)))
            box.onRequest { $0.kind == .exec ? .silence : .normal }
            facts = await hasty.facts(deleteLock: nil)
            XCTAssertEqual(facts, PlaceFacts(answersNoCommands: true))
            XCTAssertEqual(
                FileManager.default.enumerator(atPath: box.root.path)?.allObjects.count, 3, "roll, keys and its file")
        }
    }
}
