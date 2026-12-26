import CoreGraphics
import Foundation
import RollCore
import RollEngine

/// Catalog data for one asset in the photo view, loaded off the main thread.
struct PhotoDetails: Sendable {
    var asset: Asset
    var subjects: [String]
    var people: [PersonSummary]
    var collections: [CollectionSummary]
    var jobs: [UploadJob]
    var personCovers: [Int64: String]
    var collectionCovers: [Int64: String]
    /// The original and its AI edits, when `asset` is one of them; else empty.
    var family: [FamilyRow.Picture] = []
    /// The photos of its group, in the order of the library. A photo with AI edits has those instead.
    var group: [FamilyRow.Picture] = []

    static func load(catalog: Catalog, assetID: Int64) throws -> PhotoDetails? {
        guard let asset = try catalog.asset(id: assetID) else { return nil }
        let names = Set(try catalog.collections(assetID: assetID))
        let collections = try catalog.collections().filter { names.contains($0.name) }
        let people = try catalog.people(assetID: assetID)
        var personCovers: [Int64: String] = [:]
        for person in people {
            if let cover = person.coverAssetID, let hash = try catalog.asset(id: cover)?.contentHash {
                personCovers[person.id] = hash
            }
        }
        var collectionCovers: [Int64: String] = [:]
        for collection in collections {
            if let cover = collection.coverAssetIDs.first, let hash = try catalog.asset(id: cover)?.contentHash {
                collectionCovers[collection.id] = hash
            }
        }
        let family = try catalog.family(of: assetID).count > 1 ? AICenter.family(of: assetID, in: catalog).pictures : []
        return PhotoDetails(
            asset: asset, subjects: try catalog.subjects(assetID: assetID), people: people,
            collections: collections, jobs: try catalog.jobs(assetID: assetID),
            personCovers: personCovers, collectionCovers: collectionCovers,
            family: family, group: family.isEmpty ? try groupPictures(of: assetID, in: catalog) : [])
    }

    private static func groupPictures(of assetID: Int64, in catalog: Catalog) throws -> [FamilyRow.Picture] {
        guard let group = try catalog.group(of: assetID) else { return [] }
        let edited = try catalog.editedAspectRatios(of: group.members)
        return try group.members.compactMap { id in
            try catalog.asset(id: id).map {
                FamilyRow.Picture(id: id, contentHash: $0.contentHash, aspect: LibraryContent.aspect($0, edited: edited))
            }
        }
    }

    /// What an AI edit was made from; nil for every other photo, and when the original is gone.
    var originalID: Int64? { asset.isAIEdit ? family.first { $0.prompt == nil }?.id : nil }

    /// No place has the file, whatever its rows say about the uploads of before.
    private func isNowhere(_ waits: WaitingPhoto.Reason?) -> Bool {
        asset.localPath == nil && (waits == .missing || waits == .neverUploaded)
    }

    /// `destinations` gives the order and the names of the backup places, nil before the first status; `waits` is why the
    /// file cannot come now.
    func drawerModel(destinations: [DestinationStatus]?, waits: WaitingPhoto.Reason? = nil) -> InfoDrawerModel {
        InfoDrawerModel(
            assetID: asset.id, kind: asset.kind, captureDate: asset.captureDate,
            offsetSeconds: asset.timeZoneOffsetSeconds, place: asset.place, fileName: asset.originalName, byteSize: asset.byteSize,
            camera: CardTexts.cameraName(asset.cameraModel), lens: asset.lensModel,
            focalLength: asset.focalLength, aperture: asset.aperture, shutterSeconds: asset.shutterSeconds, iso: asset.iso,
            durationSeconds: asset.durationSeconds,
            longEdge: [asset.pixelWidth, asset.pixelHeight].compactMap { $0 }.max(),
            people: people, subjects: subjects, collections: collections,
            personCoverHashes: personCovers, collectionCoverHashes: collectionCovers,
            backup: backupLines(destinations: destinations, waits: waits), backupPath: backupPath,
            waits: asset.localPath == nil ? waits.map { RecoveryTexts.reason($0, places: destinations?.count ?? 0) } : nil,
            isOnThisMac: asset.localPath != nil, canDownload: asset.localPath == nil && !isNowhere(waits), aiPrompt: asset.aiPrompt,
            originalID: originalID)
    }

    /// "2026 / 01 / P1000001.RW2": the folder of the remote objects, then the original name.
    /// The folder comes from the asset's own original job key when it has one (what is really on
    /// the destinations), else from the engine's rule (`RemoteLayout`: capture date in the
    /// capture's time zone). Both agree for a photo taken near midnight in another time zone.
    var backupPath: String {
        let keys = jobs
            .filter { $0.role == .original && $0.status != .retired }
            .sorted { ($0.status == .verified ? 0 : 1, $0.id ?? 0) < ($1.status == .verified ? 0 : 1, $1.id ?? 0) }
            .map(\.remoteKey)
        let folder = keys.lazy.compactMap(RemoteLayout.folder(ofRemoteKey:)).first
            ?? RemoteLayout.folder(captureDate: asset.captureDate, timeZoneOffsetSeconds: asset.timeZoneOffsetSeconds)
        return folder.replacingOccurrences(of: "/", with: " / ") + " / \(asset.originalName)"
    }

    func backupLines(destinations: [DestinationStatus]?, waits: WaitingPhoto.Reason? = nil) -> [BackupLine] {
        // What the catalog knows of a place counts only when the engine says so.
        let isEarly = destinations == nil
        let destinations = destinations ?? []
        var lines: [BackupLine] = []
        if asset.localPath != nil {
            lines.append(BackupLine(
                place: .mac, title: "On this Mac", detail: asset.localVerified ? "checked" : "checking",
                state: asset.localVerified ? .done : .pending))
        } else {
            lines.append(BackupLine(
                place: .mac, title: "Not on this Mac",
                detail: waits.map { RecoveryTexts.shortReason($0).lowercased() } ?? "opens from a backup", state: .absent))
        }
        let isNowhere = isNowhere(waits)
        // The destinations the engine reports, then any others that have jobs.
        var ids = destinations.map(\.id)
        for job in jobs where !ids.contains(job.destinationID) { ids.append(job.destinationID) }
        for id in ids {
            let place = destinations.first { $0.id == id }
            let title = place?.placeName ?? [DestinationSettings]().placeName(id)
            if isNowhere {
                lines.append(BackupLine(place: .cloud(id), title: title, detail: "no copy", state: .absent))
                continue
            }
            let destinationJobs = jobs.filter { $0.destinationID == id && ($0.role == .original || $0.role == .sidecar) }
            let verified = destinationJobs.filter { $0.status == .verified }
            let roles = Set(verified.map(\.role))
            if roles.contains(.original), roles.contains(.sidecar), isEarly || place?.isUnchecked == true {
                // A drive that the engine did not look at yet, or nobody knows.
                lines.append(BackupLine(
                    place: .cloud(id), title: title, detail: place?.missingDrive.map { "connect \($0)" } ?? "checking",
                    state: .pending))
            } else if roles.contains(.original), roles.contains(.sidecar) {
                let checked = verified.map(\.updatedAt).max() ?? asset.importedAt
                let day = checked.formatted(.dateTime.day().month(.abbreviated))
                lines.append(BackupLine(
                    place: .cloud(id), title: title, detail: "checked \(day)", state: .done))
            } else if destinationJobs.contains(where: { $0.status == .failed }) {
                lines.append(BackupLine(place: .cloud(id), title: title, detail: "trying again", state: .failed))
            } else {
                lines.append(BackupLine(
                    place: .cloud(id), title: title, detail: destinationJobs.isEmpty ? "not started" : "uploading", state: .pending))
            }
        }
        return lines
    }
}
