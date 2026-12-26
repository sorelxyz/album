import Darwin
import Foundation
import NIOCore
import os
import SotoS3
import Synchronization

public struct S3Settings: Sendable, Hashable {
    /// OVHcloud "Infrequent Access" on the `io` endpoint of 1-AZ regions (us-east-va, us-west-or).
    /// OVH Cold Archive (`DEEP_ARCHIVE`) exists only in Paris (eu-west-par).
    public static let defaultStorageClass = "STANDARD_IA"

    /// False for the archive classes: an object there has to be asked for hours before it can be read.
    public static func isReadableAtOnce(storageClass: String) -> Bool {
        !["DEEP_ARCHIVE", "GLACIER"].contains(storageClass)
    }

    public var endpoint: String
    public var region: String
    public var bucket: String
    public var accessKeyID: String
    public var storageClass: String = S3Settings.defaultStorageClass
    public var partSize: Int = 64 << 20
    public var concurrency: Int = 4
    /// The server refused the checksum headers of an upload. They are not sent, and each file is read back.
    public var refusesChecksums = false
    /// The bucket has no delete lock: a delete counts only when the object is really gone.
    public var confirmsDeletes = false

    public init(
        endpoint: String, region: String, bucket: String, accessKeyID: String,
        storageClass: String = S3Settings.defaultStorageClass, partSize: Int = 64 << 20, concurrency: Int = 4,
        refusesChecksums: Bool = false, confirmsDeletes: Bool = false
    ) {
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.accessKeyID = accessKeyID
        self.storageClass = storageClass
        self.partSize = partSize
        self.concurrency = concurrency
        self.refusesChecksums = refusesChecksums
        self.confirmsDeletes = confirmsDeletes
    }
}

/// A destination in an S3 bucket, built for OVHcloud Object Storage (CRC64NVME full-object checksums). The bucket
/// may have Object Lock (docs/TESTING.md); Milestone 1 does not check it, so the app never calls a copy "locked".
///
/// Files up to `partSize` use one `PutObject` with `x-amz-checksum-crc64nvme`. Larger files use a multipart upload
/// created with `ChecksumAlgorithm.crc64nvme` and `ChecksumType.fullObject`; resume state is saved after every part,
/// `ListParts` decides on resume which parts are done, and `CompleteMultipartUpload` carries the whole-file CRC so
/// the server checks it. Only `delete(key:)` calls `DeleteObject` (see `Destination`). `AbortMultipartUpload` is
/// called for an upload id that came in through resume state and that the server reports as unusable, and by
/// `delete(key:)` for every unfinished upload of the key.
///
/// A server that gives no CRC64NVME for an object (`HeadObject` answers without one) has the object read back and
/// compared by its SHA-256. A checksum that differs, and every error, is a failure and never "no checksum".
///
/// A server that refuses the checksum headers of an upload gets the request once more without them. When it takes that,
/// no request brings a checksum from then on (`learned`), and every file is read back.
public final class S3Destination: Destination, FactFinding {
    private static let log = os.Logger(subsystem: "app.roll.Roll", category: "s3")

    public let id: String
    public let settings: S3Settings
    private let secretAccessKey: String
    /// Test hook: when `false`, `PutObject` skips the local CRC check, so a live test can prove that the server
    /// rejects a wrong `x-amz-checksum-crc64nvme`.
    let checksLocalCRCBeforePut: Bool
    /// Test hook: answers every HTTP request instead of the network.
    let httpClient: (any AWSHTTPClient)?
    /// What the server showed that it does not know. The network layer tries a 501 several times, with waits, so nothing is
    /// asked for each file again. A connection test asks once more (`facts`), and so do some errors that can pass.
    private struct Server {
        /// False once it took an upload only without checksum headers. This is saved for the place (`learned`).
        var takesChecksums: Bool
        /// `HeadObject` was refused only because it asked for the checksum: since when, and when last. That can be a
        /// passing error, so the server is asked again after `askAgainAfter`.
        var refusedHeads: (since: Date, last: Date)?
        var listsVersions = true
        /// The upload of a connection test can still be open.
        var hasOpenProbe = false
    }
    private let server: Mutex<Server>
    private var sendsChecksums: Bool { server.withLock { $0.takesChecksums } }
    private let now: @Sendable () -> Date

    public convenience init(id: String, settings: S3Settings, secretAccessKey: String) {
        self.init(id: id, settings: settings, secretAccessKey: secretAccessKey, checksLocalCRCBeforePut: true)
    }

    init(
        id: String, settings: S3Settings, secretAccessKey: String, checksLocalCRCBeforePut: Bool,
        httpClient: (any AWSHTTPClient)? = nil, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.id = id
        self.settings = settings
        self.secretAccessKey = secretAccessKey
        self.checksLocalCRCBeforePut = checksLocalCRCBeforePut
        self.httpClient = httpClient
        self.now = now
        server = Mutex(Server(takesChecksums: !settings.refusesChecksums))
    }

    /// The keys, the library information, the catalog copies and the editing copies are what a recovery reads first, so they
    /// never go to an archive whose files take hours to come back.
    static func storageClass(forKey key: String, setting: String) -> String {
        let isReadFirst = ["keys/", "library/", "catalog/"].contains { key.hasPrefix($0) } || key.hasSuffix(".edit.age")
        return isReadFirst && ["DEEP_ARCHIVE", "GLACIER"].contains(setting) ? "STANDARD" : setting
    }

    // MARK: - Destination

    public func upload(
        _ r: UploadRequest,
        resume: Data?,
        saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try ObjectKey.validate(r.key)
        let name = Self.storageClass(forKey: r.key, setting: settings.storageClass)
        guard let storageClass = S3.StorageClass(rawValue: name) else {
            throw DestinationError.misconfigured("\(name) is not an S3 storage class.")
        }
        guard (1...64).contains(settings.concurrency) else {
            throw DestinationError.misconfigured("S3 concurrency must be between 1 and 64.")
        }
        let fileSize = try Self.size(of: r.localFile)
        guard fileSize == r.byteCount else {
            throw DestinationError.misconfigured(
                "\(r.localFile.lastPathComponent) has \(fileSize) bytes, expected \(r.byteCount).")
        }

        try await withS3 { s3 in
            let stored = try await self.storedState(s3, r) { _ in
                progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
            }
            switch stored {
            case .matches:
                progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
                return
            case .differs, .noChecksum:
                throw DestinationError.remoteFileChanged
            case .missing:
                break
            }
            if r.byteCount <= Int64(self.settings.partSize) {
                try await self.putObject(s3, r, storageClass: storageClass, progress: progress)
            } else {
                try await self.multipartUpload(
                    s3, r, storageClass: storageClass, resume: resume, saveResume: saveResume, progress: progress)
            }
        }
    }

    public func verify(_ r: UploadRequest) async throws -> Bool {
        try await verify(r, progress: { _ in })
    }

    public func verify(_ r: UploadRequest, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> Bool {
        try ObjectKey.validate(r.key)
        return try await withS3 { s3 in
            try await self.storedState(s3, r, progress: progress) == .matches
        }
    }

    public func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try ObjectKey.validate(key)
        try await withS3 { s3 in
            let response = try await s3.getObject(.init(bucket: self.settings.bucket, key: key))
            let total = response.contentLength ?? 0
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            try output.truncate(atOffset: 0)
            var done: Int64 = 0
            for try await buffer in response.body {
                try output.write(contentsOf: Data(buffer.readableBytesView))
                done += Int64(buffer.readableBytes)
                progress(TransferProgress(bytesDone: done, bytesTotal: total))
            }
            try output.synchronize()
        }
    }

    public func list(prefix: String) async throws -> [RemoteObject] {
        try await withS3 { s3 in
            var objects: [RemoteObject] = []
            var token: String?
            repeat {
                let page = try await s3.listObjectsV2(.init(
                    bucket: self.settings.bucket, continuationToken: token, prefix: prefix))
                for object in page.contents ?? [] {
                    guard let key = object.key else { continue }
                    objects.append(RemoteObject(key: key, size: object.size ?? 0))
                }
                token = page.isTruncated == true ? page.nextContinuationToken : nil
            } while token != nil
            return objects.sorted { $0.key < $1.key }
        }
    }

    public func checkConnection() async throws {
        try await withS3 { s3 in
            _ = try await s3.headBucket(.init(bucket: self.settings.bucket))
        }
    }

    /// Whether the bucket has Object Lock, and whether the server gives checksums (asked for a file of this backup).
    public func facts(deleteLock known: Bool?) async -> PlaceFacts {
        var facts = PlaceFacts()
        let hasOpenProbe = server.withLock { server in
            (server.refusedHeads, server.listsVersions) = (nil, true)
            return server.hasOpenProbe
        }
        let refusedBefore = !sendsChecksums
        if refusedBefore { await retryChecksums() } else if hasOpenProbe { await endProbe() }
        facts.deleteLock = try? await withS3 { s3 -> Bool? in
            do {
                let lock = try await s3.getObjectLockConfiguration(.init(bucket: self.settings.bucket))
                return lock.objectLockConfiguration.objectLockEnabled == .enabled ? true : nil
            } catch let error as AWSErrorType where error.errorCode == "ObjectLockConfigurationNotFoundError" {
                return false
            }
        }
        facts.verifiesByReading = try? await withS3 { s3 -> Bool? in
            let page = try await s3.listObjectsV2(.init(bucket: self.settings.bucket, maxKeys: 1, prefix: probePrefix))
            guard let key = page.contents?.first?.key else { return nil }
            return try await self.head(s3, key: key).checksumCRC64NVME == nil
        }
        // A server that gave a checksum knows them. Else a small file shows it, but only where it can be removed again:
        // the server said that there is no lock, or the user did.
        let mayTry = facts.deleteLock != true && known != true && (facts.deleteLock == false || known == false)
        if mayTry, sendsChecksums, facts.verifiesByReading != false {
            // Not cut off when the test is: the file must go again.
            facts.verifiesByReading = await Task { await self.tryChecksum() }.value ?? facts.verifiesByReading
        }
        if !sendsChecksums {
            facts.refusesChecksums = true
            facts.verifiesByReading = true
        } else if refusedBefore {
            facts.refusesChecksums = false
        }
        return facts
    }

    /// Also that a saved refusal is over: a test that ran out of time could not say it.
    public func learned() -> PlaceFacts {
        guard sendsChecksums else { return PlaceFacts(verifiesByReading: true, refusesChecksums: true) }
        return PlaceFacts(refusesChecksums: settings.refusesChecksums ? false : nil)
    }

    /// The one file that a connection test stores, for a moment.
    static let probeKey = "probe/connection-test"

    /// Stores a small file as an upload does, asks for its checksum, and removes it. True when the server gives none,
    /// nil when that is not known. A file that an earlier test could not remove is not written over.
    private func tryChecksum() async -> Bool? {
        let givesNone = try? await withS3 { s3 -> Bool in
            let data = ByteBuffer(string: "Album tested the connection.\n")
            if try await !self.isThere(s3, key: Self.probeKey) {
                _ = try await self.sending { checksums in
                    try await s3.putObject(.init(
                        body: .init(buffer: data), bucket: self.settings.bucket,
                        checksumAlgorithm: checksums ? .crc64nvme : nil,
                        checksumCRC64NVME: checksums ? CRC64NVME.base64(Self.crc64(data)) : nil,
                        contentLength: Int64(data.readableBytes), key: Self.probeKey, storageClass: .standard))
                }
            }
            return try await self.head(s3, key: Self.probeKey).checksumCRC64NVME == nil
        }
        try? await remove(Self.probeKey, confirming: true)
        return givesNone
    }

    /// One strange answer can have said that the server refuses checksums. Begins an upload with them and ends it at once:
    /// that stores no file, so it is good for a bucket with a lock too. Any error leaves things as they are.
    private func retryChecksums() async {
        // Not cut off when the test is, see `facts`.
        await Task {
            // An earlier test, before a restart, can have left one. When the search for it fails, the next test does it.
            let isClean = await endProbe()
            server.withLock { $0.hasOpenProbe = true }
            try? await withS3 { s3 in
                let started = try await s3.createMultipartUpload(.init(
                    bucket: self.settings.bucket, checksumAlgorithm: .crc64nvme, checksumType: .fullObject,
                    key: Self.probeKey, storageClass: .standard))
                self.server.withLock { $0.takesChecksums = true }
                guard let id = started.uploadId else { return }
                _ = try await s3.abortMultipartUpload(.init(bucket: self.settings.bucket, key: Self.probeKey, uploadId: id))
                if isClean { self.server.withLock { $0.hasOpenProbe = false } }
            }
            if server.withLock({ $0.hasOpenProbe }) { await endProbe() }
        }.value
    }

    /// The upload of a test stays open when its abort fails, or when the answer with its id is lost. This looks for it by
    /// its key. When that fails too (false), the next test does it.
    @discardableResult
    private func endProbe() async -> Bool {
        await Task {
            do {
                try await withS3 { s3 in try await self.abortUnfinishedUploads(s3, key: Self.probeKey) }
            } catch {
                return false
            }
            server.withLock { $0.hasOpenProbe = false }
            return true
        }.value
    }

    /// Runs an upload request with checksum headers. When the server refuses them it is sent once more without, and
    /// only when that works no later request has them. `plain` is for an upload that began without them.
    private func sending<T>(plain: Bool = false, _ request: (_ checksums: Bool) async throws -> T) async throws -> T {
        guard !plain, sendsChecksums else { return try await request(false) }
        do {
            return try await request(true)
        } catch where S3Failure.refusesChecksums(error) {
            let answer = try await request(false)
            server.withLock { $0.takesChecksums = false }
            return answer
        }
    }

    // MARK: - Pause and delete

    /// Deletes every version and delete marker of `key` (`ListObjectVersions`, then one `DeleteObject` with each
    /// version id), then aborts every unfinished multipart upload of `key`. A key with nothing stored is success. A version whose Object Lock retention refuses the delete
    /// is left, the others are still deleted, and the call then throws `.locked` with the latest retain-until
    /// date it could read. Refused credentials throw `.accessDenied`.
    ///
    /// Without a delete lock (`S3Settings.confirmsDeletes`) `HeadObject` must say that the object is gone. An object that
    /// is still there, because the server lists no versions, gets one plain `DeleteObject`. When that only hides it, the
    /// bucket keeps versions: that is an error, and the next try asks for the versions again.
    public func delete(key: String) async throws {
        try await remove(key, confirming: settings.confirmsDeletes)
    }

    private func remove(_ key: String, confirming: Bool) async throws {
        try ObjectKey.validate(key)
        do {
            try await withS3 { s3 in
                var versions: [String] = []
                var keyMarker: String?
                var versionMarker: String?
                var asks = !confirming || self.server.withLock { $0.listsVersions }
                while asks {
                    let page: S3.ListObjectVersionsOutput
                    do {
                        page = try await s3.listObjectVersions(.init(
                            bucket: self.settings.bucket, keyMarker: keyMarker, prefix: key, versionIdMarker: versionMarker))
                    } catch where confirming && S3Failure.isNotImplemented(error) {
                        self.server.withLock { $0.listsVersions = false }
                        break
                    }
                    versions += (page.versions ?? []).filter { $0.key == key }.compactMap(\.versionId)
                    versions += (page.deleteMarkers ?? []).filter { $0.key == key }.compactMap(\.versionId)
                    let more = page.isTruncated == true && (page.nextKeyMarker != nil || page.nextVersionIdMarker != nil)
                    keyMarker = more ? page.nextKeyMarker : nil
                    versionMarker = more ? page.nextVersionIdMarker : nil
                    asks = more
                }

                var locked = false
                var lockedUntil: Date?
                for versionID in versions {
                    do {
                        _ = try await s3.deleteObject(.init(bucket: self.settings.bucket, key: key, versionId: versionID))
                    } catch let error as AWSErrorType {
                        if Self.isNotFound(error) { continue }
                        guard Self.isRefusal(error) else { throw error }
                        // S3 answers a delete that a retention refuses with 403 AccessDenied, like a key without
                        // delete rights. The retention of the version tells them apart.
                        let until = try? await s3.getObjectRetention(
                            .init(bucket: self.settings.bucket, key: key, versionId: versionID)
                        ).retention.retainUntilDate
                        if let until, until > Date() {
                            locked = true
                            lockedUntil = max(lockedUntil ?? until, until)
                        } else if Self.mentionsLock(error) {
                            locked = true
                        } else {
                            throw DestinationError.accessDenied
                        }
                    }
                }
                // An unfinished multipart upload of the key (an upload stopped by the delete) holds parts that cost
                // storage and are not versions: abort it. Best effort: the versions are gone, so a failure here
                // (a key that may delete objects but not list uploads) is logged and does not fail the delete.
                do {
                    try await self.abortUnfinishedUploads(s3, key: key)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let detail = String(describing: error)
                    Self.log.error("Unfinished uploads of \(key, privacy: .public) could not be aborted: \(detail, privacy: .public)")
                }

                if locked { throw DestinationError.locked(until: lockedUntil) }
                guard confirming else { return }
                var presence = try await self.presence(s3, key: key)
                if presence == .there {
                    let answer = try await s3.deleteObject(.init(bucket: self.settings.bucket, key: key))
                    presence = try await self.presence(s3, key: key)
                    // A version id alone says nothing: some providers send one and keep no versions.
                    if presence == .gone, answer.deleteMarker == true { presence = .hidden }
                }
                switch presence {
                case .gone: break
                case .there: throw DestinationError.unreachable("The provider still has the file after the delete.")
                case .hidden:
                    self.server.withLock { $0.listsVersions = true }
                    throw DestinationError.unreachable("The provider still has an older version of the file after the delete.")
                }
            }
        } catch DestinationError.authenticationFailed {
            throw DestinationError.accessDenied
        }
    }

    /// Aborts the unfinished multipart uploads of exactly `key`.
    private func abortUnfinishedUploads(_ s3: S3, key: String) async throws {
        var uploadKeyMarker: String?
        var uploadIDMarker: String?
        uploads: repeat {
            let page: S3.ListMultipartUploadsOutput
            do {
                page = try await s3.listMultipartUploads(.init(
                    bucket: self.settings.bucket, keyMarker: uploadKeyMarker, prefix: key,
                    uploadIdMarker: uploadIDMarker))
            } catch let error as AWSErrorType where Self.isNotFound(error) {
                break uploads
            }
            for upload in page.uploads ?? [] where upload.key == key {
                guard let uploadID = upload.uploadId else { continue }
                do {
                    _ = try await s3.abortMultipartUpload(
                        .init(bucket: self.settings.bucket, key: key, uploadId: uploadID))
                } catch let error as AWSErrorType where Self.isNotFound(error) || error.errorCode == "NoSuchUpload" {
                    continue
                }
            }
            let more = page.isTruncated == true && (page.nextKeyMarker != nil || page.nextUploadIdMarker != nil)
            uploadKeyMarker = more ? page.nextKeyMarker : nil
            uploadIDMarker = more ? page.nextUploadIdMarker : nil
        } while uploadKeyMarker != nil || uploadIDMarker != nil
    }

    /// 403, or an error code that refuses the credentials.
    static func isRefusal(_ error: AWSErrorType) -> Bool {
        if error.context?.responseCode.code == 403 { return true }
        return ["AccessDenied", "InvalidAccessKeyId", "SignatureDoesNotMatch", "ObjectLocked"].contains(error.errorCode)
    }

    /// True when the error text says an Object Lock or retention refused the request.
    static func mentionsLock(_ error: AWSErrorType) -> Bool {
        if error.errorCode == "ObjectLocked" { return true }
        let text = (error.message ?? "").lowercased()
        return ["object lock", "objectlock", "retention", "worm", "locked"].contains { text.contains($0) }
    }

    // MARK: - Single object

    private func putObject(
        _ s3: S3, _ r: UploadRequest, storageClass: S3.StorageClass,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        let buffer = try Self.read(r.localFile, range: 0..<r.byteCount)
        guard !checksLocalCRCBeforePut || Self.crc64(buffer) == r.crc64 else {
            throw DestinationError.misconfigured("\(r.localFile.lastPathComponent) does not match its recorded CRC64.")
        }
        progress(TransferProgress(bytesDone: 0, bytesTotal: r.byteCount))
        _ = try await sending { checksums in
            try await s3.putObject(.init(
                body: .init(buffer: buffer),
                bucket: self.settings.bucket,
                checksumAlgorithm: checksums ? .crc64nvme : nil,
                checksumCRC64NVME: checksums ? CRC64NVME.base64(r.crc64) : nil,
                contentLength: r.byteCount,
                key: r.key,
                storageClass: storageClass))
        }
        progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
    }

    // MARK: - Multipart

    private func multipartUpload(
        _ s3: S3, _ r: UploadRequest, storageClass: S3.StorageClass, resume: Data?,
        saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        let plan = try S3PartPlan(byteCount: r.byteCount, partSize: settings.partSize)

        var uploadID: String?
        var done: [Int: S3ListedPart] = [:]
        var beganPlain = false
        if let resume, let state = try? S3ResumeState.decode(resume) {
            switch try await reconcile(s3, r, plan: plan, state: state) {
            case .usable(let parts):
                uploadID = state.uploadID
                done = parts
                beganPlain = state.withoutChecksums
            case .alreadyComplete:
                progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
                return
            case .gone:
                break
            }
        }

        let activeID: String
        if let uploadID {
            activeID = uploadID
        } else {
            let (created, hasChecksums) = try await sending { checksums in
                (try await s3.createMultipartUpload(.init(
                    bucket: self.settings.bucket,
                    checksumAlgorithm: checksums ? .crc64nvme : nil,
                    checksumType: checksums ? .fullObject : nil,
                    key: r.key,
                    storageClass: storageClass)), checksums)
            }
            beganPlain = !hasChecksums
            guard let id = created.uploadId else { throw DestinationError.unreachable("S3 returned no upload id.") }
            activeID = id
            done = [:]
        }
        let plain = beganPlain
        try await saveResume(
            S3ResumeState(uploadID: activeID, parts: done.mapValues(\.eTag), withoutChecksums: plain).encoded())

        var bytesDone = done.keys.reduce(Int64(0)) { $0 + Int64(plan.range(of: $1).count) }
        progress(TransferProgress(bytesDone: bytesDone, bytesTotal: r.byteCount))

        let missing = plan.missingParts(given: done)
        try await withThrowingTaskGroup(of: S3ListedPart.self) { group in
            var queue = missing[...]
            func startNext() throws {
                guard let partNumber = queue.popFirst() else { return }
                try Task.checkCancellation()
                group.addTask {
                    try await self.uploadPart(s3, r, plan: plan, partNumber: partNumber, uploadID: activeID, plain: plain)
                }
            }
            for _ in 0..<min(settings.concurrency, missing.count) { try startNext() }
            while let part = try await group.next() {
                done[part.partNumber] = part
                bytesDone += part.size
                try await saveResume(
                    S3ResumeState(uploadID: activeID, parts: done.mapValues(\.eTag), withoutChecksums: plain).encoded())
                progress(TransferProgress(bytesDone: bytesDone, bytesTotal: r.byteCount))
                try startNext()
            }
        }

        try await complete(s3, r, plan: plan, uploadID: activeID, plain: plain, parts: done, saveResume: saveResume)
        progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
    }

    private func uploadPart(
        _ s3: S3, _ r: UploadRequest, plan: S3PartPlan, partNumber: Int, uploadID: String, plain: Bool
    ) async throws -> S3ListedPart {
        let range = plan.range(of: partNumber)
        let buffer = try Self.read(r.localFile, range: range)
        let (output, checksum) = try await sending(plain: plain) { checksums in
            let checksum = checksums ? CRC64NVME.base64(Self.crc64(buffer)) : nil
            return (
                try await s3.uploadPart(.init(
                    body: .init(buffer: buffer),
                    bucket: self.settings.bucket,
                    checksumAlgorithm: checksums ? .crc64nvme : nil,
                    checksumCRC64NVME: checksum,
                    contentLength: Int64(range.count),
                    key: r.key,
                    partNumber: partNumber,
                    uploadId: uploadID)),
                checksum
            )
        }
        guard let eTag = output.eTag, !eTag.isEmpty else {
            throw DestinationError.unreachable("S3 returned no ETag for part \(partNumber).")
        }
        return S3ListedPart(
            partNumber: partNumber, eTag: eTag, size: Int64(range.count),
            checksumCRC64NVME: output.checksumCRC64NVME ?? checksum)
    }

    enum Reconciliation: Equatable {
        case usable([Int: S3ListedPart])
        case alreadyComplete
        case gone
    }

    /// Asks the server which parts of a saved upload exist. `ListParts` is the truth.
    private func reconcile(_ s3: S3, _ r: UploadRequest, plan: S3PartPlan, state: S3ResumeState) async throws -> Reconciliation {
        let uploadID = state.uploadID
        if state.restartRequired {
            // S3 refused to complete this upload id: it cannot be used again.
            return try await abandon(s3, r, uploadID: uploadID)
        }
        let comparesChecksums = sendsChecksums && !state.withoutChecksums
        var listed: [S3ListedPart] = []
        var marker: String?
        do {
            repeat {
                let page = try await s3.listParts(.init(
                    bucket: settings.bucket, key: r.key, maxParts: 1000, partNumberMarker: marker, uploadId: uploadID))
                if comparesChecksums, let algorithm = page.checksumAlgorithm, algorithm != .crc64nvme {
                    return try await abandon(s3, r, uploadID: uploadID)
                }
                if comparesChecksums, let type = page.checksumType, type != .fullObject {
                    return try await abandon(s3, r, uploadID: uploadID)
                }
                for part in page.parts ?? [] {
                    guard let number = part.partNumber, let eTag = part.eTag, let size = part.size else { continue }
                    listed.append(S3ListedPart(
                        partNumber: number, eTag: eTag, size: size, checksumCRC64NVME: part.checksumCRC64NVME))
                }
                marker = page.isTruncated == true ? page.nextPartNumberMarker : nil
            } while marker != nil
        } catch let error as S3ErrorType where error == .noSuchUpload {
            // Completed (reply lost) or aborted/expired. Only HeadObject can tell. Without a checksum, `verify` reads
            // the object back.
            let state = try await headState(s3, r)
            return state == .matches || state == .noChecksum ? .alreadyComplete : .gone
        }
        return .usable(plan.usableParts(listed))
    }

    /// Aborts an upload id that came in through resume state and that S3 reported as unusable: another checksum
    /// setting in `ListParts`, or a definite refusal of `CompleteMultipartUpload` in an earlier attempt.
    private func abandon(_ s3: S3, _ r: UploadRequest, uploadID: String) async throws -> Reconciliation {
        _ = try? await s3.abortMultipartUpload(.init(bucket: settings.bucket, key: r.key, uploadId: uploadID))
        return .gone
    }

    private func complete(
        _ s3: S3, _ r: UploadRequest, plan: S3PartPlan, uploadID: String, plain: Bool, parts: [Int: S3ListedPart],
        saveResume: @escaping @Sendable (Data) async throws -> Void
    ) async throws {
        let ordered = (1...plan.count).compactMap { parts[$0] }
        guard ordered.count == plan.count else {
            throw DestinationError.unreachable("Parts are missing before CompleteMultipartUpload.")
        }
        // Part checksums go in only when every part has one; FULL_OBJECT does not require them.
        let withChecksums = ordered.allSatisfy { $0.checksumCRC64NVME != nil }
        func request(_ checksums: Bool) -> S3.CompleteMultipartUploadRequest {
            .init(
                bucket: settings.bucket,
                checksumCRC64NVME: checksums ? CRC64NVME.base64(r.crc64) : nil,
                checksumType: checksums ? .fullObject : nil,
                key: r.key,
                multipartUpload: .init(parts: ordered.map {
                    .init(
                        checksumCRC64NVME: checksums && withChecksums ? $0.checksumCRC64NVME : nil, eTag: $0.eTag,
                        partNumber: $0.partNumber)
                }),
                uploadId: uploadID)
        }

        var attempt = 0
        while true {
            do {
                _ = try await sending(plain: plain) { try await s3.completeMultipartUpload(request($0)) }
            } catch {
                if let aws = error as? AWSErrorType, aws.errorCode != "NoSuchUpload",
                   case .definite(let mapped) = S3Failure.classify(aws) {
                    // A definite answer from S3 (for example a checksum mismatch or an invalid part): the same
                    // Complete fails again. Unless the credentials are the problem, make the next attempt start
                    // a new multipart upload; it aborts this upload id, which it gets back through resume state.
                    if mapped != .authenticationFailed {
                        try await saveResume(S3ResumeState(
                            uploadID: uploadID, parts: parts.mapValues(\.eTag), restartRequired: true).encoded())
                    }
                    throw mapped
                }
                // The reply may have been lost after the object was made. Look before retrying.
                switch try await headState(s3, r) {
                case .matches, .noChecksum:
                    return
                case .differs:
                    throw DestinationError.remoteFileChanged
                case .missing:
                    if (error as? AWSErrorType)?.errorCode == "NoSuchUpload" {
                        // Aborted or expired: the next attempt starts a new upload after ListParts says so.
                        throw DestinationError.unreachable("The multipart upload no longer exists.")
                    }
                }
                attempt += 1
                guard attempt < 3 else { throw error }
                try await Task.sleep(for: .seconds(RetryPolicy.delay(attempt: 0) * Double(attempt)))
                continue
            }
            // S3 can answer 200 with an error document, which Soto decodes as an empty output. Confirm the object.
            switch try await headState(s3, r) {
            case .matches, .noChecksum: return
            case .differs: throw DestinationError.verificationMismatch
            case .missing: throw DestinationError.unreachable("CompleteMultipartUpload did not create the object.")
            }
        }
    }

    // MARK: - HeadObject

    enum HeadState: Equatable {
        case missing
        case matches
        case differs
        /// The size is right and the server gave no CRC64NVME: only the bytes can tell.
        case noChecksum
    }

    /// `HeadObject` with the checksum, where the server can say it. The answer to a refused question has no body, so an
    /// answer without the checksum is the only sign that the question was the trouble.
    private func head(_ s3: S3, key: String) async throws -> S3.HeadObjectOutput {
        func plain() async throws -> S3.HeadObjectOutput {
            try await s3.headObject(.init(bucket: settings.bucket, key: key))
        }
        let now = now()
        let asks = server.withLock { server in
            guard server.takesChecksums, let last = server.refusedHeads?.last, isReadableAtOnce else { return server.takesChecksums }
            return abs(now.timeIntervalSince(last)) >= Self.askAgainAfter
        }
        guard asks else { return try await plain() }
        do {
            let head = try await s3.headObject(.init(bucket: settings.bucket, checksumMode: .enabled, key: key))
            server.withLock { $0.refusedHeads = nil }
            return head
        } catch where [400, 501].contains(S3Failure.answer(error)?.status) {
            let isUnknown = S3Failure.answer(error)?.status == 501
            let answer: Result<S3.HeadObjectOutput, any Error>
            do {
                answer = .success(try await plain())
            } catch let error as AWSErrorType where Self.isNotFound(error) {
                answer = .failure(error)
            }
            // "It is there" and "it is not there" are both answers to the question without the checksum.
            if isUnknown { server.withLock { $0.refusedHeads = ($0.refusedHeads?.since ?? now, now) } }
            return try answer.get()
        }
    }

    private enum Presence {
        case there, gone
        /// A delete marker is over the versions of the object.
        case hidden
    }

    private func presence(_ s3: S3, key: String) async throws -> Presence {
        do {
            return try await s3.headObject(.init(bucket: settings.bucket, key: key)).deleteMarker == true ? .hidden : .there
        } catch let error as AWSErrorType where Self.isNotFound(error) {
            return error.context?.headers.first(name: "x-amz-delete-marker")?.lowercased() == "true" ? .hidden : .gone
        }
    }

    private func isThere(_ s3: S3, key: String) async throws -> Bool { try await presence(s3, key: key) == .there }

    /// Compares the stored object with `r` using `HeadObject` with checksum mode on.
    private func headState(_ s3: S3, _ r: UploadRequest) async throws -> HeadState {
        let head: S3.HeadObjectOutput
        do {
            head = try await self.head(s3, key: r.key)
        } catch let error as AWSErrorType where Self.isNotFound(error) {
            return .missing
        }
        guard head.deleteMarker != true else { return .missing }
        guard head.contentLength == r.byteCount else { return .differs }
        guard let checksum = head.checksumCRC64NVME else {
            guard isReadableAtOnce else {
                // One refused question is no proof: only a server that refuses it again some minutes later means it.
                let canPass = server.withLock { server in
                    server.takesChecksums
                        && server.refusedHeads.map { $0.last.timeIntervalSince($0.since) < Self.askAgainAfter } ?? false
                }
                throw canPass ? DestinationError.unreachable(Self.noChecksumYetMessage)
                    : .misconfigured(Self.unreadableArchiveMessage)
            }
            return .noChecksum
        }
        return checksum == CRC64NVME.base64(r.crc64) ? .matches : .differs
    }

    private var isReadableAtOnce: Bool { S3Settings.isReadableAtOnce(storageClass: settings.storageClass) }

    /// How long a refused question for a checksum is not asked again.
    static let askAgainAfter: TimeInterval = 600
    static let noChecksumYetMessage = "The server did not give the checksum of a file. Album asks again."
    static let unreadableArchiveMessage =
        "This server gives no checksums, and files in this storage class cannot be read at once. Choose another storage class."

    /// `headState`, and the bytes themselves where the server gives no checksum.
    private func storedState(
        _ s3: S3, _ r: UploadRequest, progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> HeadState {
        let state = try await headState(s3, r)
        guard state == .noChecksum else { return state }
        // Hashed as it comes in, never written to this Mac.
        let object = try await s3.getObject(.init(bucket: settings.bucket, key: r.key))
        var hash = OrderedHash()
        for try await buffer in object.body {
            try Task.checkCancellation()
            hash.add(Data(buffer.readableBytesView), at: hash.hashed)
            progress(TransferProgress(bytesDone: hash.hashed, bytesTotal: r.byteCount))
        }
        // The size was right a moment ago, so this is a connection that ended early and no different object.
        guard hash.hashed == r.byteCount else {
            throw DestinationError.unreachable("The object ended after \(hash.hashed) of \(r.byteCount) bytes.")
        }
        return hash.hex() == r.sha256Hex.lowercased() ? .matches : .differs
    }

    static func isNotFound(_ error: AWSErrorType) -> Bool {
        error.context?.responseCode == .notFound || error.errorCode == "NotFound" || error.errorCode == "NoSuchKey"
    }

    // MARK: - Client

    private func withS3<T: Sendable>(_ body: @Sendable (S3) async throws -> T) async throws -> T {
        let credentials = CredentialProviderFactory.static(
            accessKeyId: settings.accessKeyID, secretAccessKey: secretAccessKey)
        let client = if let httpClient {
            AWSClient(
                credentialProvider: credentials, retryPolicy: .noRetry, middleware: DropObjectLockDateHeader(),
                httpClient: httpClient)
        } else {
            AWSClient(credentialProvider: credentials, retryPolicy: .jitter(), middleware: DropObjectLockDateHeader())
        }
        let s3 = S3(
            client: client, region: .init(rawValue: settings.region), endpoint: settings.endpoint,
            timeout: .minutes(15))
        do {
            let result = try await body(s3)
            try await client.shutdown()
            return result
        } catch {
            try? await client.shutdown()
            throw Self.map(error)
        }
    }

    static func map(_ error: Error) -> Error {
        switch error {
        case is DestinationError, is CancellationError:
            return error
        case let error as AWSErrorType:
            return S3Failure.classify(error).error
        case let error as AWSRawError where error.context.responseCode == .notImplemented:
            return S3Failure.classify(code: "NotImplemented", status: 501, message: error.rawBody).error
        default:
            return DestinationError.unreachable(String(describing: error))
        }
    }

    // MARK: - Local file

    static func size(of url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func read(_ url: URL, range: Range<Int64>) throws -> ByteBuffer {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        let count = range.count
        var buffer = ByteBufferAllocator().buffer(capacity: count)
        let read = try buffer.writeWithUnsafeMutableBytes(minimumWritableBytes: count) { raw -> Int in
            var total = 0
            while total < count {
                let n = pread(fd, raw.baseAddress! + total, count - total, off_t(range.lowerBound) + off_t(total))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 { break }
                total += n
            }
            return total
        }
        guard read == count else {
            throw DestinationError.misconfigured("\(url.lastPathComponent) ended early.")
        }
        return buffer
    }

    static func crc64(_ buffer: ByteBuffer) -> UInt64 {
        buffer.withUnsafeReadableBytes { CRC64NVME.update(0, $0) }
    }
}

/// How an S3 error answer is handled.
enum S3Failure: Equatable {
    /// S3 answered, and the same request will fail again.
    case definite(DestinationError)
    /// Network trouble, throttling or a server error: the same request can succeed later.
    case transient(DestinationError)

    var error: DestinationError {
        switch self {
        case .definite(let error), .transient(let error): return error
        }
    }

    /// True when the server says that it does not know the checksum headers. A checksum that does not match is never that.
    static func refusesChecksums(_ error: any Error) -> Bool {
        answer(error).map { refusesChecksums(code: $0.code, status: $0.status, message: $0.message) } ?? false
    }

    static func refusesChecksums(code: String, status: Int?, message: String?) -> Bool {
        guard !["BadDigest", "InvalidDigest", "XAmzContentChecksumMismatch"].contains(code) else { return false }
        let text = (message ?? "").lowercased()
        guard !["match", "differ", "calculated", "computed"].contains(where: text.contains) else { return false }
        if isNotImplemented(code: code, status: status, message: message) { return true }
        guard status == 400 else { return false }
        return text.contains("x-amz-checksum") || text.contains("x-amz-sdk-checksum")
            || text.contains("checksum algorithm")
    }

    /// True when the server does not know a request, or a part of it.
    static func isNotImplemented(_ error: any Error) -> Bool {
        answer(error).map { isNotImplemented(code: $0.code, status: $0.status, message: $0.message) } ?? false
    }

    static func isNotImplemented(code: String, status: Int?, message: String?) -> Bool {
        if status == 501 || status == 405 || code == "NotImplemented" || code == "MethodNotAllowed" { return true }
        let text = (message ?? "").lowercased()
        return status == 400 && ["not implemented", "not supported", "unsupported"].contains(where: text.contains)
    }

    /// What the server answered; nil for an error of the connection. An answer that is no S3 error document, or has no
    /// body, has only a status.
    static func answer(_ error: any Error) -> (code: String, status: Int?, message: String?)? {
        switch error {
        case let error as AWSErrorType:
            (error.errorCode, error.context.map { Int($0.responseCode.code) }, error.message)
        case let error as AWSRawError:
            ("", Int(error.context.responseCode.code), error.rawBody)
        default: nil
        }
    }

    static func classify(_ error: AWSErrorType) -> S3Failure {
        classify(code: error.errorCode, status: error.context.map { Int($0.responseCode.code) }, message: error.message)
    }

    static func classify(code: String, status: Int?, message: String?) -> S3Failure {
        let detail = "\(code): \(message ?? "")"
        switch code {
        case "BadDigest", "InvalidDigest", "XAmzContentChecksumMismatch":
            return .definite(.verificationMismatch)
        case "InvalidAccessKeyId", "SignatureDoesNotMatch", "AccessDenied", "InvalidToken", "ExpiredToken":
            return .definite(.authenticationFailed)
        case "NoSuchBucket", "InvalidBucketName", "InvalidStorageClass":
            return .definite(.misconfigured(detail))
        case "InvalidObjectState":
            return .definite(.misconfigured("This file is in an archive. Restore it at the provider before you open it."))
        case "NotImplemented":
            return .definite(.misconfigured(notImplemented(detail)))
        case "NoSuchUpload":
            return .transient(.unreachable("The multipart upload no longer exists."))
        case "RequestTimeout", "SlowDown", "Throttling", "ThrottlingException", "RequestTimeTooSkewed",
             "InternalError", "ServiceUnavailable":
            return .transient(.unreachable(detail))
        default:
            break
        }
        guard let status else { return .transient(.unreachable(detail)) }
        switch status {
        case 501:
            // It answers the same every time.
            return .definite(.misconfigured(notImplemented(detail)))
        case 401, 403:
            return .definite(.authenticationFailed)
        case 408, 429:
            return .transient(.unreachable(detail))
        case 400..<500:
            // Some S3 servers report a checksum mismatch as InvalidRequest or InvalidArgument.
            if (message ?? "").range(of: "checksum", options: .caseInsensitive) != nil {
                return .definite(.verificationMismatch)
            }
            if code == "InvalidArgument" || code == "InvalidRequest" || status == 404 {
                return .definite(.misconfigured(detail))
            }
            return .definite(.unreachable(detail))
        default:
            return .transient(.unreachable(detail))
        }
    }
}

extension S3Failure {
    private static func notImplemented(_ detail: String) -> String {
        "This provider does not support something that Album needs. (\(detail))"
    }
}

/// Soto decodes `x-amz-object-lock-retain-until-date` as an HTTP date, but S3 (AWS and OVHcloud) sends
/// it as ISO 8601 (`2026-12-23T20:25:44.839Z`). On a bucket with a default retention, every HeadObject
/// and GetObject then fails to decode. Roll does not read the header, so the middleware removes it
/// before Soto decodes the response.
struct DropObjectLockDateHeader: AWSMiddlewareProtocol {
    static let header = "x-amz-object-lock-retain-until-date"

    func handle(
        _ request: AWSHTTPRequest, context: AWSMiddlewareContext, next: AWSMiddlewareNextHandler
    ) async throws -> AWSHTTPResponse {
        var response = try await next(request, context)
        response.headers.remove(name: Self.header)
        return response
    }
}
