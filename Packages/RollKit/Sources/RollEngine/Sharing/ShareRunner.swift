import AVFoundation
import Foundation
import ImageIO
import RollCore
import RollIngest
import RollShare
import RollSync

/// What tests change about sharing.
struct ShareTestHooks: Sendable {
    /// Builds the storage from the settings and the secret key. Nil builds an `S3ShareStore`.
    var store: (@Sendable (ShareStorageSettings, String) -> any ShareStore)?
    /// Makes the video for a link (original, new file). Nil uses `VideoCopy`, which encodes.
    var makeVideo: (@Sendable (URL, URL) async throws -> Void)?
    /// Stands in for "this Mac is not hot and not in Low Power Mode".
    var mayEncode: (@Sendable () -> Bool)?
    /// Opens a public address as a visitor. Nil uses the network.
    var read: SharePublicRead?
    /// Stands in for "this is the active Mac".
    var mayChange: (@Sendable () -> Bool)?
    /// A storage on this Mac has no certificate.
    var allowsHTTP = false
    var maximumVideoBytes = ShareContent.maximumVideoBytes
    /// How often the runner looks whether it may go on.
    var idle: Duration = .seconds(3)
    /// How often an upload that runs looks whether something comes before it.
    var watch: Duration = .seconds(1)
    /// How long a pause has to last before it ends an upload that runs: a network can be away for a moment.
    var patience: Duration = .seconds(5)
    /// The wait between two looks at an empty folder.
    var settle: Duration = .seconds(2)
    /// Between a change of the links and the copy of the library data: several changes go into one copy.
    var snapshotDelay: Duration = .seconds(180)
    /// How old the word of a backup place about the active Mac may be when a list is written.
    var answerLasts: Duration = .seconds(60)
    var retryDelay: @Sendable (_ attempt: Int) -> Duration = { .seconds(min(300, RetryPolicy.delay(attempt: $0))) }
}

/// Makes, changes and stops links, one thing at a time. The catalog says what there is to do, so a restart in the middle
/// loses nothing: a link is `working` or `stopping` there, and a deleted photo that a link still has is work too.
///
/// What takes something away comes first and stops an upload that is running: a link that is being stopped, then photos
/// that were deleted. So does the end of the engine. An upload never wins over them, also not when they come in the moment
/// before it starts, or when their first try failed. Uploads wait for the backup and follow its rules (pause, network,
/// battery).
///
/// Rules that protect people:
/// - A file id names one content forever, because the key of a file follows from its id. The row with a new id is in the
///   catalog before the first byte leaves the Mac. Whatever was interrupted is made again under a new id.
/// - `list` is the last file that is written. Until then a visitor sees the old photos, or nothing.
/// - A link counts as stopped only when the storage lists nothing of it, twice.
///
/// Only the active Mac does any of this, and a backup place has to say that this is the one: since Album started, since the last
/// sleep, and at most a minute before a list is written. Another Mac can have stopped the link meanwhile. Only a stop does not
/// wait for that: it makes nothing public.
///
/// And one that protects this Mac: a video that Album or the Mac did not survive while it was made has one more try, after
/// all other work. Then the links go without it, until the user tries it again.
actor ShareRunner {
    struct Context: Sendable {
        var catalog: Catalog
        var folder: URL
        var hooks: ShareTestHooks
        var clock: @Sendable () -> Date
        /// Only the active Mac changes links.
        var mayChange: @Sendable () async -> Bool
        /// No backup place said yet that this is still the active Mac. Until then nothing goes up, and no list changes.
        var waitsForPlace: @Sendable () async -> Bool = { false }
        /// The same right before a list is written: asks the places when their last word is too old. False: the link waits.
        var confirm: @Sendable () async -> Bool = { true }
        /// Why uploads are paused now: by the user, for the network, the battery or the keys.
        var pause: @Sendable () async -> PauseReason?
        /// An import runs, or a file waits for its backup: links come after it.
        var backupWaits: @Sendable () async -> Bool
        /// The video encoder may work for a link now.
        var mayEncode: @Sendable () async -> Bool
        var store: @Sendable (ShareRecord) async throws -> any ShareStore
        /// Runs the work on the original of one photo or video, which comes from the backup when this Mac does not have it.
        /// Sharing only reads it: it never deletes, moves or renames an original.
        var withOriginal: @Sendable (Int64, @Sendable (URL) async throws -> Void) async throws -> Void
        /// People can open a link for the first time.
        var onFirstList: @Sendable () async -> Void
        var onChange: @Sendable () -> Void
    }

    /// The upload has to wait. No failure.
    private struct Waits: Error {}

    /// Nobody knows whether a link is there.
    private struct NoAnswer: Error {}

    private enum Work: Hashable {
        case stop(String), removal(String), upload(String), look(String)
        var shareID: String {
            switch self { case .stop(let id), .removal(let id), .upload(let id), .look(let id): id }
        }
        var isUpload: Bool { if case .upload = self { true } else { false } }
        var isLook: Bool { if case .look = self { true } else { false } }
    }

    /// Work whose last try failed.
    private struct Retry {
        var attempt = 0
        var at = ContinuousClock.now
        /// The tries that the storage or this Mac refused. A storage that does not answer refused nothing.
        var refusals = 0
        /// How many files were up by then.
        var files = 0
    }

    private let context: Context
    private var catalog: Catalog { context.catalog }
    private var loop: Task<Void, Never>?
    private var isStopped = false
    private var running: (work: Work, task: Task<Void, any Error>)?
    private var sleeper: Task<Void, Never>?
    /// Something happened while the runner was busy: it does not sleep before it looks again.
    private var isAwake = false
    private var retries: [Work: Retry] = [:]
    /// Counts the files that went up.
    private var files = 0
    /// After so many tries that failed, a stop does not end an upload any more. See `comesFirst`.
    private static let urgentTries = 3
    /// Counts the interrupts. Work that was chosen before the last one does not start: the catalog can say more by now.
    private var interrupts = 0
    /// A video is being encoded: only what takes something away ends that, and what this Mac needs.
    private var isEncoding = false
    /// The running work waits for the word of a backup place. It changed nothing yet.
    private var isAsking = false
    /// After so many stops in the middle of its encode, a video stays out of every link.
    private static let mostInterruptions = 2
    /// Links whose photos are up, by the revision of the request. Their videos cannot be made now, or have their last try.
    private var onlyVideosLeft: [String: Int] = [:]
    /// Files of photos that left a link, deleted before a backup place answered. After a start they are deleted once more.
    private var gone: Set<String> = []
    /// Why the next upload waits; nil while one runs.
    private(set) var waiting: ShareWait?

    init(_ context: Context) { self.context = context }

    // MARK: Control

    func start() {
        guard loop == nil, !isStopped else { return }
        // Nothing here is worth keeping: an encrypted file without its confirmed upload gets a new id.
        try? FileManager.default.removeItem(at: context.folder)
        loop = Task { await self.run() }
    }

    /// Returns when nothing runs any more, also no video encoder.
    func stop() async {
        isStopped = true
        loop?.cancel()
        running?.task.cancel()
        sleeper?.cancel()
        await loop?.value
        loop = nil
    }

    /// Looks for work now; with an id, a failed try of that link does not wait either.
    func wake(_ shareID: String? = nil) {
        if let shareID { retries = retries.filter { $0.key.shareID != shareID } }
        isAwake = true
        sleeper?.cancel()
    }

    /// Stops the upload or the look that is running, so that something more urgent comes first. It goes on afterwards. So does
    /// work that only waits for a backup place.
    func interrupt(_ shareID: String? = nil) {
        interrupts += 1
        if let running, running.work.isUpload || running.work.isLook || isAsking, shareID == nil || shareID == running.work.shareID {
            running.task.cancel()
        }
        wake(shareID)
    }

    /// Another Mac is the active one. What runs ends at once, also a stop, and writes nothing more.
    func letGo() {
        interrupts += 1
        running?.task.cancel()
        wake()
    }

    // MARK: Loop

    private func run() async {
        while !Task.isCancelled {
            guard let pause = await step() else { continue }
            await rest(pause)
        }
    }

    private func rest(_ duration: Duration) async {
        guard !isAwake, !Task.isCancelled else {
            isAwake = false
            return
        }
        let task = Task { _ = try? await Task.sleep(for: duration) }
        sleeper = task
        await task.value
        sleeper = nil
        isAwake = false
    }

    /// Does one thing, or says how long there is nothing to do.
    private func step() async -> Duration? {
        let idle = context.hooks.idle
        guard await context.mayChange() else {
            note(nil)
            return idle
        }
        // Before the look at the catalog, so that nothing gets lost between the two.
        let seen = interrupts
        guard let shares = try? catalog.shares() else { return idle }
        for share in shares where share.state == .stopping && isDue(.stop(share.id)) {
            await attempt(.stop(share.id), seen) { try await self.stop(share) }
            return nil
        }
        // Before anything else of such a link: it can be over.
        for share in shares where share.state != .stopping && share.listMark == .kept && isDue(.look(share.id)) {
            await attempt(.look(share.id), seen) { try await self.lookForFiles(of: share) }
            return nil
        }
        let deleted = (try? catalog.deletedAssetsInShares()) ?? [:], waitsForPlace = await context.waitsForPlace()
        for (id, assets) in deleted where isDue(.removal(id)) {
            guard waitsForPlace else {
                await attempt(.removal(id), seen) { try await self.remove(assets, from: id) }
                return nil
            }
            guard (try? files(of: assets, in: id).allSatisfy { gone.contains($0) }) == false else { continue }
            await attempt(.removal(id), seen) { try await self.removeFiles(of: assets, from: id) }
            return nil
        }
        for share in shares where share.state == .held && share.listMark == .maybe && isDue(.look(share.id)) {
            await attempt(.look(share.id), seen) { try await self.look(share) }
            return nil
        }
        let due = shares.filter { $0.state == .working && $0.listMark != .kept && isDue(.upload($0.id)) }
        if let first = due.first {
            let next = due.first { !hasOnlyVideosLeft($0) }
            var reason = await whyWait()
            if reason == nil, next == nil, await !context.mayEncode() { reason = .videos }
            // The encoder may work again: the videos that stopped nothing come first, in every link.
            if reason == nil, waiting == .videos { onlyVideosLeft = [:] }
            note(reason)
            guard reason == nil else { return idle }
            let id = (next ?? first).id
            return await attempt(.upload(id), seen) { try await self.upload(id) } ? nil : idle
        }
        note(waitsForPlace && !deleted.isEmpty ? .backupPlace : nil)
        // Everything new wakes the runner, so without work a rare look is enough.
        return deleted.isEmpty && shares.allSatisfy { [.ready, .held].contains($0.state) } ? idle * 10 : idle
    }

    private func whyWait() async -> ShareWait? {
        if let reason = await whyNoFile() { return reason }
        return await context.backupWaits() ? .backup : nil
    }

    /// What also holds the next file of a photo or video that goes up now.
    private func whyNoFile() async -> ShareWait? {
        if let reason = await context.pause() { return .paused(reason) }
        return await context.waitsForPlace() ? .backupPlace : nil
    }

    private func hasOnlyVideosLeft(_ share: ShareRecord) -> Bool { onlyVideosLeft[share.id] == share.revision }

    private func note(_ reason: ShareWait?) {
        guard reason != waiting else { return }
        waiting = reason
        context.onChange()
    }

    /// Something that takes a photo or a link away can be done now, or this Mac may not upload any more.
    private func somethingComesFirst(inTheMiddleOfAFile: Bool = false) async -> Bool {
        guard await context.mayChange() else { return true }
        let stops = ((try? catalog.shares()) ?? []).filter { $0.state == .stopping }.map { Work.stop($0.id) }
        let removals = ((try? catalog.deletedAssetsInShares()) ?? [:]).keys.map { Work.removal($0) }
        return (stops + removals).contains { comesFirst($0, inTheMiddleOfAFile) }
    }

    /// A storage that never deletes would hold up a large file for ever: each try would end its upload. So after a few tries
    /// that it refused, one file goes up before the next try.
    private func comesFirst(_ work: Work, _ inTheMiddleOfAFile: Bool) -> Bool {
        guard isDue(work) else { return false }
        guard let last = retries[work], last.refusals >= Self.urgentTries else { return true }
        return !inTheMiddleOfAFile && files > last.files
    }

    private func isDue(_ work: Work) -> Bool { retries[work].map { $0.at <= .now } ?? true }

    /// Beside an upload that runs: what comes first ends it, also in the middle of a large file, and so does a pause that
    /// lasts, as for the backup. An encode is not ended by a pause: a network can come and go, and each time the whole
    /// video would begin again. Its upload waits instead. But it ends for this Mac, like a small copy: for an import, and
    /// before the battery is empty or the Mac too hot.
    private func watch(_ upload: Task<Void, any Error>) async {
        var since: ContinuousClock.Instant?
        while (try? await Task.sleep(for: context.hooks.watch)) != nil {
            if await somethingComesFirst(inTheMiddleOfAFile: true) { return upload.cancel() }
            if isEncoding, await !context.mayEncode() { return upload.cancel() }
            // This Mac slept. The upload begins again when a place says that this is still the active Mac.
            if !isEncoding, await context.waitsForPlace() { return upload.cancel() }
            guard await context.pause() != nil else {
                since = nil
                continue
            }
            let start = since ?? .now
            since = start
            if !isEncoding, .now - start >= context.hooks.patience { return upload.cancel() }
        }
    }

    /// False when the work has to wait. `seen` is the number of interrupts when the catalog named this work.
    @discardableResult
    private func attempt(
        _ work: Work, _ seen: Int, _ body: @escaping @Sendable () async throws -> Void
    ) async -> Bool {
        // From here to `running` nothing else gets a turn, so an interrupt is either counted or finds the task.
        guard !isStopped, interrupts == seen else { return true }
        // The Mac does not fall asleep in the middle.
        let activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Album is sharing photos")
        let task = Task { try await body() }
        running = (work, task)
        let watch = work.isUpload ? Task { await self.watch(task) } : nil
        let result = await task.result
        watch?.cancel()
        running = nil
        ProcessInfo.processInfo.endActivity(activity)
        switch result {
        case .success:
            retries[work] = nil
        case .failure(is Waits):
            return false
        case .failure(let error):
            // A cancelled request can come back as any error.
            guard !task.isCancelled else { break }
            var retry = retries[work] ?? Retry()
            retry.at = .now + context.hooks.retryDelay(retry.attempt)
            retry.attempt += 1
            if case DestinationError.unreachable = error {} else { retry.refusals += 1 }
            retry.files = files
            retries[work] = retry
            // A look is not about the work on the link, and its state says that nobody knows. But an update can wait for it.
            if !work.isLook || (try? catalog.share(id: work.shareID))?.state == .working {
                try? catalog.setShareProblem(id: work.shareID, ShareWords.problem(error))
            }
        }
        context.onChange()
        return true
    }

    // MARK: Upload

    private func upload(_ id: String) async throws {
        // The newest state: the choice of this work was a moment ago.
        guard let share = try catalog.share(id: id), share.state == .working, share.listMark != .kept else { return }
        let secret = try share.secret
        let store = try await context.store(share)
        try await confirm()
        try FileManager.default.createDirectory(at: context.folder, withIntermediateDirectories: true)
        try await removeLeftovers(of: share, in: store)
        var videos: [ShareItemRecord] = []
        for item in try catalog.shareItems(shareID: share.id) where item.leftOut == nil {
            guard try await goesOn(share) else { return }
            if try await !upload(item, share, secret, store) { videos.append(item) }
        }
        onlyVideosLeft[share.id] = videos.isEmpty ? nil : share.revision
        for video in videos {
            guard try await goesOn(share) else { return }
            // The other links come first: when this video stops the Mac again, they are done.
            let others = try catalog.shares().filter { $0.id != share.id && $0.state == .working && isDue(.upload($0.id)) }
            guard others.allSatisfy(hasOnlyVideosLeft) else { return }
            guard await context.mayEncode() else {
                note(.videos)
                throw Waits()
            }
            _ = try await upload(video, share, secret, store, isLast: true)
        }
        try await publish(share, secret, store)
        onlyVideosLeft[share.id] = nil
    }

    /// A backup place says again that this is the active Mac, when its last word is older than a minute. The question can take a
    /// while, and what takes something away does not wait for its end.
    private func confirm() async throws {
        isAsking = true
        defer { isAsking = false }
        let (answers, answer) = AsyncStream.makeStream(of: Bool.self), ask = context.confirm
        let question = Task {
            answer.yield(await ask())
            answer.finish()
        }
        defer { question.cancel() }
        for await isConfirmed in answers {
            try Task.checkCancellation()
            guard !isConfirmed else { return }
            if await context.waitsForPlace() { note(.backupPlace) }
            throw Waits()
        }
        throw CancellationError()
    }

    /// Before each photo: nothing has to wait, nothing comes first, and this request is still the newest one.
    private func goesOn(_ share: ShareRecord) async throws -> Bool {
        if let reason = await whyWait() {
            note(reason)
            throw Waits()
        }
        if await somethingComesFirst() { return false }
        try Task.checkCancellation()
        return try isNewest(share)
    }

    private func isNewest(_ share: ShareRecord) throws -> Bool {
        guard let now = try catalog.share(id: share.id) else { return false }
        return now.revision == share.revision && now.state == .working
    }

    /// Files of an upload that was interrupted, and files that the storage lost: they are made again, with new ids. Their
    /// rows stay until the end, when all that the link does not need is deleted by name: one list of the storage can be
    /// wrong, and a file without a row could never be found again.
    private func removeLeftovers(of share: ShareRecord, in store: any ShareStore) async throws {
        let rows = try catalog.shareFiles(shareID: share.id)
        let stored = try await store.list(prefix: share.folder)
        let keys = Set(stored.filter { !$0.isOld && $0.uploadID == nil }.map(\.key))
        // What visitors may see now stays for them until the next list. Of a list that this Mac does not know, that can be
        // every file.
        let shown = try publishedFiles(of: share), isUnknown = share.published == nil && share.listMark != nil
        let unfinished = isUnknown ? [] : rows.filter { !$0.isStored && !shown.contains($0.id) }
        let unfinishedKeys = Set(unfinished.map { share.folder + ShareFiles.path($0.id) })
        // The list can be wrong about a new file, so those are deleted by name too.
        try await store.delete(
            stored.filter { $0.uploadID != nil || unfinishedKeys.contains($0.key) }
                + unfinishedKeys.subtracting(keys).map { ShareStoredItem(key: $0) })
        let lost = rows.filter { $0.isStored && !keys.contains(share.folder + ShareFiles.path($0.id)) }
        try catalog.markShareFilesLost(ids: lost.map(\.id))
    }

    private func publishedFiles(of share: ShareRecord) throws -> Set<String> {
        guard let data = share.published else { return [] }
        return try JSONDecoder().decode(PublishedShare.self, from: data).fileIDs
    }

    /// Makes and stores the files of one photo or video that the link does not have yet. False for a video that has to come
    /// after everything else (`isLast`).
    private func upload(
        _ item: ShareItemRecord, _ share: ShareRecord, _ secret: ShareSecret, _ store: any ShareStore, isLast: Bool = false
    ) async throws -> Bool {
        guard let current = try catalog.albumItem(assetID: item.assetID) else { return true }
        let asset = current.asset
        // An edit since the request: the link gets the newest one, with all files from the same recipe.
        let source = ShareContent.source(current)
        if source != item.source { try catalog.setShareItemSource(shareID: share.id, assetID: item.assetID, source) }
        let stored = Set(try catalog.shareFiles(shareID: share.id).filter { $0.assetID == item.assetID && $0.isStored }
            .map { FileKey(role: $0.role, source: $0.source) })
        let missing = ShareContent.roles(kind: asset.kind, name: asset.originalName, allowsRAW: share.allowsRAW)
            .filter { !stored.contains(FileKey(role: $0, source: ShareContent.source(of: $0, source))) }
        guard !missing.isEmpty else { return true }
        guard let recipe = ShareContent.recipe(current) else {
            try catalog.setShareItemLeftOut(shareID: share.id, assetID: item.assetID, .unreadable)
            context.onChange()
            return true
        }
        if asset.kind == .video, !FileManager.default.fileExists(atPath: encoded(asset).path) {
            let interruptions = try catalog.shareEncodeInterruptions(assetID: item.assetID)
            guard interruptions < Self.mostInterruptions else {
                try catalog.setShareItemLeftOut(shareID: share.id, assetID: item.assetID, .interrupted)
                context.onChange()
                return true
            }
            if !isLast, interruptions > 0 { return false }
            if !isLast, await !context.mayEncode() { return false }
        }

        let target = Target(share: share, secret: secret, store: store, assetID: item.assetID, source: source)
        do {
            // All that reads the original is in here: outside of it, the file can leave this Mac.
            try await context.withOriginal(item.assetID) { original in
                try await self.background {
                    guard try VerifiedCopier.sha256(of: original).0 == asset.contentHash
                    else { throw OriginalDamagedError(path: original.path) }
                }
                switch asset.kind {
                case .photo: try await self.uploadPhoto(asset, original, recipe, missing, to: target)
                case .video: try await self.uploadVideo(asset, original, missing, to: target)
                }
            }
        } catch let error where Self.isUnreadable(error) {
            try Task.checkCancellation()
            try catalog.setShareItemLeftOut(shareID: share.id, assetID: item.assetID, .unreadable)
        }
        context.onChange()
        return true
    }

    /// The video that is made for the links. An interrupted upload does not make it again.
    private func encoded(_ asset: Asset) -> URL { context.folder.appendingPathComponent("\(PathPart.safe(asset.contentHash)).mp4") }

    private struct FileKey: Hashable {
        var role: ShareFileRecord.Role
        var source: String
    }

    private struct Target {
        var share: ShareRecord
        var secret: ShareSecret
        var store: any ShareStore
        var assetID: Int64
        var source: String
    }

    /// macOS cannot read this file, now or later. The link goes on without it and names it.
    private static func isUnreadable(_ error: any Error) -> Bool {
        error is PhotoExporterError || error is EditRendererError || error is VideoCopyError || error is ThumbnailerError
            // Never again by itself: each try would encode the whole video.
            || error is OriginalDamagedError || (error as? AVError).map { $0.code != .diskFull } == true
    }

    private func uploadPhoto(
        _ asset: Asset, _ original: URL, _ recipe: EditRecipe, _ roles: [ShareFileRecord.Role], to target: Target
    ) async throws {
        let exporter = try await background { try PhotoExporter(url: original) }
        for role in roles {
            try Task.checkCancellation()
            if role == .raw {
                try await store(.file(original), role, size: exporter.sourceSize, bytes: asset.byteSize, to: target)
            } else {
                let edge = role == .preview ? ShareContent.previewEdge : nil
                let jpeg = try await exporter.jpeg(recipe: recipe, longEdge: edge, keepsLocation: false)
                try await store(
                    .data(jpeg), role,
                    size: PhotoExporter.pixelSize(sourceSize: exporter.sourceSize, recipe: recipe, longEdge: edge),
                    bytes: Int64(jpeg.count), to: target)
            }
        }
    }

    private func uploadVideo(
        _ asset: Asset, _ original: URL, _ roles: [ShareFileRecord.Role], to target: Target
    ) async throws {
        let video = encoded(asset)
        if !FileManager.default.fileExists(atPath: video.path) { try await encode(original, target.assetID, to: video) }
        let bytes = Int64(try video.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        guard bytes <= context.hooks.maximumVideoBytes else {
            try FileManager.default.removeItem(at: video)
            return try catalog.setShareItemLeftOut(shareID: target.share.id, assetID: target.assetID, .size)
        }
        guard let poster = try await Thumbnailer.thumbnails(for: video, kind: .video, tiers: [.preview])[.preview],
              let size = Self.pixelSize(ofJPEG: poster)
        else { throw ThumbnailerError.encodingFailed }
        for role in roles {
            try Task.checkCancellation()
            if role == .preview {
                try await store(.data(poster), role, size: size, bytes: Int64(poster.count), to: target)
            } else {
                try await store(.file(video), role, size: size, bytes: bytes, to: target)
            }
        }
        try? FileManager.default.removeItem(at: video)
    }

    /// An encode can take the whole Mac down (a panic in the video encoder). So the catalog counts it as interrupted before the
    /// encoder starts: when nobody comes back to say how it ended, the next start of Album knows.
    private func encode(_ original: URL, _ assetID: Int64, to video: URL) async throws {
        isEncoding = true
        defer { isEncoding = false }
        let catalog = catalog, before = try catalog.shareEncodeInterruptions(assetID: assetID)
        let willEncode: @Sendable () throws -> Void = { try catalog.setShareEncodeInterruptions(assetID: assetID, before + 1) }
        do {
            if let make = context.hooks.makeVideo {
                try willEncode()
                try await make(original, video)
            } else {
                try await VideoCopy.write(from: original, contentHash: nil, to: video, codec: .h264, willEncode: willEncode) { _ in }
            }
        } catch {
            // It ended in order, also when it was cancelled.
            try? catalog.setShareEncodeInterruptions(assetID: assetID, before)
            throw error
        }
        try catalog.setShareEncodeInterruptions(assetID: assetID, 0)
    }

    private static func pixelSize(ofJPEG data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return CGSize(width: width, height: height)
    }

    /// One file, encrypted under an id that nothing had before.
    private func store(
        _ body: ShareUpload.Body, _ role: ShareFileRecord.Role, size: CGSize, bytes: Int64, to target: Target
    ) async throws {
        // The encode of a video can end in a pause. And what comes first waited for the file before this one at most.
        if let reason = await whyNoFile() {
            note(reason)
            throw Waits()
        }
        if await somethingComesFirst() { throw Waits() }
        let id = ShareFiles.newFileID()
        try catalog.insertShareFile(ShareFileRecord(
            id: id, shareID: target.share.id, assetID: target.assetID, role: role,
            source: ShareContent.source(of: role, target.source), width: Int(size.width), height: Int(size.height), bytes: bytes))
        let secret = target.secret, encrypted = context.folder.appendingPathComponent(PathPart.safe(id))
        defer { try? FileManager.default.removeItem(at: encrypted) }
        let sealed: ShareUpload.Body = try await background {
            switch body {
            case .data(let data): return .data(try ShareCipher.encrypt(data: data, fileID: id, secret: secret))
            case .file(let url):
                try ShareCipher.encrypt(file: url, to: encrypted, fileID: id, secret: secret)
                return .file(encrypted)
            }
        }
        try Task.checkCancellation()
        // An hour at most: after that a stopped link is dark everywhere.
        try await target.store.put(ShareUpload(
            key: target.share.folder + ShareFiles.path(id), body: sealed, contentType: "application/octet-stream",
            cacheControl: "public, max-age=3600"))
        files += 1
        try catalog.markShareFileStored(id: id)
        if target.share.problem != nil { try catalog.setShareProblem(id: target.share.id, nil) }
        context.onChange()
    }

    private func background<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .utility) { try body() }.value
    }

    // MARK: Publish

    /// The page, then `share.json`, then the list. After it, what the list does not name goes.
    private func publish(_ share: ShareRecord, _ secret: ShareSecret, _ store: any ShareStore) async throws {
        try await confirm()
        for file in SharePage.files {
            try await putOpen(file.name, file.data, type: file.contentType, share, store)
        }
        try await putOpen(ShareFiles.openFile, ShareOpenFile(secret: secret).data(), type: "application/json", share, store)
        try await confirm()
        let published = try makeList(share)
        // "Update link" or "Stop sharing" came in meanwhile: this list could miss photos whose files are not there yet.
        guard try isNewest(share) else { return }
        try Task.checkCancellation()
        try await putList(published, share, secret, store)
        try await removeUnlisted(published, share, store)
        _ = try catalog.finishShare(id: share.id, revision: share.revision)
    }

    /// A file that is written again under the same name: a browser has to ask for it every time.
    private func putOpen(_ name: String, _ data: Data, type: String, _ share: ShareRecord, _ store: any ShareStore) async throws {
        try Task.checkCancellation()
        try await store.put(ShareUpload(
            key: share.folder + name, body: .data(data), contentType: type, cacheControl: "no-cache"))
    }

    /// The caller asked for the active Mac (`confirm`), and looked at the state of the link after the answer.
    private func putList(_ list: PublishedShare, _ share: ShareRecord, _ secret: ShareSecret, _ store: any ShareStore) async throws {
        // "People can open the link" has to be true, and "nobody can" too. The answer can get lost.
        if !share.isOpen {
            try catalog.setShareListMark(id: share.id, .maybe)
            context.onChange()
        }
        try await putOpen(ShareFiles.list, list.list.stored(secret: secret), type: "application/octet-stream", share, store)
        try catalog.setSharePublished(id: share.id, JSONEncoder().encode(list))
        if share.published == nil { await context.onFirstList() }
    }

    private func makeList(_ share: ShareRecord) throws -> PublishedShare {
        let files = Dictionary(grouping: try catalog.shareFiles(shareID: share.id).filter(\.isStored), by: \.assetID)
        var items: [ShareManifest.Item] = [], assetIDs: [Int64] = []
        for item in try catalog.shareItems(shareID: share.id) where item.leftOut == nil {
            guard let asset = try catalog.asset(id: item.assetID), asset.deletedAt == nil else { continue }
            func file(_ role: ShareFileRecord.Role) -> ShareFileRecord? {
                files[item.assetID]?.first { $0.role == role && $0.source == ShareContent.source(of: role, item.source) }
            }
            guard let preview = file(.preview), let full = file(asset.kind == .photo ? .jpg : .video)
            else { throw ShareWorkError.fileMissing }
            let raw = share.allowsRAW ? file(.raw) : nil, isPhoto = asset.kind == .photo
            items.append(ShareManifest.Item(
                kind: isPhoto ? .photo : .video,
                name: isPhoto ? ShareContent.jpgName(asset.originalName) : ShareContent.videoName(asset.originalName),
                width: full.width, height: full.height, date: ShareContent.date(asset), preview: preview.id,
                jpg: isPhoto ? full.id : nil, raw: raw?.id, rawName: raw == nil ? nil : asset.originalName,
                video: isPhoto ? nil : full.id, posterSize: .init(width: preview.width, height: preview.height),
                bytes: .init(
                    preview: preview.bytes, jpg: isPhoto ? full.bytes : nil, raw: raw?.bytes, video: isPhoto ? nil : full.bytes)))
            assetIDs.append(item.assetID)
        }
        return PublishedShare(
            list: ShareManifest(
                title: share.title, createdAt: share.createdAt, updatedAt: context.clock(), allowsRAW: share.allowsRAW, items: items),
            assetIDs: assetIDs)
    }

    /// Everything in the folder that the new list does not name: older pictures of an edited photo, photos that are not in
    /// the album any more, and old versions of the list where the bucket keeps versions.
    private func removeUnlisted(_ published: PublishedShare, _ share: ShareRecord, _ store: any ShareStore) async throws {
        let ids = published.fileIDs
        let keep = Set((SharePage.files.map(\.name) + [ShareFiles.openFile, ShareFiles.list] + ids.map(ShareFiles.path))
            .map { share.folder + $0 })
        let old = try catalog.shareFiles(shareID: share.id).map(\.id).filter { !ids.contains($0) }
        try await delete(named: Set(old.map { share.folder + ShareFiles.path($0) }), share, store) {
            $0.isOld || $0.uploadID != nil || !keep.contains($0.key)
        }
        try catalog.deleteShareFiles(ids: old)
    }

    /// Deletes these names, and then whatever the storage still lists and `matches`, until nothing is left.
    private func delete(
        named keys: Set<String>, _ share: ShareRecord, _ store: any ShareStore, _ matches: (ShareStoredItem) -> Bool
    ) async throws {
        try Task.checkCancellation()
        try await store.delete(keys.map { ShareStoredItem(key: $0) })
        for _ in 0..<5 {
            let left = try await store.list(prefix: share.folder).filter { keys.contains($0.key) || matches($0) }
            guard !left.isEmpty else { return }
            try Task.checkCancellation()
            try await store.delete(left)
        }
        throw ShareWorkError.filesRemain
    }

    // MARK: After a recovery

    /// After "Use this Mac again": did the user stop this link on the other Mac? A stop leaves nothing in the folder, and only the
    /// storage itself can say that. Any other answer is none: then the link stays, and nothing of it goes up.
    ///
    /// Files that this Mac sent after the stop can be left. Then a file that was there before is gone, and so is the list, which
    /// a stop deletes first. The stop goes on: nobody can open what is left.
    private func lookForFiles(of share: ShareRecord) async throws {
        let store = try await context.store(share)
        // One list can be wrong.
        var left = try await listOfStopped(share, store)
        try await Task.sleep(for: context.hooks.settle)
        left += try await listOfStopped(share, store)
        try Task.checkCancellation()
        // "Stop sharing" came in meanwhile, and does more than this.
        guard let now = try catalog.share(id: share.id), now.state != .stopping, now.listMark == .kept else { return }
        guard !left.isEmpty else {
            try catalog.deleteShare(id: share.id)
            return removeClearCopies()
        }
        let keys = Set(left.filter { !$0.isOld && $0.uploadID == nil }.map(\.key))
        // This Mac itself deletes the files of a photo that leaves the link.
        let leaving = try catalog.deletedAssetsInShares()[share.id] ?? []
        let isMissing = try catalog.shareFiles(shareID: share.id).contains {
            $0.isStored && !leaving.contains($0.assetID) && !keys.contains(share.folder + ShareFiles.path($0.id))
        }
        if keys.isEmpty || isMissing, !keys.contains(share.folder + ShareFiles.list) {
            try catalog.requestShareStop(id: share.id)
        } else {
            try catalog.setShareListMark(id: share.id, .maybe)
        }
    }

    /// The new Mac does not know whether the last upload of the old one came to its end. It asks like a visitor, as soon as it
    /// knows the storage, and again later while nobody knows. Nothing changes there.
    private func look(_ share: ShareRecord) async throws {
        let isThere = try await hasList(share)
        // The user can have updated the link meanwhile. Its upload is not over before this look.
        guard try catalog.share(id: share.id)?.state == .held else { return }
        try catalog.setShareListMark(id: share.id, isThere ? .there : nil)
    }

    /// At the address that visitors use. Only "not found" there means that they cannot open the link: a bucket behind an
    /// address of the user's own says "forbidden" for everything, and many buckets do for a file that is not there.
    private func hasList(_ share: ShareRecord) async throws -> Bool {
        _ = try await context.store(share)
        guard let url = URL(string: share.publicAddress + "/" + share.folder + ShareFiles.list) else { throw NoAnswer() }
        let answer = try await (context.hooks.read ?? ShareStorageTest.network)(url)
        switch answer.status {
        case 200:
            // Whatever else is at this address, it is not the list.
            _ = try ShareManifest(stored: answer.body, secret: share.secret)
            return true
        case 404: return false
        default: throw NoAnswer()
        }
    }

    // MARK: Photos that leave

    /// A photo went to Recently Deleted, or the last "Update link" is not for it: the list without it first, then its files.
    /// This makes something private, so it waits for no pause.
    private func remove(_ assets: Set<Int64>, from shareID: String) async throws {
        guard let known = try catalog.share(id: shareID) else { return }
        let store = try await context.store(known)
        try await confirm()
        // "Stop sharing" came in meanwhile: that deletes all of it, and a new list would only keep the link open.
        guard let share = try catalog.share(id: shareID), share.state != .stopping else { return }
        // So can "Update link", with a photo that is back in the album.
        let assets = assets.intersection(try catalog.deletedAssetsInShares()[shareID] ?? [])
        guard !assets.isEmpty else { return }
        if let data = share.published {
            let list = try JSONDecoder().decode(PublishedShare.self, from: data).without(assets, now: context.clock())
            try await putList(list, share, share.secret, store)
        } else {
            // A list can be there, and names the photo.
            try await store.delete([ShareStoredItem(key: share.folder + ShareFiles.list)])
            if share.listMark != .kept { try catalog.setShareListMark(id: shareID, nil) }
        }
        let keys = try catalog.shareFiles(shareID: shareID).filter { assets.contains($0.assetID) }
            .map { share.folder + ShareFiles.path($0.id) }
        // An old version of the list still has the name of the photo.
        try await delete(named: Set(keys), share, store) { $0.isOld }
        try catalog.forgetSharedAssets(shareID: shareID, assetIDs: assets, revision: share.revision)
        try endRemoval(share)
    }

    /// No backup place says that this is still the active Mac, so no list goes up. But the files of the photo do not wait: without
    /// them nobody can open it, and this publishes nothing. `remove` follows when a place answers.
    private func removeFiles(of assets: Set<Int64>, from shareID: String) async throws {
        guard let share = try catalog.share(id: shareID), share.state != .stopping else { return }
        let assets = assets.intersection(try catalog.deletedAssetsInShares()[shareID] ?? [])
        let ids = try files(of: assets, in: shareID), store = try await context.store(share)
        try await delete(named: Set(ids.map { share.folder + ShareFiles.path($0) }), share, store) { _ in false }
        try catalog.markSharedAssetsGone(shareID: shareID, assetIDs: assets, revision: share.revision)
        gone.formUnion(ids)
        try endRemoval(share)
    }

    private func files(of assets: Set<Int64>, in shareID: String) throws -> [String] {
        try catalog.shareFiles(shareID: shareID).filter { assets.contains($0.assetID) }.map(\.id)
    }

    private func endRemoval(_ share: ShareRecord) throws {
        let isKept = share.problem == ShareWords.fromBefore
        try catalog.setShareProblem(id: share.id, share.state != .held ? nil : isKept ? share.problem : ShareWords.unfinished)
        removeClearCopies()
    }

    /// The videos that were made for a link are not encrypted. They stay for an upload that goes on, and for nothing else.
    func removeClearCopies() {
        let needed = Set(((try? catalog.shares()) ?? []).filter { $0.state == .working }
            .flatMap { (try? catalog.shareItems(shareID: $0.id)) ?? [] }
            .compactMap { try? catalog.albumItem(assetID: $0.assetID)?.asset.contentHash })
        for file in (try? FileManager.default.contentsOfDirectory(at: context.folder, includingPropertiesForKeys: nil)) ?? []
        where file.pathExtension == "mp4" && !needed.contains(file.deletingPathExtension().lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Stop

    private func stop(_ share: ShareRecord) async throws {
        // An empty id would name the links of everybody.
        guard share.id.wholeMatch(of: /[0-9a-f]{32}/) != nil else { throw ShareWorkError.badLink }
        let store = try await context.store(share)
        func delete(_ names: [String]) async throws {
            try Task.checkCancellation()
            try await store.delete(names.map { ShareStoredItem(key: share.folder + $0) })
        }
        do {
            // From here on the link opens nothing.
            try await delete([ShareFiles.list, "index.html"])
            // All that this Mac knows of, whatever the storage lists.
            try await delete(
                SharePage.files.map(\.name) + [ShareFiles.openFile]
                    + (try catalog.shareFiles(shareID: share.id).map { ShareFiles.path($0.id) }))
        } catch let error where Self.isMissingBucket(error) {}
        var timesEmpty = 0
        for _ in 0..<12 {
            let left = try await listOfStopped(share, store)
            timesEmpty = left.isEmpty ? timesEmpty + 1 : 0
            if timesEmpty == 2 {
                try catalog.deleteShare(id: share.id)
                return removeClearCopies()
            }
            try Task.checkCancellation()
            try await store.delete(left)
            // Some storages show a change only after a moment.
            try await Task.sleep(for: context.hooks.settle)
        }
        throw ShareWorkError.filesRemain
    }

    /// A bucket that the user deleted serves nothing: the storage says so itself.
    private func listOfStopped(_ share: ShareRecord, _ store: any ShareStore) async throws -> [ShareStoredItem] {
        do {
            return try await store.list(prefix: share.folder)
        } catch let error where Self.isMissingBucket(error) {
            return []
        }
    }

    private static func isMissingBucket(_ error: any Error) -> Bool {
        if case DestinationError.misconfigured(let detail) = error { detail.hasPrefix("NoSuchBucket") } else { false }
    }
}

enum ShareWorkError: Error, Equatable {
    /// The storage says that it deleted the files, and still lists them.
    case filesRemain
    /// A photo was changed while the list was made. The next try has its files.
    case fileMissing
    case badLink
    /// The settings have no storage for this link, or macOS did not give its secret key.
    case noStorage
    case noSecret
    /// A backup place is this bucket.
    case bucketIsBackup
}

/// Failures in words for the user. None of them holds a link, a key or a password.
enum ShareWords {
    /// After a recovery: the upload that another Mac began does not go on by itself.
    static let unfinished = "This link was not finished on your old Mac. Update it or stop it."
    /// After "Use this Mac again": the library that came back does not have this link.
    static let fromBefore = "This link is from before your library moved. Update it or stop it."

    static func problem(_ error: any Error) -> String {
        switch error {
        case DestinationError.unreachable: "The storage does not answer."
        case DestinationError.authenticationFailed, DestinationError.accessDenied:
            "The storage refused the key. Choose Test sharing in the settings."
        case DestinationError.locked: "The storage locks the files for some time."
        case DestinationError.misconfigured(let detail) where detail.hasPrefix("NoSuchBucket"):
            "The bucket does not exist any more. Stop this link, then make a new one."
        case DestinationError.misconfigured, DestinationError.verificationMismatch, DestinationError.remoteFileChanged:
            "The storage did not take the files. Choose Test sharing in the settings."
        case ShareWorkError.filesRemain: "The storage did not delete all files."
        case ShareWorkError.fileMissing: "A photo changed during the upload."
        case ShareWorkError.noStorage: "The settings do not have the bucket of this link. Enter its key there."
        case ShareWorkError.noSecret: "The key of the storage is missing. Enter it again in the settings."
        case ShareWorkError.badLink: "The link is damaged."
        case ShareWorkError.bucketIsBackup:
            "The bucket of this link is a backup place too. Choose another bucket for the backup in the settings."
        case EngineError.noCopyAvailable(let name): "\(name) is not on this Mac, and no backup answers."
        case let error as EngineError: error.localizedDescription
        case let error as CocoaError where error.code == .fileWriteOutOfSpace: "The disk is full."
        case is WatchdogError: "The backup does not answer."
        default: "Something did not work."
        }
    }
}
