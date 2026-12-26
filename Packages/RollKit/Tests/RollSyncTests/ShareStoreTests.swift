import Foundation
import NIOCore
import SotoS3
import Synchronization
import XCTest
@testable import RollSync

/// `S3ShareStore`: what goes to the public storage, with which headers, and that a list hides nothing.
final class ShareStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws { directory = try TestFiles.makeTempDirectory() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func store(
        _ bucket: FakeBucket, partSize: Int = S3ShareStore.standardPartSize, abortLimit: Duration = .seconds(5)
    ) -> S3ShareStore {
        S3ShareStore(
            settings: ShareStoreSettings(
                endpoint: "https://s3.example.test", region: "us-east-va", bucket: "shares", accessKeyID: "k"),
            secretAccessKey: "s", partSize: partSize, abortLimit: abortLimit, httpClient: bucket)
    }

    private func upload(_ key: String, _ body: ShareUpload.Body) -> ShareUpload {
        ShareUpload(key: key, body: body, contentType: "text/html; charset=utf-8", cacheControl: "no-cache")
    }

    // MARK: Put

    func testAnObjectIsPublicAndHasItsTypeAndCacheHeader() async throws {
        let bucket = FakeBucket()
        try await store(bucket).put(upload("s/a/index.html", .data(Data("page".utf8))))
        let object = try XCTUnwrap(bucket.objects["s/a/index.html"]?.last)
        XCTAssertEqual(object.body, Data("page".utf8))
        XCTAssertEqual(object.headers["x-amz-acl"].first, "public-read")
        XCTAssertEqual(object.headers["cache-control"].first, "no-cache")
        XCTAssertEqual(object.headers["content-type"].first, "text/html; charset=utf-8")
        XCTAssertNotNil(object.headers["content-md5"].first, "the storage checks what arrives")
    }

    func testALargeFileGoesUpInPartsWithTheSameHeaders() async throws {
        let bucket = FakeBucket()
        let data = Data((0..<2_500).map { UInt8($0 % 251) })
        let file = directory.appendingPathComponent("video")
        try data.write(to: file)
        try await store(bucket, partSize: 1_000).put(upload("s/a/files/1", .file(file)))
        let object = try XCTUnwrap(bucket.objects["s/a/files/1"]?.last)
        XCTAssertEqual(object.body, data)
        XCTAssertEqual(object.headers["x-amz-acl"].first, "public-read")
        XCTAssertEqual(object.headers["cache-control"].first, "no-cache")
        XCTAssertTrue(bucket.uploads.isEmpty)
    }

    func testAFailedPartLeavesNoUnfinishedUpload() async throws {
        let bucket = FakeBucket()
        bucket.fail { request in request.query["partNumber"] == "2" ? (403, "AccessDenied", "Access Denied") : nil }
        let file = directory.appendingPathComponent("video")
        try Data(count: 2_500).write(to: file)
        do {
            try await store(bucket, partSize: 1_000).put(upload("s/a/files/1", .file(file)))
            XCTFail("a refused part must throw")
        } catch DestinationError.authenticationFailed {}
        XCTAssertTrue(bucket.uploads.isEmpty)
        XCTAssertNil(bucket.objects["s/a/files/1"])
    }

    /// The process can be about to end: launchd gives it only some seconds.
    func testAStorageThatHangsDoesNotHoldTheEndOfAnUpload() async throws {
        let bucket = FakeBucket()
        bucket.fail { $0.query["partNumber"] == "2" ? (403, "AccessDenied", "Access Denied") : nil }
        bucket.hang { $0.method == .DELETE }
        let file = directory.appendingPathComponent("video")
        try Data(count: 2_500).write(to: file)
        let start = ContinuousClock.now
        do {
            try await store(bucket, partSize: 1_000, abortLimit: .milliseconds(200)).put(upload("s/a/files/1", .file(file)))
            XCTFail("a refused part must throw")
        } catch DestinationError.authenticationFailed {}
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    /// Some providers have no object ACLs. There the bucket is public in another way, and the header is an error.
    func testAStorageWithoutACLsGetsTheObjectWithoutTheHeader() async throws {
        let bucket = FakeBucket()
        bucket.fail { request in
            request.headers["x-amz-acl"].isEmpty
                ? nil : (400, "AccessControlListNotSupported", "The bucket does not allow ACLs")
        }
        let store = store(bucket)
        try await store.put(upload("s/a/list", .data(Data("1".utf8))))
        try await store.put(upload("s/a/list", .data(Data("2".utf8))))
        XCTAssertEqual(bucket.objects["s/a/list"]?.last?.body, Data("2".utf8))
        XCTAssertEqual(bucket.requests.filter { $0.method == .PUT }.count, 3, "it asks only once")
    }

    /// A key that may not set the ACL is a mistake in its policy: the user has to know.
    func testAKeyThatMayNotSetTheACLFails() async throws {
        let bucket = FakeBucket()
        bucket.fail { request in request.headers["x-amz-acl"].isEmpty ? nil : (403, "AccessDenied", "Access Denied") }
        do {
            try await store(bucket).put(upload("s/a/list", .data(Data("1".utf8))))
            XCTFail("must throw")
        } catch DestinationError.authenticationFailed {}
        XCTAssertNil(bucket.objects["s/a/list"])
    }

    // MARK: List

    func testTheListShowsOldVersionsAndUnfinishedUploads() async throws {
        let bucket = FakeBucket(keepsVersions: true)
        let store = store(bucket)
        try await store.put(upload("s/a/list", .data(Data("1".utf8))))
        try await store.put(upload("s/a/list", .data(Data("2".utf8))))
        try await store.put(upload("s/b/list", .data(Data("3".utf8))))
        bucket.addUpload("s/a/files/1")
        let found = try await store.list(prefix: "s/a/")
        XCTAssertEqual(found.filter { $0.key == "s/a/list" }.map(\.isOld).sorted { $0 && !$1 }, [true, false])
        XCTAssertEqual(found.filter { $0.uploadID != nil }.map(\.key), ["s/a/files/1"])
        XCTAssertFalse(found.contains { $0.key.hasPrefix("s/b/") })
    }

    func testTheListGoesOnToTheLastPage() async throws {
        let bucket = FakeBucket(pageSize: 2)
        let store = store(bucket)
        for index in 0..<5 { try await store.put(upload("s/a/files/\(index)", .data(Data("x".utf8)))) }
        let found = try await store.list(prefix: "s/a/")
        XCTAssertEqual(Set(found.map(\.key)).count, 5)
    }

    func testAStorageWithoutVersionsListsItsObjects() async throws {
        let bucket = FakeBucket()
        bucket.fail { $0.query["versions"] != nil ? (501, "NotImplemented", "ListObjectVersions is not implemented") : nil }
        let store = store(bucket)
        try await store.put(upload("s/a/list", .data(Data("1".utf8))))
        let found = try await store.list(prefix: "s/a/")
        XCTAssertEqual(found, [ShareStoredItem(key: "s/a/list")])
    }

    /// An old version that the key may not list would stay public without a word.
    func testAKeyThatMayNotListVersionsFails() async throws {
        let bucket = FakeBucket()
        bucket.fail { $0.query["versions"] != nil ? (403, "AccessDenied", "Access Denied") : nil }
        do {
            _ = try await store(bucket).list(prefix: "s/a/")
            XCTFail("must throw")
        } catch DestinationError.authenticationFailed {}
    }

    func testItSeesAFileThatIsNoSharedAlbum() async throws {
        for (key, expected) in [("s/a/list", false), ("catalog/roll-1.sqlite.age", true), ("test.txt", true)] {
            let bucket = FakeBucket()
            let store = store(bucket)
            for index in 0..<3 { try await store.put(upload("s/x/files/\(index)", .data(Data("x".utf8)))) }
            try await store.put(upload(key, .data(Data("x".utf8))))
            let found = try await store.hasObjects(outside: "s/")
            XCTAssertEqual(found, expected, key)
        }
    }

    // MARK: Delete

    func testListAndDeleteLeaveNothingAlsoInABucketWithVersions() async throws {
        for keepsVersions in [false, true] {
            let bucket = FakeBucket(keepsVersions: keepsVersions)
            let store = store(bucket)
            for key in ["s/a/list", "s/a/list", "s/a/files/1", "s/a/files/2"] {
                try await store.put(upload(key, .data(Data("x".utf8))))
            }
            try await store.put(upload("s/other/list", .data(Data("x".utf8))))
            bucket.addUpload("s/a/files/3")
            // First by name: from here on no visitor sees it. In a bucket with versions this only hides it.
            try await store.delete([ShareStoredItem(key: "s/a/list")])
            XCTAssertNil(bucket.visible("s/a/list"))
            try await store.delete(try await store.list(prefix: "s/a/"))
            let left = try await store.list(prefix: "s/a/")
            XCTAssertEqual(left, [])
            XCTAssertNotNil(bucket.visible("s/other/list"))
            XCTAssertTrue(bucket.uploads.isEmpty)
        }
    }

    /// A bucket that keeps no versions calls its only one "null". A delete with that name needs a right for versions,
    /// which the policy of OVHcloud does not have; the name of the file is enough.
    func testABucketWithoutVersionsNeedsNoRightForVersions() async throws {
        let bucket = FakeBucket()
        let store = store(bucket)
        try await store.put(upload("s/a/list", .data(Data("x".utf8))))
        bucket.rename("s/a/list", to: "null")
        bucket.fail { $0.query["versionId"] != nil ? (403, "AccessDenied", "Access Denied") : nil }
        let found = try await store.list(prefix: "s/a/")
        XCTAssertEqual(found, [ShareStoredItem(key: "s/a/list")])
        try await store.delete(found)
        XCTAssertNil(bucket.visible("s/a/list"))
    }

    /// Versions came later: the first one is still called "null", and a newer one hides it.
    func testAnOldVersionWithoutANameKeepsItsID() async throws {
        let bucket = FakeBucket(keepsVersions: true)
        let store = store(bucket)
        try await store.put(upload("s/a/list", .data(Data("1".utf8))))
        bucket.rename("s/a/list", to: "null")
        try await store.put(upload("s/a/list", .data(Data("2".utf8))))
        let found = try await store.list(prefix: "s/a/")
        XCTAssertTrue(found.contains(ShareStoredItem(key: "s/a/list", versionID: "null", isOld: true)))
        try await store.delete(found)
        let left = try await store.list(prefix: "s/a/")
        XCTAssertEqual(left, [])
    }

    func testDeletingWhatIsGoneWorksAndARefusalThrows() async throws {
        let bucket = FakeBucket()
        try await store(bucket).delete([ShareStoredItem(key: "s/a/gone"), ShareStoredItem(key: "s/a/x", uploadID: "none")])
        bucket.fail { $0.method == .DELETE ? (403, "AccessDenied", "Access Denied") : nil }
        do {
            try await store(bucket).delete([ShareStoredItem(key: "s/a/list")])
            XCTFail("must throw")
        } catch DestinationError.authenticationFailed {}
        bucket.fail { $0.method == .DELETE ? (403, "AccessDenied", "Access Denied because object protected by object lock.") : nil }
        do {
            try await store(bucket).delete([ShareStoredItem(key: "s/a/list")])
            XCTFail("must throw")
        } catch DestinationError.locked {}
    }

    func testKeysOutsideTheRulesAreRefused() async throws {
        let bucket = FakeBucket()
        for key in ["../x", "s//x", "s/ü"] {
            do {
                try await store(bucket).put(upload(key, .data(Data())))
                XCTFail(key)
            } catch DestinationError.misconfigured {}
        }
        XCTAssertTrue(bucket.requests.isEmpty)
    }
}

/// A bucket in memory that answers like S3.
final class FakeBucket: AWSHTTPClient, Sendable {
    struct Request: Sendable {
        var method: HTTPMethod
        var key: String
        var query: [String: String]
        var headers: HTTPHeaders
        var body: Data
    }

    struct Object: Sendable {
        var id: String
        var body: Data
        var headers: HTTPHeaders
        var isMarker = false
    }

    private struct State {
        var objects: [String: [Object]] = [:]
        var uploads: [String: (key: String, headers: HTTPHeaders, parts: [Int: Data])] = [:]
        var requests: [Request] = []
        var failure: (@Sendable (Request) -> (Int, String, String)?)?
        var hangs: (@Sendable (Request) -> Bool)?
        var next = 0
    }

    private let state = Mutex(State())
    private let keepsVersions: Bool
    private let pageSize: Int

    init(keepsVersions: Bool = false, pageSize: Int = 1000) {
        self.keepsVersions = keepsVersions
        self.pageSize = pageSize
    }

    var objects: [String: [Object]] { state.withLock { $0.objects } }
    var uploads: [String] { state.withLock { Array($0.uploads.keys) } }
    var requests: [Request] { state.withLock { $0.requests } }
    func fail(_ failure: @escaping @Sendable (Request) -> (Int, String, String)?) { state.withLock { $0.failure = failure } }
    /// These requests get no answer until they are cancelled.
    func hang(_ hangs: @escaping @Sendable (Request) -> Bool) { state.withLock { $0.hangs = hangs } }
    /// Gives the newest version of an object this id.
    func rename(_ key: String, to id: String) {
        state.withLock { state in
            guard let last = state.objects[key]?.indices.last else { return }
            state.objects[key]?[last].id = id
        }
    }
    func addUpload(_ key: String) { state.withLock { $0.uploads["left-\(key)"] = (key, [:], [:]) } }
    /// What a visitor gets.
    func visible(_ key: String) -> Data? {
        objects[key]?.last.flatMap { $0.isMarker ? nil : $0.body }
    }

    func execute(request: AWSHTTPRequest, timeout: TimeAmount, logger: Logger) async throws -> AWSHTTPResponse {
        let components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        let path = (components?.path ?? "").split(separator: "/").dropFirst().joined(separator: "/")
        let body = try await Data(buffer: request.body.collect(upTo: 1 << 26))
        let received = Request(method: request.method, key: path, query: query, headers: request.headers, body: body)
        if state.withLock({ $0.hangs })?(received) == true { try await Task.sleep(for: .seconds(60)) }
        return state.withLock { state in
            state.requests.append(received)
            if let (status, code, message) = state.failure?(received) {
                return Self.xml(status, "<Error><Code>\(code)</Code><Message>\(message)</Message></Error>")
            }
            return answer(received, &state)
        }
    }

    private func answer(_ request: Request, _ state: inout State) -> AWSHTTPResponse {
        state.next += 1
        let id = "v\(state.next)"
        let key = request.key
        switch request.method {
        case .GET where request.query["versions"] != nil:
            return listing("ListVersionsResult", request, state.objects.flatMap { key, versions in
                versions.map { object in
                    let tag = object.isMarker ? "DeleteMarker" : "Version", latest = object.id == versions.last?.id
                    return (key, "<\(tag)><Key>\(key)</Key><VersionId>\(object.id)</VersionId><IsLatest>\(latest)</IsLatest></\(tag)>")
                }
            }, marker: "key-marker", next: "NextKeyMarker")
        case .GET where request.query["uploads"] != nil:
            return listing("ListMultipartUploadsResult", request, state.uploads.map { id, upload in
                (upload.key, "<Upload><Key>\(upload.key)</Key><UploadId>\(id)</UploadId></Upload>")
            }, marker: "key-marker", next: "NextKeyMarker")
        case .GET:
            return listing("ListBucketResult", request, state.objects.compactMap { key, versions in
                versions.last?.isMarker == false ? (key, "<Contents><Key>\(key)</Key><Size>1</Size></Contents>") : nil
            }, marker: "continuation-token", next: "NextContinuationToken")
        case .POST where request.query["uploads"] != nil:
            state.uploads[id] = (key, request.headers, [:])
            return Self.xml(200, "<InitiateMultipartUploadResult><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>")
        case .POST:
            guard let upload = state.uploads.removeValue(forKey: request.query["uploadId"] ?? "") else { return Self.xml(404, "") }
            let data = upload.parts.sorted { $0.key < $1.key }.reduce(into: Data()) { $0.append($1.value) }
            store(Object(id: id, body: data, headers: upload.headers), key, &state)
            return Self.xml(200, "<CompleteMultipartUploadResult><Key>\(key)</Key></CompleteMultipartUploadResult>")
        case .PUT:
            if let uploadID = request.query["uploadId"], let number = request.query["partNumber"].flatMap(Int.init) {
                state.uploads[uploadID]?.parts[number] = request.body
            } else {
                store(Object(id: id, body: request.body, headers: request.headers), key, &state)
            }
            return AWSHTTPResponse(status: .ok, headers: ["ETag": "\"\(id)\""])
        case .DELETE:
            if let uploadID = request.query["uploadId"] {
                guard state.uploads.removeValue(forKey: uploadID) != nil else {
                    return Self.xml(404, "<Error><Code>NoSuchUpload</Code></Error>")
                }
            } else if let version = request.query["versionId"] {
                state.objects[key]?.removeAll { $0.id == version }
                if state.objects[key]?.isEmpty == true { state.objects[key] = nil }
            } else if keepsVersions {
                state.objects[key, default: []].append(Object(id: id, body: Data(), headers: [:], isMarker: true))
            } else {
                state.objects[key] = nil
            }
            return AWSHTTPResponse(status: .noContent, headers: [:])
        default:
            return Self.xml(405, "<Error><Code>MethodNotAllowed</Code></Error>")
        }
    }

    private func store(_ object: Object, _ key: String, _ state: inout State) {
        state.objects[key] = (keepsVersions ? state.objects[key] ?? [] : []) + [object]
    }

    /// One page. The pages end between two names, so a marker is enough to go on.
    private func listing(
        _ root: String, _ request: Request, _ entries: [(key: String, xml: String)], marker: String, next: String
    ) -> AWSHTTPResponse {
        let prefix = request.query["prefix"] ?? ""
        let after = request.query[marker] ?? request.query["start-after"] ?? ""
        let rest = entries.filter { $0.key.hasPrefix(prefix) && $0.key > after }.sorted { $0.key < $1.key }
        let last = rest.count > pageSize ? rest[pageSize - 1].key : nil
        let page = rest.filter { last == nil || $0.key <= last! }
        let more = last.map { "<IsTruncated>true</IsTruncated><\(next)>\($0)</\(next)>" } ?? "<IsTruncated>false</IsTruncated>"
        return Self.xml(200, "<\(root)>\(more)\(page.map(\.xml).joined())</\(root)>")
    }

    private static func xml(_ status: Int, _ body: String) -> AWSHTTPResponse {
        AWSHTTPResponse(
            status: .init(statusCode: status), headers: ["Content-Type": "application/xml"],
            body: .init(string: "<?xml version=\"1.0\" encoding=\"UTF-8\"?>" + body))
    }

    func shutdown() async throws {}
}
