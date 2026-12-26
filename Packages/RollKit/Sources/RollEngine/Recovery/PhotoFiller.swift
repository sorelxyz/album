import Foundation
import Synchronization
import RollCore
import RollCrypto
import RollIngest
import RollSync

/// Which originals a recovery puts on this Mac. The one place for the numbers of this rule.
///
/// This is not the removal of an original (`Engine.removeOriginal`): Fill in only decides not to put a file into the library
/// folder that it has just downloaded, or not to download it. The conditions that this shares with a removal are the same
/// code: `Engine.backupBlock` (through `FillInRule`) and `PlaceConfirmation`.
enum FillInSpace {
    /// Below this much free space no original comes to stay: its thumbnails are made, and it waits in the backup.
    static let floor: Int64 = 20_000_000_000
    /// For the small copy of a photo (about 1 MB) whose original leaves right after it, because of the limit.
    static let floorToMakeRoom: Int64 = 10_000_000_000
    /// Room for the encrypted and the decrypted file of a photo, and for the rest of the Mac.
    static let reserve: Int64 = 2_000_000_000
    static let message =
        "This Mac has less than 20 GB of free space. Album shows your photos, and brings the other originals back when there is more room."
    static let fullMessage = "The Mac disk is full. The other photos wait, and come back when there is more room."
    static let tooLargeMessage =
        "Some photos and videos need more free space than this Mac has. Album brings them back when there is more room."

    /// What to say while photos wait for room.
    static func message(freeBytes: Int64) -> String {
        guard canDownload(byteSize: 0, freeBytes: freeBytes) else { return fullMessage }
        return freeBytes < floor ? message : tooLargeMessage
    }

    static func keepsOriginal(byteSize: Int64, freeBytes: Int64) -> Bool {
        freeBytes - byteSize >= floor && canDownload(byteSize: byteSize, freeBytes: freeBytes)
    }

    /// `limit`: what the originals on this Mac may need, nil for all of them; `used`: what they need now.
    static func keepsOriginal(byteSize: Int64, freeBytes: Int64, limit: Int64?, used: Int64) -> Bool {
        keepsOriginal(byteSize: byteSize, freeBytes: freeBytes) && (limit.map { used + byteSize <= $0 } ?? true)
    }

    static func canDownload(byteSize: Int64, freeBytes: Int64) -> Bool {
        freeBytes - neededBytes(byteSize: byteSize) >= reserve
    }

    /// The encrypted file, the decrypted one and its copy in the library are on the disk at the same time.
    static func neededBytes(byteSize: Int64) -> Int64 { 3 * byteSize }
}

/// What the space rule says about the originals of a recovery now (`Engine.fillInRule`).
struct FillInRule: Sendable {
    enum InBackup: Sendable {
        /// An original can stay in the backup alone, when both places have it and a small copy shows the photo.
        case mayStay
        case mustCome
        /// Soon: it is not certain yet that this Mac is the active one.
        case notKnownYet
    }

    /// What the originals on this Mac may need; nil for all of them.
    var limit: Int64?
    var inBackup: InBackup
}

/// The room that photos on their way will need. Several of them come at the same time, and each one asks here before it
/// takes any: together they stay within the free space and within the limit for originals. Nobody keeps a claim while it waits
/// for another one.
final class SpaceClaims: Sendable {
    struct Amount: Sendable, Equatable {
        /// The photo whose original comes to stay. Nil for a file that goes again.
        var assetID: Int64?
        /// Bytes on the disk while the photo is worked on.
        var disk: Int64
        /// Bytes that count for the limit.
        var originals: Int64 = 0
        /// Where the files of this work are until it ends. What is there already is no longer free, so it is not counted twice.
        var folder: URL?

        /// The same photo with what its work still takes from the disk, after its files so far; negative for what comes back.
        fileprivate func onDisk(whenFinished: Bool) -> Amount {
            var amount = self
            let taken = folder.map(FreeSpace.taken) ?? 0
            amount.disk = whenFinished ? -taken : max(0, disk - taken)
            return amount
        }
    }

    /// What is free on the disk, and what the originals on this Mac need.
    struct Room: Sendable {
        var free: Int64
        var used: Int64 = 0
    }

    /// The user wants this photo now, and it was still waiting for room in the background: whoever asks for it comes with a claim that
    /// does not wait. No attempt of the photo.
    struct GivesWay: Error {}

    private let claimed = Mutex<[Amount]>([])
    private let wanted = Mutex<Set<Int64>>([])

    /// Photos that the user waits for: the background leaves them alone.
    var wantedIDs: Set<Int64> { wanted.withLock { $0 } }
    func want(_ assetID: Int64) { wanted.withLock { _ = $0.insert(assetID) } }
    func doNotWant(_ assetID: Int64) { wanted.withLock { _ = $0.remove(assetID) } }

    /// True when `rule` allows it now: then `amount` is taken until `release`. False when there is no room, also not after the
    /// others are finished. It waits for them when only the files that they work with are in the way. `room` says what is left
    /// beside the claims that it gets. Looking and taking are one step.
    ///
    /// `photo` is the one that the claim is for. `isWanted`: the user waits for it. What the disk has free now is enough then, whatever
    /// the others will still need.
    func claim(
        _ amount: Amount, for photo: Int64? = nil, isWanted: Bool = false, room: @Sendable ([Amount]) -> Room,
        rule: @Sendable (Room) -> Bool
    ) async throws -> Bool {
        while true {
            if !isWanted, let photo, wantedIDs.contains(photo) { throw GivesWay() }
            let answer: Bool? = claimed.withLock { claimed in
                if rule(room(isWanted ? [] : claimed.map { $0.onDisk(whenFinished: false) })) {
                    claimed.append(amount)
                    return true
                }
                return !claimed.isEmpty && rule(room(claimed.map { $0.onDisk(whenFinished: true) })) ? nil : false
            }
            if let answer { return answer }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func release(_ amount: Amount) {
        claimed.withLock { claimed in
            if let index = claimed.firstIndex(of: amount) { claimed.remove(at: index) }
        }
    }
}

/// Fill in, for one photo at a time. First its picture: from its editing copy in a cloud when there is one, with thumbnails that
/// have its edit, else from its original. Then its original, when there is space for it, and a check of its objects in the
/// clouds. Every step can run again after a crash.
///
/// It never removes a file that was on this Mac before, and it never deletes in a cloud. An object that is missing or
/// damaged gets its row retired, so the photo is uploaded to that place again under a new name.
struct PhotoFiller: Sendable {
    let catalog: Catalog
    /// The connected places, copy 1 first.
    let reader: BackupReader
    let daily: AgeIdentity
    let libraryRoot: URL
    let thumbsRoot: URL
    /// Every configured place. An original stays in the backup only when all of them have it.
    let configured: [String]
    let copies: LocalCopies
    /// The limit for the originals, and whether an original may stay in the backup at all, as it is now.
    var rule: @Sendable () async -> FillInRule = { FillInRule(limit: nil, inBackup: .mustCome) }
    /// Whether a small copy can be made now (`Engine.mayMakeCopies`).
    var mayMakeCopies: @Sendable () async -> Bool = { false }
    /// `Engine.makeSmallCopy`: it stops when that changes.
    var makeCopy: @Sendable (Asset, URL) async throws -> LocalCopies.Made = { _, _ in .not }
    let clock: @Sendable () -> Date
    let freeBytes: @Sendable (URL) -> Int64?
    let claims: SpaceClaims
    /// The thumbnails of a photo changed.
    let thumbnailsMade: @Sendable (Asset) async -> Void
    let step: @Sendable (RecoveryStep) async throws -> Void

    /// There is no room to download the photo. `isForAll`: also not for a smaller one.
    struct DiskFull: Error, LocalizedError {
        var isForAll: Bool
        var errorDescription: String? { EngineError.notEnoughSpace.errorDescription }
    }
    /// The photo has its picture, and there is no room to keep its original. `isForAll`: also not for a smaller one.
    struct NeedsSpace: Error { var isForAll: Bool }
    /// The photo has its picture. Whether its original comes to this Mac is decided in a moment (`FillInRule.InBackup.notKnownYet`).
    struct NotKnownYet: Error {}
    struct NeedsPower: Error, CustomStringConvertible, LocalizedError {
        var description: String { "Some photos come back when this Mac is on power, not hot, and not importing." }
        var errorDescription: String? { description }
    }

    private static let badFile = "Retired: the file in this backup place is damaged or missing."

    /// Does the next step for the photo: its picture, its original, or the check of its objects. Throws when it has to be tried
    /// again. `isWanted`: the user waits for the original, so it comes now, and nothing is checked.
    func work(on assetID: Int64, isWanted: Bool = false) async throws {
        guard let item = try catalog.recoveryItem(assetID: assetID), let asset = try catalog.asset(id: assetID),
              asset.purgedAt == nil
        else { return }
        switch item.state {
        case .fill:
            try await fill(asset, item: item, isWanted: isWanted)
        case .check where !isWanted:
            try await check(asset)
            try setState(.done, of: assetID)
            try await step(.checked)
        case .waiting where item.needsCheck && !isWanted:
            // Also a photo whose original cannot come now is shown.
            _ = try await fillCopy(asset, item: item)
            // Rows of a place that did not answer the last listing wait for the next one.
            let unlisted = try catalog.placeChecks()
            try await check(asset) { (!$0.sha256Hex.isEmpty || $0.role == .editing) && !unlisted.contains($0.destinationID) }
            try setState(.waiting, reason: try reasonToWait(assetID, before: item.reason), of: assetID)
        default:
            break
        }
    }

    private func change(_ assetID: Int64, _ change: (inout RecoveryItem) -> Void) throws {
        guard var item = try catalog.recoveryItem(assetID: assetID) else { return }
        change(&item)
        try catalog.saveRecoveryItem(item)
    }

    private func setState(_ state: RecoveryItem.State, reason: RecoveryItem.Reason? = nil, of assetID: Int64) throws {
        try change(assetID) {
            $0.state = state
            $0.reason = reason
            ($0.lastError, $0.nextAttemptAt, $0.localCandidate) = (nil, nil, nil)
            ($0.needsCheck, $0.needsSpace) = (false, false)
        }
    }

    // MARK: - Room

    private var free: Int64 { freeBytes(libraryRoot) ?? .max }

    /// What the claims leave. With a `limit`, also what the originals on this Mac need when `asset` gets its turn: the newer ones
    /// come first.
    private func room(for asset: Asset? = nil, limit: Int64? = nil) -> @Sendable ([SpaceClaims.Amount]) -> SpaceClaims.Room {
        { [self] claimed in
            var used: Int64 = 0
            if let limit, let assetID = asset?.id {
                used = (try? catalog.originalBytes(before: assetID, claimed: claimed, limit: limit, now: clock())) ?? 0
            }
            return .init(free: free - claimed.reduce(0) { $0 + $1.disk }, used: used)
        }
    }

    /// Not even an empty file has room by this rule.
    private func isFull(_ rule: (Int64, Int64) -> Bool) -> Bool { !rule(0, free) }

    /// Room for a file that goes again. The caller releases it. `folder` is where the work with it is.
    private func claimDownload(_ byteSize: Int64, folder: URL?, for photo: Int64? = nil) async throws -> SpaceClaims.Amount {
        let amount = SpaceClaims.Amount(disk: FillInSpace.neededBytes(byteSize: byteSize), folder: folder)
        guard try await claims.claim(amount, for: photo, room: room(), rule: {
            FillInSpace.canDownload(byteSize: byteSize, freeBytes: $0.free)
        }) else { throw DiskFull(isForAll: isFull(FillInSpace.canDownload)) }
        return amount
    }

    // MARK: - The original

    private func fill(_ asset: Asset, item: RecoveryItem, isWanted: Bool) async throws {
        guard let assetID = asset.id else { return }
        let hasPictures = try (item.keepsThumbnails || item.hasCopy) && !needsThumbnailsOfOriginal(assetID)
        if let path = item.localCandidate, isOriginal(URL(fileURLWithPath: path), of: asset) {
            // The original was on this Mac all the time. It stays where it is.
            if !hasPictures { try await makeThumbnails(asset, from: URL(fileURLWithPath: path)) }
            try catalog.originalCameBack(assetID: assetID, contentHash: asset.contentHash, path: path)
            return try await step(.originalStored)
        }
        if let path = asset.localPath, FileManager.default.fileExists(atPath: path) {
            // An import brought it back meanwhile.
            return try catalog.originalCameBack(assetID: assetID, contentHash: asset.contentHash, path: path)
        }
        if !isWanted, try await fillCopy(asset, item: item) { return }

        // A wanted original comes as long as the disk has room at all, as in a library that is complete.
        let size = asset.byteSize
        let rule = isWanted ? FillInRule(limit: nil, inBackup: .mustCome) : await self.rule()
        let limit = rule.inBackup == .mustCome ? nil : rule.limit
        try await step(.deciding)
        let work = reader.scratch.appendingPathComponent("photo-\(UUID().uuidString)", isDirectory: true)
        var amount = SpaceClaims.Amount(
            assetID: assetID, disk: FillInSpace.neededBytes(byteSize: size), originals: size, folder: work)
        let fits = try await claims.claim(amount, for: assetID, isWanted: isWanted, room: room(for: asset, limit: limit)) {
            isWanted ? FillInSpace.canDownload(byteSize: size, freeBytes: $0.free)
                : FillInSpace.keepsOriginal(byteSize: size, freeBytes: $0.free, limit: limit, used: $0.used)
        }
        var keeps = fits
        if !fits {
            guard !isWanted else { throw DiskFull(isForAll: isFull(FillInSpace.canDownload)) }
            // When something shows the photo, nothing has to be downloaded to leave its original in the backup.
            let isShown = hasPictures || item.hasCopy
            var getsCopy = false
            if isShown {
                if rule.inBackup == .notKnownYet { throw NotKnownYet() }
                if rule.inBackup == .mayStay {
                    if await copies.check(asset) {
                        if try await isInTheBackup(asset) { return try await finishWithoutOriginal(assetID) }
                    } else if try canMakeCopy(asset) {
                        guard await mayMakeCopies() else { throw NeedsPower() }
                        getsCopy = true
                    }
                }
            }
            // Over the limit, an original that may not stay in the backup alone comes all the same: `removeOriginal` decides about
            // it later. Below the floor it waits, and only its picture is made.
            keeps = try await claims.claim(amount, for: assetID, room: room()) { FillInSpace.keepsOriginal(byteSize: size, freeBytes: $0.free) }
            if !keeps {
                guard !isShown || getsCopy else { throw NeedsSpace(isForAll: isFull(FillInSpace.keepsOriginal)) }
                amount = try await claimDownload(size, folder: work, for: assetID)
            }
        }
        defer { claims.release(amount) }

        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        guard let plain = try await download(asset, to: work) else {
            return try setState(.waiting, reason: try reasonToWait(assetID, before: nil), of: assetID)
        }
        try await step(.downloaded)
        // Before the photo counts as brought back: a stop in between must not leave a photo without a picture.
        if !hasPictures { try await makeThumbnails(asset, from: plain) }

        if !fits {
            // It is not downloaded again for a picture that is there.
            try change(assetID) { $0.keepsThumbnails = true }
            let inBackup = await self.rule().inBackup
            if inBackup != .mustCome, try await hasSmallCopy(asset, original: plain) {
                // With its small copy it does not have to be downloaded again when this is known.
                if inBackup == .notKnownYet { throw NotKnownYet() }
                if try await isInTheBackup(asset, hasRoom: true) { return try await finishWithoutOriginal(assetID) }
            }
            guard keeps else { throw NeedsSpace(isForAll: isFull(FillInSpace.keepsOriginal)) }
        }
        let folder = libraryRoot.appendingPathComponent(
            RemoteKeys.folder(for: asset.captureDate, offsetSeconds: nil), isDirectory: true)
        let copy = try VerifiedCopier.copy(from: plain, toDirectory: folder, fileName: asset.fileName, progress: { _ in })
        guard copy.sha256Hex == asset.contentHash else { throw EngineError.restoreMismatch(asset.originalName, "this Mac") }
        try catalog.originalCameBack(assetID: assetID, contentHash: asset.contentHash, path: copy.destination.path)
        try await step(.originalStored)
    }

    private func finishWithoutOriginal(_ assetID: Int64) async throws {
        try setState(.done, of: assetID)
        try await step(.checked)
    }

    private func isOriginal(_ file: URL, of asset: Asset) -> Bool {
        guard FileManager.default.fileExists(atPath: file.path), let (hash, size) = try? sha256Uncached(of: file) else { return false }
        return hash == asset.contentHash && size == asset.byteSize
    }

    /// Why no original can come: called when every place that can be read was asked.
    private func reasonToWait(_ assetID: Int64, before: RecoveryItem.Reason?) throws -> RecoveryItem.Reason {
        let left = try catalog.jobs(assetID: assetID).filter {
            $0.role == .original && ($0.status == .unchecked || $0.status == .verified)
        }
        let archives = Set(reader.places.filter(\.isArchive).map(\.id))
        if left.contains(where: { !archives.contains($0.destinationID) }) { return .otherCopy }
        guard left.isEmpty else { return .archived }
        return before == .neverUploaded ? .neverUploaded : .missing
    }

    // MARK: - Without the original

    /// The editing copy from a cloud, and thumbnails from it. False when there is nothing to do, when no cloud has a usable one,
    /// or when the edit needs the original.
    private func fillCopy(_ asset: Asset, item: RecoveryItem) async throws -> Bool {
        guard let assetID = asset.id, asset.kind == .photo, !item.hasCopy, item.attempts < 2 else { return false }
        if copies.readyURL(asset) == nil {
            let sizes = try catalog.jobs(assetID: assetID)
                .filter { $0.role == .editing && ($0.status == .verified || $0.status == .unchecked) }.map(\.byteCount)
            guard let size = sizes.max() else { return false }
            let amount = try await claimDownload(size, folder: nil, for: assetID)
            defer { claims.release(amount) }
            let download = EditingCopyDownload(catalog: catalog, reader: reader, copies: copies, daily: daily)
            guard try await download.fetch(asset) else { return false }
        }
        if try !item.keepsThumbnails || catalog.staleThumbnailAssetIDs().contains(assetID) {
            // An unreadable copy is no reason to wait: the original comes instead.
            guard (try? await makeThumbnailsFromCopy(asset)) == true else {
                try Task.checkCancellation()
                return false
            }
        }
        try catalog.noteCopyOfRecovery(assetID: assetID)
        try await step(.copyStored)
        return true
    }

    private func canMakeCopy(_ asset: Asset) throws -> Bool { try copies.isDue(asset) || copies.readyURL(asset) != nil }

    /// The small copy that stays in the place of the original; made now when there is none.
    private func hasSmallCopy(_ asset: Asset, original: URL) async throws -> Bool {
        if await copies.check(asset) { return true }
        guard try canMakeCopy(asset) else { return false }
        guard await mayMakeCopies() else { throw NeedsPower() }
        do {
            return try await makeCopy(asset, original) == .ready
        } catch is LocalCopies.DiskFull {
            throw DiskFull(isForAll: isFull(FillInSpace.canDownload))
        } catch is CancellationError where !Task.isCancelled {
            throw NeedsPower()
        }
    }

    /// Every configured place has the original and the details file now (`PlaceConfirmation`). A row that `check` has just
    /// verified is not asked for twice. Throws when a place does not answer.
    private func isInTheBackup(_ asset: Asset, hasRoom: Bool = false) async throws -> Bool {
        guard let assetID = asset.id else { return false }
        let known = try await check(asset, hasRoom: hasRoom)
        guard await rule().inBackup == .mayStay else { return false }
        let places = configured.compactMap { id in
            reader.places.first { $0.id == id }.map { PlaceConfirmation.Place(id: id, name: $0.name, destination: $0.destination) }
        }
        guard places.count == configured.count, BackupRule.bothCopiesConfigured(places.map(\.id)) else {
            throw DestinationError.unreachable("One of your backup places cannot be read now.")
        }
        let catalog = self.catalog, clock = self.clock
        let answer = await PlaceConfirmation(timings: reader.timings).confirm(
            jobs: try catalog.jobs(assetID: assetID).filter { $0.status == .verified }, places: places, known: known
        ) { job in
            try? catalog.giveUp(job, reason: Self.badFile, now: clock())
        }
        switch answer {
        case .confirmed: return true
        case .not(.notConfirmed(let place)): throw DestinationError.unreachable("\(place) does not answer now.")
        case .not: return false
        }
    }

    // MARK: - Downloads

    /// The decrypted original from the first place that has a good one. Nil when no readable place has it any more.
    private func download(_ asset: Asset, to work: URL) async throws -> URL? {
        guard let assetID = asset.id else { return nil }
        let jobs = try catalog.jobs(assetID: assetID).filter {
            $0.role == .original && ($0.status == .unchecked || $0.status == .verified)
        }
        var failure: (any Error)?
        for place in reader.places where !place.isArchive {
            for job in jobs where job.destinationID == place.id {
                do {
                    // With its ending: the pictures are made from this file, and a video without one is not recognised.
                    let ending = (asset.fileName as NSString).pathExtension
                    let plain = work.appendingPathComponent(ending.isEmpty ? "original" : "original.\(ending)", isDirectory: false)
                    if let sums = try await fetch(job, from: place, asset: asset, plain: plain, work: work) {
                        try catalog.noteChecksums(of: sums)
                        return plain
                    }
                    try catalog.giveUp(job, reason: Self.badFile, now: clock())
                } catch {
                    failure = error
                }
            }
        }
        if let failure { throw failure }
        return nil
    }

    /// Downloads one original only to look whether it is right.
    func isGood(_ job: UploadJob, at place: BackupPlace, asset: Asset) async throws -> Bool {
        let work = reader.scratch.appendingPathComponent("test-\(UUID().uuidString)", isDirectory: true)
        let amount = try await claimDownload(asset.byteSize, folder: work)
        defer { claims.release(amount) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        return try await fetch(job, from: place, asset: asset, plain: work.appendingPathComponent("original"), work: work) != nil
    }

    /// Downloads and opens one original. Returns its row with the checksums of what is stored, or nil when the place
    /// answered and the object is missing or is not this photo.
    private func fetch(_ job: UploadJob, from place: BackupPlace, asset: Asset, plain: URL, work: URL) async throws -> UploadJob? {
        let encrypted = work.appendingPathComponent("object-\(place.id).age", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: encrypted) }
        do {
            try await reader.download(job.remoteKey, from: place, to: encrypted)
        } catch {
            if try await isGone(job.remoteKey, from: place) { return nil }
            throw error
        }
        var job = job
        let (sha, size) = try StagingStore.sha256(of: encrypted)
        guard size == job.byteCount else {
            // Cut off on its way, or cut off in the cloud: the list knows.
            let stored = try await reader.list(place, prefix: job.remoteKey).first { $0.key == job.remoteKey }
            guard stored?.size == size else { throw DestinationError.unreachable("The download of \(asset.originalName) was cut off.") }
            return nil
        }
        (job.byteCount, job.sha256Hex, job.crc64Unsigned) = (size, sha, try CRC64NVME.checksum(file: encrypted))
        try? FileManager.default.removeItem(at: plain)
        do {
            try Age.decrypt(file: encrypted, to: plain, identities: [daily])
        } catch is AgeError {
            return nil
        }
        let (hash, byteSize) = try sha256Uncached(of: plain)
        return hash == asset.contentHash && byteSize == asset.byteSize ? job : nil
    }

    /// True only when the place is there, answers, and does not have the object.
    private func isGone(_ key: String, from place: BackupPlace) async throws -> Bool {
        guard try await reader.list(place, prefix: key).contains(where: { $0.key == key }) == false else { return false }
        let destination = place.destination
        return try await Watchdog.value(reader.timings, progressBased: false) { _ in
            if let checking = destination as? any RootChecking { return try await checking.rootExists() }
            try await destination.checkConnection()
            return true
        }
    }

    // MARK: - Thumbnails

    /// The thumbnails that a copy made are not the last word: the edit needs the original, or the camera's own preview in the
    /// original looks a little different.
    private func needsThumbnailsOfOriginal(_ assetID: Int64) throws -> Bool {
        try catalog.localCopy(assetID: assetID)?.hasOwnLook == true || catalog.staleThumbnailAssetIDs().contains(assetID)
    }

    private func makeThumbnailsFromCopy(_ asset: Asset) async throws -> Bool {
        guard let assetID = asset.id else { return false }
        for _ in 0..<3 {
            let recipe = try catalog.edit(assetID: assetID)
            guard let made = try await copies.thumbnails(asset, recipe: recipe) else { return false }
            try await write(made.images, of: asset)
            try catalog.setHasOwnLook(!made.isLikeOriginal, assetID: assetID)
            if try catalog.clearStaleThumbnails(assetID: assetID, rendered: recipe) { return true }
        }
        return true
    }

    private func write(_ thumbs: [ThumbTier: Data], of asset: Asset) async throws {
        for (tier, data) in thumbs {
            let file = ImportPipeline.thumbnailURL(root: thumbsRoot, contentHash: asset.contentHash, tier: tier)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        }
        await thumbnailsMade(asset)
    }

    /// Every thumbnail with the saved edit. A photo that no decoder can read has none, as after an import.
    private func makeThumbnails(_ asset: Asset, from url: URL) async throws {
        guard let assetID = asset.id else { return }
        // The user can change the edit meanwhile: then once more.
        for _ in 0..<3 {
            let recipe = asset.kind == .photo ? try catalog.edit(assetID: assetID) : nil
            let kind = asset.kind
            let thumbs = await Task.detached(priority: .utility) {
                if let recipe {
                    return try? await Thumbnailer.thumbnails(for: url, kind: kind, tiers: ThumbTier.allCases, recipe: recipe)
                }
                return try? await Thumbnailer.thumbnails(for: url, kind: kind, tiers: ThumbTier.allCases)
            }.value
            guard let thumbs else { return }
            try await write(thumbs, of: asset)
            try catalog.setHasOwnLook(false, assetID: assetID)
            if try catalog.clearStaleThumbnails(assetID: assetID, rendered: recipe) { return }
        }
    }

    // MARK: - The objects in the clouds

    /// Checks every object of the photo that a listing found, in each connected place. Afterwards its rows are verified, or
    /// retired when the object is missing or wrong. Rows of a cold archive whose checksum nobody knows stay unchecked, and
    /// so do rows of a place that is not set up on this Mac (it is looked through when it is connected). A place that does
    /// not answer is asked once, and the others are checked all the same. Returns the rows that a place has just confirmed.
    /// `hasRoom`: the caller holds a claim for this photo, which is enough for one more download of it.
    @discardableResult
    private func check(
        _ asset: Asset, hasRoom: Bool = false, only isIncluded: (UploadJob) -> Bool = { _ in true }
    ) async throws -> Set<Int64> {
        guard let assetID = asset.id else { return [] }
        var confirmed = Set<Int64>()
        var failure: (any Error)?
        var silent = Set<String>()
        for job in try catalog.jobs(assetID: assetID) where job.status == .unchecked && isIncluded(job) {
            guard !silent.contains(job.destinationID) else { continue }
            do {
                if try await check(job, of: asset, hasRoom: hasRoom), let id = job.id { confirmed.insert(id) }
            } catch {
                if error is CancellationError || error is DiskFull { throw error }
                failure = error
                silent.insert(job.destinationID)
            }
        }
        if let failure { throw failure }
        return confirmed
    }

    private func check(_ job: UploadJob, of asset: Asset, hasRoom: Bool) async throws -> Bool {
        guard let place = reader.places.first(where: { $0.id == job.destinationID }) else {
            guard !configured.contains(job.destinationID) else {
                throw DestinationError.unreachable("\(reader.places.placeName(job.destinationID)) cannot be read now.")
            }
            return false
        }
        var job = job
        if job.sha256Hex.isEmpty {
            // An editing copy is stored so that it can be read at once, also in an archive.
            if place.isArchive, job.role != .editing { return false }
            guard let read = try await readChecksums(job, from: place, asset: asset, hasRoom: hasRoom) else {
                try catalog.giveUp(job, reason: Self.badFile, now: clock())
                return false
            }
            job = read
            try catalog.noteChecksums(of: job)
        }
        let request = UploadRequest(
            localFile: reader.scratch, key: job.remoteKey, byteCount: job.byteCount, sha256Hex: job.sha256Hex,
            crc64: job.crc64Unsigned)
        let destination = place.destination
        let isRight = try await Watchdog.value(
            reader.timings, progressBased: false, limit: reader.timings.overall(forBytes: job.byteCount)
        ) { _ in try await destination.verify(request) }
        if isRight {
            try catalog.confirm(job)
        } else if try await isPlaceThere(place) {
            try catalog.giveUp(job, reason: Self.badFile, now: clock())
        } else {
            throw DestinationError.unreachable("The place of \(place.name) is not there.")
        }
        return isRight
    }

    private func isPlaceThere(_ place: BackupPlace) async throws -> Bool {
        let destination = place.destination
        return try await Watchdog.value(reader.timings, progressBased: false) { _ in
            if let checking = destination as? any RootChecking { return try await checking.rootExists() }
            try await destination.checkConnection()
            return true
        }
    }

    /// Reads an object whose checksum the catalog does not have, and returns its row with it. Nil when it is not what its
    /// name says.
    private func readChecksums(
        _ job: UploadJob, from place: BackupPlace, asset: Asset, hasRoom: Bool
    ) async throws -> UploadJob? {
        let work = reader.scratch.appendingPathComponent("check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        if job.role == .original {
            let amount = hasRoom ? nil : try await claimDownload(asset.byteSize, folder: work, for: asset.id)
            defer { if let amount { claims.release(amount) } }
            return try await fetch(job, from: place, asset: asset, plain: work.appendingPathComponent("original"), work: work)
        }
        let data: Data
        do {
            data = try await reader.data(job.remoteKey, from: place)
        } catch {
            if try await isGone(job.remoteKey, from: place) { return nil }
            throw error
        }
        var job = job
        if job.role == .editing {
            // What the picture shows is checked when the copy is used (`LocalCopies.adopt`). Here it is a whole file of ours.
            guard (try? Age.decrypt(data, identities: [daily])) != nil else { return nil }
            var hasher = SHA256Hasher()
            hasher.update(data)
            (job.byteCount, job.sha256Hex, job.crc64Unsigned) = (Int64(data.count), hasher.hex(), CRC64NVME.checksum(data))
            return job
        }
        guard let file = BackupReader.detailsFile(data, daily: daily), file.details.contentHash == asset.contentHash
        else { return nil }
        (job.byteCount, job.sha256Hex, job.crc64Unsigned) = (file.byteCount, file.sha256Hex, file.crc64)
        return job
    }
}
