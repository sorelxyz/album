import CryptoKit
import Foundation
import NIOCore
import os
import SotoS3
import Synchronization

/// One file of a shared album on its way to the public storage.
public struct ShareUpload: Sendable {
    public enum Body: Sendable {
        case data(Data)
        case file(URL)
    }

    public var key: String
    public var body: Body
    public var contentType: String
    public var cacheControl: String

    public init(key: String, body: Body, contentType: String, cacheControl: String) {
        self.key = key
        self.body = body
        self.contentType = contentType
        self.cacheControl = cacheControl
    }
}

/// Something that is stored: an object, an old version of one, or an upload that never ended.
public struct ShareStoredItem: Sendable, Hashable {
    public var key: String
    public var versionID: String?
    public var uploadID: String?
    /// A newer version, or a delete, hides it from a visitor who has only its name.
    public var isOld: Bool

    public init(key: String, versionID: String? = nil, uploadID: String? = nil, isOld: Bool = false) {
        self.key = key
        self.versionID = versionID
        self.uploadID = uploadID
        self.isOld = isOld
    }
}

/// The storage that shared albums are read from, without any key. It never holds a backup: `Destination` is for those,
/// and its rules (no object is replaced, a delete is an exception) do not hold here.
public protocol ShareStore: Sendable {
    /// Stores a file that everybody can read by its exact name. An object with the same name is replaced.
    func put(_ upload: ShareUpload) async throws

    /// Everything stored under the prefix, also what no visitor can see: old versions and unfinished uploads. An empty
    /// answer means that nothing is left.
    func list(prefix: String) async throws -> [ShareStoredItem]

    /// Deletes these items. What is not there any more counts as deleted.
    func delete(_ items: [ShareStoredItem]) async throws

    /// Whether there is an object that does not begin with `prefix`, for a look at a bucket of any size.
    func hasObjects(outside prefix: String) async throws -> Bool
}

public struct ShareStoreSettings: Sendable, Hashable {
    public var endpoint: String
    public var region: String
    public var bucket: String
    public var accessKeyID: String

    public init(endpoint: String, region: String, bucket: String, accessKeyID: String) {
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.accessKeyID = accessKeyID
    }
}

/// A `ShareStore` in an S3 bucket.
///
/// Every object is stored with the ACL `public-read`; the bucket itself stays private, so nobody can list it. A provider
/// without object ACLs refuses the header: then the object goes in without it, and the bucket has to be public in the
/// provider's own way ("Test sharing" reads an object without a key and so finds out).
public final class S3ShareStore: ShareStore {
    private static let log = os.Logger(subsystem: "app.roll.Roll", category: "share-store")
    /// Larger files go up in parts of this size, so that little of a video is in memory.
    static let standardPartSize = 16 << 20

    private let settings: ShareStoreSettings
    private let secretAccessKey: String
    private let partSize: Int
    /// How long a failed upload in parts waits until the storage has deleted them. What stays is deleted later.
    private let abortLimit: Duration
    /// Test hook: answers every HTTP request instead of the network.
    private let httpClient: (any AWSHTTPClient)?
    private let sendsACL = Mutex(true)

    public convenience init(settings: ShareStoreSettings, secretAccessKey: String) {
        self.init(settings: settings, secretAccessKey: secretAccessKey, httpClient: nil)
    }

    init(
        settings: ShareStoreSettings, secretAccessKey: String, partSize: Int = S3ShareStore.standardPartSize,
        abortLimit: Duration = .seconds(5), httpClient: (any AWSHTTPClient)?
    ) {
        self.settings = settings
        self.secretAccessKey = secretAccessKey
        self.partSize = partSize
        self.abortLimit = abortLimit
        self.httpClient = httpClient
    }

    // MARK: - Put

    public func put(_ upload: ShareUpload) async throws {
        try ObjectKey.validate(upload.key)
        // A part of 16 MiB needs some minutes on a slow line.
        try await withS3(timeout: .minutes(10)) { s3 in
            switch upload.body {
            case .data(let data):
                try await self.putObject(s3, upload, ByteBuffer(bytes: data))
            case .file(let url):
                let size = try S3Destination.size(of: url)
                if size <= Int64(self.partSize) {
                    try await self.putObject(s3, upload, S3Destination.read(url, range: 0..<size))
                } else {
                    try await self.putInParts(s3, upload, file: url, size: size)
                }
            }
        }
    }

    private func putObject(_ s3: S3, _ upload: ShareUpload, _ bytes: ByteBuffer) async throws {
        try await withACL { acl in
            _ = try await s3.putObject(.init(
                acl: acl, body: .init(buffer: bytes), bucket: self.settings.bucket, cacheControl: upload.cacheControl,
                contentLength: Int64(bytes.readableBytes), contentMD5: Self.md5(bytes), contentType: upload.contentType,
                key: upload.key))
        }
    }

    private func putInParts(_ s3: S3, _ upload: ShareUpload, file: URL, size: Int64) async throws {
        let created = try await withACL { acl in
            try await s3.createMultipartUpload(.init(
                acl: acl, bucket: self.settings.bucket, cacheControl: upload.cacheControl, contentType: upload.contentType,
                key: upload.key))
        }
        guard let uploadID = created.uploadId else { throw DestinationError.unreachable("S3 returned no upload id.") }
        do {
            var parts: [S3.CompletedPart] = []
            for start in stride(from: 0, to: size, by: partSize) {
                try Task.checkCancellation()
                let number = parts.count + 1
                let bytes = try S3Destination.read(file, range: start..<min(size, start + Int64(partSize)))
                let part = try await s3.uploadPart(.init(
                    body: .init(buffer: bytes), bucket: settings.bucket, contentLength: Int64(bytes.readableBytes),
                    contentMD5: Self.md5(bytes), key: upload.key, partNumber: number, uploadId: uploadID))
                parts.append(.init(eTag: part.eTag, partNumber: number))
            }
            _ = try await s3.completeMultipartUpload(.init(
                bucket: settings.bucket, key: upload.key, multipartUpload: .init(parts: parts), uploadId: uploadID))
        } catch {
            // The parts cost storage and nobody sees them. The task may be cancelled, so this runs in its own. It has a
            // limit: the process can be about to end. `list` finds what stays.
            let bucket = settings.bucket, limit = abortLimit
            let abort = Task { _ = try? await s3.abortMultipartUpload(.init(bucket: bucket, key: upload.key, uploadId: uploadID)) }
            let timer = Task {
                try await Task.sleep(for: limit)
                abort.cancel()
            }
            await abort.value
            timer.cancel()
            throw error
        }
    }

    /// Runs `body` with the ACL, and without it when this provider has none.
    private func withACL<T: Sendable>(_ body: (S3.ObjectCannedACL?) async throws -> T) async throws -> T {
        guard sendsACL.withLock({ $0 }) else { return try await body(nil) }
        do {
            return try await body(.publicRead)
        } catch let error as AWSErrorType where Self.refusesACL(error) {
            Self.log.notice("The storage takes no object ACL: \(error.errorCode, privacy: .public)")
            sendsACL.withLock { $0 = false }
            return try await body(nil)
        }
    }

    /// Only an answer that is about ACLs. A key that may not set one (403) is a mistake that the user can correct.
    static func refusesACL(_ error: AWSErrorType) -> Bool {
        if error.errorCode == "AccessControlListNotSupported" { return true }
        let isAboutACL = (error.message ?? "").range(of: "acl", options: .caseInsensitive) != nil
        return isAboutACL && ["NotImplemented", "InvalidArgument", "InvalidRequest"].contains(error.errorCode)
    }

    private static func md5(_ bytes: ByteBuffer) -> String {
        bytes.withUnsafeReadableBytes { raw in
            var hash = Insecure.MD5()
            hash.update(bufferPointer: raw)
            return Data(hash.finalize()).base64EncodedString()
        }
    }

    // MARK: - List and delete

    /// Asks in three ways and joins the answers: the versions, the objects and the unfinished uploads.
    public func list(prefix: String) async throws -> [ShareStoredItem] {
        try await withS3(timeout: .seconds(60)) { s3 in
            var found: [ShareStoredItem] = []
            do {
                found = try await self.versions(s3, prefix: prefix)
            } catch let error as AWSErrorType where Self.isMissingFeature(error) {
                // A storage without versions has only the objects.
            }
            let known = Set(found.map(\.key))
            found += try await self.objects(s3, prefix: prefix).filter { !known.contains($0.key) }
            do {
                found += try await self.uploads(s3, prefix: prefix)
            } catch let error as AWSErrorType where Self.isMissingFeature(error) || S3Destination.isRefusal(error) {
                // Nobody can read an unfinished upload, so this is about storage space only.
                Self.log.notice("Unfinished uploads could not be listed: \(error.errorCode, privacy: .public)")
            }
            return found
        }
    }

    /// Names are in the order of their bytes: one look at the first, and one at the first after all that have the prefix.
    public func hasObjects(outside prefix: String) async throws -> Bool {
        try await withS3(timeout: .seconds(60)) { s3 in
            for start in [nil, prefix + "\u{7F}"] {
                let page = try await s3.listObjectsV2(.init(
                    bucket: self.settings.bucket, maxKeys: 1, startAfter: start))
                if let key = page.contents?.first?.key, !key.hasPrefix(prefix) { return true }
            }
            return false
        }
    }

    private func versions(_ s3: S3, prefix: String) async throws -> [ShareStoredItem] {
        var found: [ShareStoredItem] = []
        var keyMarker: String?
        var versionMarker: String?
        repeat {
            let page = try await s3.listObjectVersions(.init(
                bucket: settings.bucket, keyMarker: keyMarker, prefix: prefix, versionIdMarker: versionMarker))
            for version in page.versions ?? [] {
                guard let key = version.key else { continue }
                // "null" is the only version in a bucket that keeps none. Its name is enough for a delete, and a delete
                // with the id would need a right for versions, which not every provider can give.
                let isOld = version.isLatest == false, id = version.versionId == "null" && !isOld ? nil : version.versionId
                found.append(.init(key: key, versionID: id, isOld: isOld))
            }
            for marker in page.deleteMarkers ?? [] {
                if let key = marker.key { found.append(.init(key: key, versionID: marker.versionId, isOld: true)) }
            }
            let more = page.isTruncated == true && (page.nextKeyMarker != nil || page.nextVersionIdMarker != nil)
            keyMarker = more ? page.nextKeyMarker : nil
            versionMarker = more ? page.nextVersionIdMarker : nil
        } while keyMarker != nil || versionMarker != nil
        return found
    }

    private func objects(_ s3: S3, prefix: String) async throws -> [ShareStoredItem] {
        var found: [ShareStoredItem] = []
        var token: String?
        repeat {
            let page = try await s3.listObjectsV2(.init(
                bucket: settings.bucket, continuationToken: token, prefix: prefix))
            found += (page.contents ?? []).compactMap(\.key).map { ShareStoredItem(key: $0) }
            token = page.isTruncated == true ? page.nextContinuationToken : nil
        } while token != nil
        return found
    }

    private func uploads(_ s3: S3, prefix: String) async throws -> [ShareStoredItem] {
        var found: [ShareStoredItem] = []
        var keyMarker: String?
        var uploadMarker: String?
        repeat {
            let page = try await s3.listMultipartUploads(.init(
                bucket: settings.bucket, keyMarker: keyMarker, prefix: prefix, uploadIdMarker: uploadMarker))
            for upload in page.uploads ?? [] {
                if let key = upload.key, let id = upload.uploadId { found.append(.init(key: key, uploadID: id)) }
            }
            let more = page.isTruncated == true && (page.nextKeyMarker != nil || page.nextUploadIdMarker != nil)
            keyMarker = more ? page.nextKeyMarker : nil
            uploadMarker = more ? page.nextUploadIdMarker : nil
        } while keyMarker != nil || uploadMarker != nil
        return found
    }

    /// Four at a time. The first failure stops the call; the caller lists again and goes on.
    public func delete(_ items: [ShareStoredItem]) async throws {
        for item in items { try ObjectKey.validate(item.key) }
        guard !items.isEmpty else { return }
        try await withS3(timeout: .seconds(60)) { s3 in
            try await withThrowingTaskGroup(of: Void.self) { group in
                var rest = items[...]
                func startNext() {
                    guard let item = rest.popFirst() else { return }
                    group.addTask { try await self.delete(s3, item) }
                }
                for _ in 0..<4 { startNext() }
                while try await group.next() != nil { startNext() }
            }
        }
    }

    private func delete(_ s3: S3, _ item: ShareStoredItem) async throws {
        do {
            if let uploadID = item.uploadID {
                _ = try await s3.abortMultipartUpload(.init(bucket: settings.bucket, key: item.key, uploadId: uploadID))
            } else {
                _ = try await s3.deleteObject(.init(bucket: settings.bucket, key: item.key, versionId: item.versionID))
            }
        } catch let error as AWSErrorType {
            if S3Destination.isNotFound(error) && error.errorCode != "NoSuchBucket" || error.errorCode == "NoSuchUpload" { return }
            if S3Destination.mentionsLock(error) { throw DestinationError.locked(until: nil) }
            throw error
        }
    }

    /// The storage does not know this request. A key that may not do it is another matter: then something can be there
    /// that the list does not show.
    static func isMissingFeature(_ error: AWSErrorType) -> Bool {
        ["NotImplemented", "MethodNotAllowed"].contains(error.errorCode)
            || [405, 501].contains(error.context.map { Int($0.responseCode.code) } ?? 0)
    }

    // MARK: - Client

    private func withS3<T: Sendable>(timeout: TimeAmount, _ body: @Sendable (S3) async throws -> T) async throws -> T {
        let credentials = CredentialProviderFactory.static(
            accessKeyId: settings.accessKeyID, secretAccessKey: secretAccessKey)
        let client = if let httpClient {
            AWSClient(credentialProvider: credentials, retryPolicy: .noRetry, httpClient: httpClient)
        } else {
            AWSClient(credentialProvider: credentials, retryPolicy: .jitter())
        }
        let s3 = S3(client: client, region: .init(rawValue: settings.region), endpoint: settings.endpoint, timeout: timeout)
        do {
            let result = try await body(s3)
            try await client.shutdown()
            return result
        } catch {
            try? await client.shutdown()
            throw S3Destination.map(error)
        }
    }
}
