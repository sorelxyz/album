import Darwin
import Foundation
import RollCore
import RollCrypto
import RollSync
import Synchronization

/// The `staging/` folder: encrypted objects waiting for upload. A staging file is deleted when every job
/// that references it is `verified`.
///
/// One lock orders "reuse an existing staging file and enqueue a job for it" against "no open job
/// references this file, delete it", so a file is never deleted under a job that was just added.
final class StagingStore: Sendable {
    let directory: URL
    let catalog: Catalog
    private let lock = Mutex(())
    private let beforeEncrypt: (@Sendable (URL) -> Void)?

    init(directory: URL, catalog: Catalog, beforeEncrypt: (@Sendable (URL) -> Void)? = nil) {
        self.directory = directory
        self.catalog = catalog
        self.beforeEncrypt = beforeEncrypt
    }

    struct Staged: Sendable {
        var file: URL
        var byteCount: Int64
        var sha256Hex: String
        var crc64: UInt64
    }

    // MARK: - Assets

    /// Makes sure every destination in `destinationIDs` has a complete pair for `asset`: one remote id whose
    /// `original` and `sidecar` jobs on that destination are both verified or still open (not retired).
    ///
    /// Rules, so that a remote key never names two contents and a job always matches its file:
    /// - A destination whose pair is incomplete (no rows, or a half retired) gets a complete new pair. Rows it
    ///   already has stay as they are; a verified half stays verified.
    /// - The first ciphertext of an asset uses the canonical names `<remoteID>.age` / `.json.age`. A staging
    ///   file that exists is reused with the checksums its jobs recorded (or computed when no job references
    ///   it yet); it is never written again.
    /// - When a ciphertext must be made again (its staging file was released or lost, or any job of the asset
    ///   was retired), the pair gets a new id: `<newID>.age` / `<newID>.json.age`, with the new files' own
    ///   checksums.
    /// - The local copy is hashed in the same read that encrypts it: the staged file is kept only when the bytes
    ///   read hash to `contentHash`, and its job checksums come from that encryption (no second read).
    /// - Both jobs of a destination are written in one transaction.
    func stage(
        asset: Asset, collections: [String], subjects: [String], recipients: [AgeRecipient],
        destinationIDs: [String], now: Date
    ) throws {
        guard let assetID = asset.id, !recipients.isEmpty, !destinationIDs.isEmpty else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let jobs = try catalog.jobs(assetID: assetID).filter { $0.role != .editing }
        let needing = destinationIDs.filter { !Self.hasCompletePair(jobs, destination: $0, directory: directory) }
        guard !needing.isEmpty else { return }

        let folder = RemoteKeys.folder(for: asset.captureDate, offsetSeconds: asset.timeZoneOffsetSeconds)
        var pair = StemPair(id: asset.remoteID, folder: folder, directory: directory)
        if !pair.usable(jobs: jobs) {
            pair = StemPair(id: RemoteID.make(), folder: folder, directory: directory)
        }
        let original = try prepareOriginal(pair.originalFile, asset: asset, recipients: recipients)
        let sidecar = try prepare(pair.sidecarFile) {
            try writeSidecar(
                asset: asset, collections: collections, subjects: subjects, recipients: recipients, to: pair.sidecarFile)
        }
        var batch: [UploadJob] = []
        for destination in needing {
            batch.append(job(original, assetID: assetID, role: .original, key: pair.originalKey, destination: destination, now: now))
            batch.append(job(sidecar, assetID: assetID, role: .sidecar, key: pair.sidecarKey, destination: destination, now: now))
        }
        try enqueue(batch)
    }

    /// True when one remote id has both its `original` and `sidecar` job on `destination`, neither retired.
    static func hasCompletePair(_ jobs: [UploadJob], destination: String, directory: URL) -> Bool {
        let rows = jobs.filter {
            $0.destinationID == destination && $0.status != .retired && ($0.role == .original || $0.role == .sidecar)
        }
        let byID = Dictionary(grouping: rows) { StemPair(remoteKey: $0.remoteKey, directory: directory).id }
        return byID.values.contains { group in
            group.contains { $0.role == .original } && group.contains { $0.role == .sidecar }
        }
    }

    /// The verified original and details file of one remote id on `destination`.
    static func completePair(_ jobs: [UploadJob], destination: String) -> [UploadJob]? {
        let rows = jobs.filter {
            $0.destinationID == destination && $0.status == .verified && ($0.role == .original || $0.role == .sidecar)
        }
        return Dictionary(grouping: rows) { RemoteKeys.name(ofKey: $0.remoteKey) }.sorted { $0.key < $1.key }
            .lazy.compactMap { _, pair in
                guard let original = pair.first(where: { $0.role == .original }),
                      let sidecar = pair.first(where: { $0.role == .sidecar })
                else { return nil }
                return [original, sidecar]
            }.first
    }

    // MARK: - Editing copies

    /// Puts the editing copy of a photo on its way to the places that have none, under the name of its original. When that
    /// name was used for another file, it gets a new one: an object is never replaced.
    func stageEditingCopy(_ copy: URL, asset: Asset, recipients: [AgeRecipient], destinationIDs: [String], now: Date) throws {
        guard let assetID = asset.id, !recipients.isEmpty else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let jobs = try catalog.jobs(assetID: assetID).filter { $0.role == .editing }
        let needing = destinationIDs.filter { id in !jobs.contains { $0.destinationID == id && $0.status != .retired } }
        guard !needing.isEmpty else { return }
        let folder = RemoteKeys.folder(for: asset.captureDate, offsetSeconds: asset.timeZoneOffsetSeconds)
        func names(_ id: String) -> (key: String, file: URL) {
            (folder + "/" + id + RemoteKeys.editingEnding, directory.appendingPathComponent(PathPart.safe(id) + RemoteKeys.editingEnding))
        }
        var (key, file) = names(asset.remoteID)
        let used = jobs.filter { $0.remoteKey == key }
        if used.contains(where: { needing.contains($0.destinationID) })
            || (used.contains(where: \.isOpen) && !FileManager.default.fileExists(atPath: file.path)) {
            (key, file) = names(RemoteID.make())
        }
        let staged = try prepare(file) {
            _ = try Age.encrypt(file: copy, to: file, recipients: recipients)
            return nil
        }
        try enqueue(needing.map { job(staged, assetID: assetID, role: .editing, key: key, destination: $0, now: now) })
    }

    /// Staging names and remote keys that share one id: `<id>.age` and `<id>.json.age`.
    struct StemPair {
        var id: String
        var originalKey: String
        var sidecarKey: String
        var originalFile: URL
        var sidecarFile: URL

        init(id: String, folder: String, directory: URL) {
            self.id = id
            originalKey = "\(folder)/\(id).age"
            sidecarKey = "\(folder)/\(id).json.age"
            let name = PathPart.safe(id)
            originalFile = directory.appendingPathComponent("\(name).age")
            sidecarFile = directory.appendingPathComponent("\(name).json.age")
        }

        init(remoteKey: String, directory: URL) {
            let stem = RemoteKeys.name(ofKey: remoteKey)
            let id = (stem as NSString).lastPathComponent
            self.init(id: id, folder: (stem as NSString).deletingLastPathComponent, directory: directory)
        }

        /// True when each file exists (reuse) or was never made (no job, retired ones included, uses its
        /// key). After any job of the asset was retired, never: the asset is staged again under a new id.
        func usable(jobs: [UploadJob]) -> Bool {
            guard !jobs.contains(where: { $0.status == .retired }) else { return false }
            return [(originalFile, originalKey), (sidecarFile, sidecarKey)].allSatisfy { file, key in
                FileManager.default.fileExists(atPath: file.path) || !jobs.contains { $0.remoteKey == key }
            }
        }
    }

    private func prepareOriginal(_ file: URL, asset: Asset, recipients: [AgeRecipient]) throws -> Staged {
        try prepare(file) {
            guard let local = asset.localPath else { throw EngineError.originalMissing(asset.originalName) }
            let url = URL(fileURLWithPath: local)
            guard FileManager.default.fileExists(atPath: url.path) else { throw EngineError.originalMissing(asset.originalName) }
            beforeEncrypt?(url)
            // The ciphertext must hold the bytes that were verified at import: they are hashed as they are
            // encrypted, and a mismatch leaves no staged file.
            var crc: UInt64 = 0
            let result: EncryptResult
            do {
                result = try Age.encrypt(
                    file: url, to: file, recipients: recipients,
                    expecting: ExpectedPlaintext(sha256Hex: asset.contentHash, byteCount: asset.byteSize)
                ) { bytes in crc = CRC64NVME.update(crc, bytes) }
            } catch AgeError.plaintextMismatch {
                throw EngineError.localCopyChanged(asset.originalName)
            }
            return Staged(file: file, byteCount: result.byteCount, sha256Hex: result.sha256Hex, crc64: crc)
        }
    }

    private func writeSidecar(
        asset: Asset, collections: [String], subjects: [String], recipients: [AgeRecipient], to file: URL
    ) throws -> Staged {
        let aiSource = try asset.aiSourceID.flatMap { try catalog.asset(id: $0)?.remoteID }
        let json = try Sidecar(asset: asset, collections: collections, subjects: subjects, aiSource: aiSource).encoded()
        let encrypted = try Age.encrypt(json, recipients: recipients)
        try Self.writeAtomically(encrypted, to: file)
        var hasher = SHA256Hasher()
        hasher.update(encrypted)
        return Staged(
            file: file, byteCount: Int64(encrypted.count), sha256Hex: hasher.hex(), crc64: CRC64NVME.checksum(encrypted))
    }

    private func job(
        _ staged: Staged, assetID: Int64?, role: ObjectRole, key: String, destination: String, now: Date
    ) -> UploadJob {
        var job = UploadJob(
            assetID: assetID, role: role, destinationID: destination, remoteKey: key,
            localFile: staged.file.path, byteCount: staged.byteCount, sha256Hex: staged.sha256Hex,
            crc64: 0, updatedAt: now)
        job.crc64Unsigned = staged.crc64
        return job
    }

    // MARK: - Objects without an asset

    /// Enqueues `file` (already complete on disk) under `key` on every destination. The note of a catalog copy is saved with its
    /// uploads, in one step.
    func enqueueObject(
        file: URL, role: ObjectRole, key: String, destinationIDs: [String], now: Date, catalogCopy: CatalogCopyNote? = nil
    ) throws {
        let staged = try prepare(file) { () -> Staged? in throw EngineError.stagingFileMissing(file.lastPathComponent) }
        try enqueue(destinationIDs.map { job(staged, assetID: nil, role: role, key: key, destination: $0, now: now) }, catalogCopy: catalogCopy)
    }

    // MARK: - Shared steps

    /// Creates the file with `create` when it is missing, then returns its size, SHA-256 and CRC-64.
    /// A file that existed before this call reuses the checksums its jobs recorded (all jobs of one file
    /// share them). A file made now gets the checksums `create` computed while it wrote the bytes, or, when it
    /// returns nil, checksums read from the file.
    private func prepare(_ file: URL, create: () throws -> Staged?) throws -> Staged {
        let existed = FileManager.default.fileExists(atPath: file.path)
        if !existed {
            do {
                if let made = try create() { return made }
            } catch {
                try? FileManager.default.removeItem(at: file)
                throw error
            }
        } else if let job = try catalog.jobs(localFile: file.path).first {
            return Staged(file: file, byteCount: job.byteCount, sha256Hex: job.sha256Hex, crc64: job.crc64Unsigned)
        }
        let (sha, count) = try Self.sha256(of: file)
        return Staged(file: file, byteCount: count, sha256Hex: sha, crc64: try CRC64NVME.checksum(file: file))
    }

    /// Writes the jobs in one transaction, under the staging lock (so the files cannot be released meanwhile).
    private func enqueue(_ jobs: [UploadJob], catalogCopy: CatalogCopyNote? = nil) throws {
        guard !jobs.isEmpty else { return }
        try lock.withLock { _ in
            for path in Set(jobs.map(\.localFile)) where !FileManager.default.fileExists(atPath: path) {
                throw EngineError.stagingFileMissing((path as NSString).lastPathComponent)
            }
            try catalog.enqueueAll(jobs, catalogCopy: catalogCopy)
        }
    }

    /// Deletes `file` when it is inside the staging folder and no open job references it.
    func releaseIfDone(_ path: String) {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        guard file.deletingLastPathComponent().path == directory.standardizedFileURL.path else { return }
        lock.withLock { _ in
            guard (try? catalog.openJobCount(localFile: path)) == 0 else { return }
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Deletes stale `.partial` files, then staging files that no open job references.
    func sweep() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names {
            let path = directory.appendingPathComponent(name).path
            // Only the engine writes here: `<name>.partial` from `writeAtomically`, Age or a snapshot copy.
            if name.hasSuffix(".partial") {
                try? FileManager.default.removeItem(atPath: path)
            } else {
                releaseIfDone(path)
            }
        }
    }

    // MARK: - Files

    /// Writes `.partial`, `F_FULLFSYNC`, renames without replacing (unless `replacing` is set), then syncs the folder.
    static func writeAtomically(_ data: Data, to url: URL, replacing: Bool = false) throws {
        let partial = url.path + ".partial"
        let fd = open(partial, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    offset += n
                }
            }
            if fcntl(fd, F_FULLFSYNC) != 0 && fsync(fd) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            close(fd)
        } catch {
            close(fd)
            unlink(partial)
            throw error
        }
        if renamex_np(partial, url.path, replacing ? 0 : UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            unlink(partial)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let dir = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
        if dir >= 0 {
            _ = fsync(dir)
            close(dir)
        }
    }

    static func sha256(of url: URL) throws -> (String, Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256Hasher()
        var count: Int64 = 0
        while let block = try handle.read(upToCount: 4 << 20), !block.isEmpty {
            hasher.update(block)
            count += Int64(block.count)
        }
        return (hasher.hex(), count)
    }
}

import CryptoKit

struct SHA256Hasher {
    private var hasher = SHA256()
    mutating func update(_ data: Data) { hasher.update(data: data) }
    mutating func update(_ bytes: UnsafeRawBufferPointer) { hasher.update(bufferPointer: bytes) }
    func hex() -> String { hasher.finalize().map { String(format: "%02x", $0) }.joined() }
}

/// Reads a file with `F_NOCACHE` and returns its SHA-256 and size, so the bytes come from the device.
func sha256Uncached(of url: URL) throws -> (String, Int64) {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    _ = fcntl(fd, F_NOCACHE, 1)
    let size = 8 << 20
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: Int(getpagesize()))
    defer { buffer.deallocate() }
    var hasher = SHA256Hasher()
    var total: Int64 = 0
    while true {
        let n = read(fd, buffer.baseAddress!, size)
        if n < 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if n == 0 { break }
        hasher.update(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
        total += Int64(n)
    }
    return (hasher.hex(), total)
}
