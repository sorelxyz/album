import Foundation
import RollCore

/// Compares a catalog with what the places hold. One set of rules for the Load of a recovery, for a place that is
/// connected later, and for the daily look at what another Mac finished:
/// - A photo is found by the name of its objects, else by the content hash in its details file. The same content is
///   never a second photo, also not when the user deleted it.
/// - An object that is there gets an `unchecked` row: it exists, and the recovery still has to check it.
/// - An `unchecked` row whose object is not in the place, or has another size there, is retired, so the photo is uploaded
///   there again.
/// - A place that did not answer changes nothing.
/// Nothing here deletes, uploads or downloads.
struct BackupMatcher: Sendable {
    let catalog: Catalog
    let listing: BackupListing
    let archives: Set<String>
    let now: Date
    /// False when this Mac has the keys but not the library: photos that it does not know stay unknown.
    var addsPhotos = true

    struct Report: Sendable, Equatable {
        /// Photos that came from their details file.
        var added = 0
        /// Originals that belong to no photo: their details file is missing or does not open, or Album gives no photo such a name.
        var unknownOriginals = 0
        /// Place → the photos of the originals and details files that were cut off or changed: their size is wrong. An editing copy is
        /// no part of the backup: Album makes it again.
        var wrongSizes: [String: [String]] = [:]
    }

    static let missingReason = "Retired: this backup place does not have the file."
    static let wrongSizeReason = "Retired: the file in this backup place has the wrong size."

    // MARK: - Names

    /// The names in the listing that the catalog does not know, with an original and a details file, newest first. Their
    /// details files say what they are.
    func unknownNames() throws -> [String] {
        let known = Set(try owners().keys)
        var found: [String: BackupListing.Photo] = [:]
        for photos in listing.places.values {
            for (name, photo) in photos where BackupListing.isPhoto(name) && !known.contains(BackupListing.id(ofName: name)) {
                found[name, default: .init()].original = found[name]?.original ?? photo.original
                found[name, default: .init()].details = found[name]?.details ?? photo.details
            }
        }
        return found.filter { $0.value.original != nil && $0.value.details != nil }.keys.sorted(by: >)
    }

    /// The random part of every object name that the catalog knows → its photo.
    private func owners(_ jobs: [UploadJob]? = nil, _ assets: [Asset]? = nil) throws -> [String: Int64] {
        var owners: [String: Int64] = [:]
        for asset in try assets ?? catalog.allAssets() { owners[asset.remoteID] = asset.id }
        for job in try jobs ?? catalog.allJobs() where job.assetID != nil { owners[Self.id(of: job)] = job.assetID }
        return owners
    }

    private static func name(of job: UploadJob) -> String { RemoteKeys.name(ofKey: job.remoteKey) }

    private static func isEditingCopy(_ key: String) -> Bool { key.hasSuffix(RemoteKeys.editingEnding) }

    private static func id(of job: UploadJob) -> String { BackupListing.id(ofName: name(of: job)) }

    // MARK: - Changes

    private struct RowKey: Hashable {
        var place: String
        var key: String
    }

    /// `seen`: every photo of the catalog is judged again (Load), and these ones were in a cloud at some time. Nil: only
    /// photos for which the listing says something new.
    func changes(details: [String: DetailsFile], seen: Set<Int64>?) throws -> (RecoveryChanges, Report) {
        let assets = try catalog.allAssets()
        let jobs = try catalog.allJobs().filter { $0.assetID != nil }
        let items = try catalog.recoveryItems()
        let owners = try owners(jobs, assets)
        let byHash = Dictionary(assets.map { ($0.contentHash, $0.id ?? -1) }, uniquingKeysWith: { first, _ in first })
        let rows = Dictionary(grouping: jobs) { $0.assetID ?? -1 }
        /// The checksums of an object at any place: the same name is the same encrypted file everywhere.
        let checksums = Dictionary(
            jobs.filter { !$0.sha256Hex.isEmpty }.map { ($0.remoteKey, $0) }, uniquingKeysWith: { first, _ in first })

        // What each photo has at each place.
        var found: [Int64: [String: [String: BackupListing.Photo]]] = [:]
        var strangers: [String: [String: BackupListing.Photo]] = [:]
        var foreign: Set<String> = []
        for (place, photos) in listing.places {
            for (name, photo) in photos {
                guard BackupListing.isPhoto(name) else {
                    if photo.original != nil { foreign.insert(name) }
                    continue
                }
                let owner = owners[BackupListing.id(ofName: name)] ?? details[name].flatMap { byHash[$0.details.contentHash] }
                if let owner {
                    found[owner, default: [:]][place, default: [:]][name] = photo
                } else {
                    strangers[name, default: [:]][place] = photo
                }
            }
        }

        var changes = RecoveryChanges()
        changes.listedPlaces = listing.places.keys.sorted()
        var report = Report(unknownOriginals: foreign.count)
        for asset in assets where asset.purgedAt == nil {
            guard let id = asset.id else { continue }
            var own = rows[id] ?? []
            match(
                asset, id: id, own: &own, found: found[id] ?? [:], checksums: checksums, details: details, into: &changes,
                report: &report)
            // Objects that are there and that nobody checked, also from a recovery without this place. The checksum of an
            // object in a cold archive can be unknown: then nobody can check it.
            let hasUnchecked = own.contains {
                $0.status == .unchecked && listing.places[$0.destinationID] != nil
                    && !(archives.contains($0.destinationID) && $0.sha256Hex.isEmpty)
            }
            let item = items[id]
            if let seen {
                changes.items.append(judge(assetID: id, rows: own, wasSeen: seen.contains(id)))
            } else if item?.state == .waiting {
                let next = judge(assetID: id, rows: own, wasSeen: item?.reason != .neverUploaded)
                if next.state != item?.state || next.reason != item?.reason || (next.needsCheck && item?.needsCheck == false) {
                    changes.items.append(next)
                }
            } else if hasUnchecked, item == nil || item?.state == .done {
                changes.items.append(RecoveryItem(assetID: id, state: .check))
            }
        }
        addStrangers(strangers, details: details, into: &changes, report: &report)
        return (changes, report)
    }

    /// Makes the rows of one photo say what the places hold.
    private func match(
        _ asset: Asset, id: Int64, own: inout [UploadJob], found: [String: [String: BackupListing.Photo]],
        checksums: [String: UploadJob], details: [String: DetailsFile], into changes: inout RecoveryChanges,
        report: inout Report
    ) {
        for place in listing.places.keys.sorted() {
            let names = found[place] ?? [:]
            func size(_ job: UploadJob) -> Int64? { names[Self.name(of: job)]?[job.role] }
            // 1. Rows of a recovery whose object is not there, or is not the one that was uploaded.
            for index in own.indices where own[index].destinationID == place && own[index].status == .unchecked
                && size(own[index]) != own[index].byteCount {
                own[index].status = .retired
                own[index].lastError = size(own[index]) == nil ? Self.missingReason : Self.wrongSizeReason
                if size(own[index]) != nil, own[index].role != .editing { report.wrongSizes[place, default: []].append(asset.originalName) }
                changes.changedJobs.append(own[index])
            }
            // 2. Objects without a row.
            let known = Set(own.filter { $0.destinationID == place }.map(\.remoteKey))
            for (name, photo) in names.sorted(by: { $0.key < $1.key }) {
                let (jobs, wrong) = Self.jobs(
                    name: name, photo: photo, place: place, assetID: id, byteSize: asset.byteSize, checksums: checksums,
                    details: details[name], now: now)
                report.wrongSizes[place, default: []] += wrong.filter { !known.contains($0) && !Self.isEditingCopy($0) }
                    .map { _ in asset.originalName }
                for job in jobs where !known.contains(job.remoteKey) {
                    own.append(job)
                    changes.newJobs.append(job)
                }
            }
            // 3. A pair that was given up once is there after all, and the photo has no other at this place.
            if !StagingStore.hasCompletePair(own, destination: place, directory: URL(fileURLWithPath: "/")) {
                let changed = Set(own.filter {
                    $0.destinationID == place && $0.role != .editing && size($0) != $0.byteCount
                }.map(Self.name))
                let complete = names.filter { $0.value.original != nil && $0.value.details != nil && !changed.contains($0.key) }
                    .keys.sorted().first
                for index in own.indices where own[index].destinationID == place && own[index].status == .retired
                    && Self.name(of: own[index]) == complete && size(own[index]) == own[index].byteCount {
                    own[index].status = .unchecked
                    own[index].lastError = nil
                    changes.changedJobs.append(own[index])
                }
            }
        }
    }

    /// The rows of the objects under one name, and the objects whose size is wrong: these get no row. `byteSize` is the size
    /// of the photo, and an encrypted file is always larger.
    private static func jobs(
        name: String, photo: BackupListing.Photo, place: String, assetID: Int64?, byteSize: Int64,
        checksums: [String: UploadJob], details: DetailsFile?, now: Date
    ) -> (jobs: [UploadJob], wrongSize: [String]) {
        var result: [UploadJob] = []
        var wrong: [String] = []
        for (role, key, size) in [
            (ObjectRole.original, name + ".age", photo.original), (.sidecar, name + ".json.age", photo.details),
            (.editing, name + RemoteKeys.editingEnding, photo.editing),
        ] {
            guard let size else { continue }
            var job = UploadJob(
                assetID: assetID, role: role, destinationID: place, remoteKey: key, localFile: "", byteCount: size,
                sha256Hex: "", crc64: 0, status: .unchecked, updatedAt: now)
            if let same = checksums[key] {
                (job.byteCount, job.sha256Hex, job.crc64) = (same.byteCount, same.sha256Hex, same.crc64)
            } else if role == .sidecar, let details {
                (job.byteCount, job.sha256Hex) = (details.byteCount, details.sha256Hex)
                job.crc64Unsigned = details.crc64
            }
            if job.byteCount != size || (role == .original && size <= byteSize) {
                wrong.append(key)
            } else {
                result.append(job)
            }
        }
        return (result, wrong)
    }

    // MARK: - What the recovery does with a photo

    private func judge(assetID: Int64, rows: [UploadJob], wasSeen: Bool) -> RecoveryItem {
        let originals = rows.filter { $0.role == .original && ($0.status == .unchecked || $0.status == .verified) }
        if originals.contains(where: { listing.places[$0.destinationID] != nil && !archives.contains($0.destinationID) }) {
            return RecoveryItem(assetID: assetID, state: .fill)
        }
        let reason: RecoveryItem.Reason
        if originals.contains(where: { listing.places[$0.destinationID] == nil }) {
            reason = .otherCopy
        } else if !originals.isEmpty {
            reason = .archived
        } else {
            reason = wasSeen ? .missing : .neverUploaded
        }
        // What a listing found for it is only a name until it was checked. And its editing copy can show it without its original.
        let needsCheck = rows.contains {
            $0.status == .unchecked && (!$0.sha256Hex.isEmpty || $0.role == .editing) && listing.places[$0.destinationID] != nil
        }
        return RecoveryItem(assetID: assetID, state: .waiting, reason: reason, needsCheck: needsCheck)
    }

    // MARK: - Photos that only the clouds know

    private func addStrangers(
        _ strangers: [String: [String: BackupListing.Photo]], details: [String: DetailsFile],
        into changes: inout RecoveryChanges, report: inout Report
    ) {
        var byHash: [String: Int] = [:]
        for (name, places) in strangers.sorted(by: { $0.key < $1.key }) {
            guard places.values.contains(where: { $0.original != nil }) else { continue }
            guard let file = details[name] else {
                report.unknownOriginals += 1
                continue
            }
            guard addsPhotos else { continue }
            var jobs: [UploadJob] = []
            for (place, photo) in places.sorted(by: { $0.key < $1.key }) {
                let (good, wrong) = Self.jobs(
                    name: name, photo: photo, place: place, assetID: nil, byteSize: file.details.byteSize, checksums: [:],
                    details: file, now: now)
                jobs += good
                report.wrongSizes[place, default: []] += wrong.filter { !Self.isEditingCopy($0) }
                    .map { _ in Asset.fileName(file.details.originalName, id: BackupListing.id(ofName: name)) }
            }
            // The same content under two names (encrypted twice) is one photo.
            if let index = byHash[file.details.contentHash] {
                changes.photos[index].jobs += jobs
                changes.photos[index].item = judge(assetID: 0, rows: changes.photos[index].jobs, wasSeen: true)
                continue
            }
            byHash[file.details.contentHash] = changes.photos.count
            changes.photos.append(RecoveredPhoto(
                asset: Self.asset(file.details, remoteID: BackupListing.id(ofName: name), now: now),
                subjects: file.details.subjects.map { ($0, 1) },
                extras: .init(collections: file.details.collections, isFavourite: file.details.isFavourite ?? false),
                jobs: jobs, item: judge(assetID: 0, rows: jobs, wasSeen: true), aiSourceRemoteID: file.details.aiSource))
            report.added += 1
        }
    }

    private static func asset(_ details: Sidecar, remoteID: String, now: Date) -> Asset {
        let settings = details.settings
        return Asset(
            contentHash: details.contentHash, originalName: Asset.fileName(details.originalName, id: remoteID), kind: details.kind,
            captureDate: details.captureDate, timeZoneOffsetSeconds: details.timeZoneOffsetSeconds,
            byteSize: details.byteSize, pixelWidth: settings.pixelWidth, pixelHeight: settings.pixelHeight,
            durationSeconds: settings.durationSeconds, cameraModel: details.camera.model, cameraSerial: details.camera.serial,
            lensModel: details.lens, focalLength: settings.focalLength, aperture: settings.aperture,
            shutterSeconds: settings.shutterSeconds, iso: settings.iso, remoteID: remoteID, importedAt: now,
            aiPrompt: details.aiPrompt)
    }
}
