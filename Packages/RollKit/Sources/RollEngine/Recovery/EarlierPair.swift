import Foundation
// See `CatalogQueries.swift`: writes that must be one transaction.
import GRDB
import RollCore
import RollSync

/// A photo whose pair is missing at one place gets a new pair there, under a new name (`StagingStore.stage`). The first pair can
/// arrive before that one goes out: the Mac that imported the photo was still uploading. So the place is asked once more right
/// before an object of the new pair is uploaded, and no photo is stored there twice.
///
/// A pair is an original and its details file. An editing copy belongs to none: it has the name of the photo, not of a pair. It does
/// not make a photo count as there, and it stays as it is when a pair is retired.
enum EarlierPair {
    /// The longest wait for one answer. The question holds a lane of the uploads, and some places have only one.
    static let patience: Duration = .seconds(15)

    /// True when the place has a complete pair that another place has too, as this library recorded it: it counts now, and the
    /// new pair of `job` is retired. False changes nothing, also when the place does not answer: then the upload finds out.
    /// `readsFiles`: the place reads a whole file before it answers.
    static func take(
        insteadOf job: UploadJob, catalog: Catalog, destination: any Destination, timings: WatchdogTimings, readsFiles: Bool = true,
        now: Date
    ) async -> Bool {
        guard isHalf(job), let pairs = try? catalog.pairsElsewhere(than: job), !pairs.isEmpty
        else { return false }
        /// Nil: no answer. Then nothing more is asked.
        func isThere(_ row: UploadJob) async -> Bool? {
            let request = UploadRequest(
                localFile: URL(fileURLWithPath: job.localFile), key: row.remoteKey, byteCount: row.byteCount,
                sha256Hex: row.sha256Hex, crc64: row.crc64Unsigned)
            let limit = limit(timings, bytes: row.byteCount, readsFiles: readsFiles)
            return try? await Watchdog.value(timings, progressBased: false, limit: limit) { _ in try await destination.verify(request) }
        }
        // An upload that was cut off can have arrived: then the new pair is finished.
        if job.attempts > 0, await isThere(job) != false { return false }
        for pair in pairs {
            guard let hasOriginal = await isThere(pair.original) else { return false }
            guard hasOriginal else { continue }
            guard let hasDetails = await isThere(pair.sidecar) else { return false }
            guard hasDetails else { continue }
            return (try? catalog.take(pair, insteadOf: job, now: now)) == true
        }
        return false
    }

    static func limit(_ timings: WatchdogTimings, bytes: Int64, readsFiles: Bool) -> Duration {
        min(timings.overall(), patience) + (readsFiles ? WatchdogTimings.checksum(ofBytes: bytes) : .zero)
    }

    /// The object name without its ending: the two objects of a pair share it.
    static func name(_ job: UploadJob) -> String { RemoteKeys.name(ofKey: job.remoteKey) }

    static func isHalf(_ job: UploadJob) -> Bool { job.role == .original || job.role == .sidecar }
}

extension Catalog {
    /// The pairs of the same photo at other places, under other names than `job`. Only objects whose checksum is known.
    func pairsElsewhere(than job: UploadJob) throws -> [(original: UploadJob, sidecar: UploadJob)] {
        guard let assetID = job.assetID else { return [] }
        let rows = try jobs(assetID: assetID).filter {
            $0.destinationID != job.destinationID && ($0.status == .verified || $0.status == .unchecked) && !$0.sha256Hex.isEmpty
                && EarlierPair.isHalf($0) && EarlierPair.name($0) != EarlierPair.name(job)
        }
        return Dictionary(grouping: rows, by: EarlierPair.name).sorted { $0.key < $1.key }.compactMap { _, rows in
            guard let original = rows.first(where: { $0.role == .original }), let sidecar = rows.first(where: { $0.role == .sidecar })
            else { return nil }
            return (original, sidecar)
        }
    }

    /// Retires the pair of `job` at its place and records `pair` as verified there. False when an upload of that pair runs or
    /// ran: then it is finished.
    func take(_ pair: (original: UploadJob, sidecar: UploadJob), insteadOf job: UploadJob, now: Date) throws -> Bool {
        try database.write { db in
            let rows = try UploadJob
                .filter(Column("assetID") == job.assetID && Column("destinationID") == job.destinationID).fetchAll(db)
            let new = rows.filter { EarlierPair.isHalf($0) && EarlierPair.name($0) == EarlierPair.name(job) && $0.status != .retired }
            guard !new.isEmpty, new.allSatisfy({ ($0.status == .pending || $0.status == .failed) && $0.resumeState == nil })
            else { return false }
            for var row in new {
                (row.status, row.nextAttemptAt, row.updatedAt) = (.retired, nil, now)
                row.lastError = "Retired: the first copy of this photo arrived here."
                try row.update(db)
            }
            for object in [pair.original, pair.sidecar] {
                var row = rows.first { $0.remoteKey == object.remoteKey } ?? object
                if row.destinationID != job.destinationID { (row.id, row.destinationID, row.localFile) = (nil, job.destinationID, "") }
                (row.byteCount, row.sha256Hex, row.crc64) = (object.byteCount, object.sha256Hex, object.crc64)
                (row.status, row.attempts, row.nextAttemptAt, row.lastError) = (.verified, 0, nil, nil)
                (row.resumeState, row.updatedAt) = (nil, now)
                try row.save(db)
            }
            return true
        }
    }
}
