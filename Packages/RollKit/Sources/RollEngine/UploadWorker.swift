import Foundation
import RollCore
import RollSync
import Synchronization

/// Hot (fast, restorable) or cold (archive) copy. `hot` and `cold` ids name themselves; otherwise S3 is cold.
enum Tier: Sendable, Hashable {
    case hot, cold

    init(_ settings: DestinationSettings) {
        switch settings.id {
        case "hot": self = .hot
        case "cold": self = .cold
        default: self = settings.kind == .s3 ? .cold : .hot
        }
    }
}

/// A place that can be away without an error, such as an external drive.
protocol PlaceThatComesAndGoes: Sendable {
    var isConnected: Bool { get }
    /// What the user has to connect.
    var volumeName: String { get }
    /// True until somebody looked at its files in this visit (`DriveContents`).
    var needsCheck: Bool { get }
    /// Counts the times that the place was connected.
    var visit: Int { get }
    func startVisit()
    func checked(visit: Int)
    /// The app quit before somebody looked at its files.
    func leaveUnchecked()
}

extension DriveDestination: PlaceThatComesAndGoes {}

/// What the engine shows about a worker.
struct WorkerSnapshot: Sendable {
    var id: String
    var kind: DestinationKind
    var tier: Tier
    var reachable: Bool?
    var pause: PauseReason?
    var lastError: String?
    /// The jobs in flight and the bytes done of each.
    var inFlight: [Int64: Int64]
    /// Of all jobs in flight together.
    var bytesPerSecond: Double
    /// The name of the drive of this place while it is not connected.
    var missingDrive: String?
    /// The files on the drive were not compared with the catalog yet: nothing there counts as backed up.
    var unchecked = false
    /// Why the connected drive takes no files now: its files could not be compared, or it is full or read-only.
    var driveTrouble: String?
}

/// Wakes a waiting loop early. A signal while nobody waits is kept for the next wait.
final class Wakeup: Sendable {
    private struct State {
        var waiter: (id: UInt64, continuation: CheckedContinuation<Void, Never>)?
        var pending = false
        var next: UInt64 = 0
    }
    private let state = Mutex(State())

    func signal() {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            guard let w = s.waiter else { s.pending = true; return nil }
            s.waiter = nil
            return w.continuation
        }
        waiter?.resume()
    }

    func wait(upTo timeout: Duration) async {
        let id: UInt64? = state.withLock { s in
            if s.pending { s.pending = false; return nil }
            s.next += 1
            return s.next
        }
        guard let id else { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                state.withLock { $0.waiter = (id, continuation) }
                Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.fire(id)
                }
                if Task.isCancelled { fire(id) }
            }
        } onCancel: {
            fire(id)
        }
    }

    private func fire(_ id: UInt64) {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            guard let w = s.waiter, w.id == id else { return nil }
            s.waiter = nil
            return w.continuation
        }
        waiter?.resume()
    }
}

/// The transfers in flight and their speed together, read by the engine while they run.
final class LiveTransfers: Sendable {
    private typealias Mark = (at: ContinuousClock.Instant, moved: Int64)
    private struct State {
        /// Bytes done of each job in flight. `counted` is false until the bytes of an earlier attempt are known.
        var jobs: [Int64: (bytes: Int64, counted: Bool)] = [:]
        /// Bytes sent since the start, by all jobs, without the bytes of earlier attempts.
        var moved: Int64 = 0
        /// `moved` over the last `window`, at least half a second apart.
        var marks: [Mark] = []
        var latest: Mark?
        var working = false
    }
    private let state = Mutex(State())
    /// The speed is the average over this time, so that it does not jump with every file.
    private let window: Duration

    init(window: Duration) { self.window = window }

    /// `resumed`: an earlier attempt sent a part, so the first report says where this one goes on.
    func begin(_ jobID: Int64, resumed: Bool) {
        state.withLock { s in
            let now = ContinuousClock.now
            if s.jobs.isEmpty, s.latest.map({ now - $0.at > .seconds(2) }) ?? true {
                // Nothing moved for a while: that time does not count.
                s.marks = [(now, s.moved)]
                s.latest = (now, s.moved)
            }
            s.jobs[jobID] = (0, !resumed)
        }
    }

    /// Returns true for the first bytes that got through since `setWorking(false)`.
    func report(_ jobID: Int64, bytes: Int64) -> Bool {
        state.withLock { s in
            guard let job = s.jobs[jobID] else { return false }
            let gain = job.counted ? max(0, bytes - job.bytes) : 0
            s.jobs[jobID] = (bytes, true)
            guard gain > 0 else { return false }
            let now = ContinuousClock.now
            s.moved += gain
            s.latest = (now, s.moved)
            if s.marks.last.map({ now - $0.at >= .milliseconds(500) }) ?? true { s.marks.append((now, s.moved)) }
            while s.marks.count > 1, now - s.marks[1].at >= window { s.marks.removeFirst() }
            defer { s.working = true }
            return !s.working
        }
    }

    func end(_ jobID: Int64) { state.withLock { $0.jobs[jobID] = nil } }

    var bytes: [Int64: Int64] { state.withLock { $0.jobs.mapValues(\.bytes) } }

    /// True once bytes got through, until `setWorking(false)`.
    var working: Bool { state.withLock { $0.working } }
    func setWorking(_ working: Bool) { state.withLock { $0.working = working } }

    var bytesPerSecond: Double {
        state.withLock { s in
            guard let first = s.marks.first, let latest = s.latest else { return 0 }
            let now = ContinuousClock.now
            let quiet = now - latest.at
            // Between two small files nothing is in flight for a moment.
            if s.jobs.isEmpty, quiet > .seconds(2) { return 0 }
            let span = latest.at - first.at
            guard span >= .seconds(1) else { return 0 }
            // S3 reports only after each part. A silence that is longer than usual makes the speed fall.
            let time = quiet > max(span, window) ? now - first.at : span
            return Double(latest.moved - first.moved) / (time / .seconds(1))
        }
    }
}

/// Holds the latest state of a job row while it uploads. Every write of the row goes through it, in order.
private final class JobBox: Sendable {
    private let state: Mutex<UploadJob>
    private let catalog: Catalog
    private let clock: @Sendable () -> Date

    init(_ job: UploadJob, catalog: Catalog, clock: @escaping @Sendable () -> Date) {
        state = Mutex(job)
        self.catalog = catalog
        self.clock = clock
    }

    var job: UploadJob { state.withLock { $0 } }

    /// Changes the row, unless it was retired meanwhile (a retired row is never brought back).
    func change(_ body: (inout UploadJob) -> Void) throws {
        try state.withLock { job in
            body(&job)
            job.updatedAt = clock()
            try catalog.updateUnlessRetired(job)
        }
    }
}

/// Uploads the due jobs of one destination, in the order they were enqueued.
///
/// SFTP: up to three jobs at a time, each in a lane of its own (with its own connection and watchdog). S3 and local
/// folders: one job at a time; S3 sends several parts of it at once. `claims` keeps a job from running twice.
actor UploadWorker {
    let settings: DestinationSettings
    let destination: any Destination
    private let catalog: Catalog
    private let staging: StagingStore
    private let policy: PowerNetworkPolicy
    private let clock: @Sendable () -> Date
    private let timings: WatchdogTimings
    private let idlePoll: Duration
    private let onChange: @Sendable () -> Void
    /// Saves which drives are not checked: before each look at one, and after it.
    private let saveChecks: @Sendable () async -> Void
    /// Called after jobs were retired so that the engine stages their assets again under a new key.
    private let onJobsDropped: @Sendable () -> Void
    /// Asked before a catalog copy or library information is uploaded (`Engine+ActiveMac.swift`).
    private let mayUploadLibraryData: @Sendable (UploadJob) async -> Engine.LibraryDataUpload
    /// How long a catalog copy or library information waits before it asks again, when nothing else says it.
    static let shortWait: TimeInterval = 5

    private var loop: Task<Void, Never>?
    private struct Lane {
        let task: Task<Void, Never>
        /// Checks an object of a moved destination again (`reverifyRelocated`) instead of an upload.
        let reverify: Bool
        let large: Bool
    }
    /// The jobs in flight, by job id. A job stays in `claims` longer when the watchdog gave up on it.
    private var lanes: [Int64: Lane] = [:]
    private let laneCount: Int
    private let wakeup = Wakeup()
    /// Jobs this worker is working on, including operations the watchdog gave up on that still run.
    private var claims: Set<Int64> = []
    private var reachable: Bool?
    /// Set when a moved destination cannot be confirmed: no job runs until `until`.
    private var blocked: (until: ContinuousClock.Instant, reason: PauseReason)?
    private let blockedRetry: Duration
    private var pause: PauseReason?
    /// Since when the policy asks to wait.
    private var holdSince: ContinuousClock.Instant?
    private var lastError: String?
    /// The drive cannot be used in this visit, and is tried again at `until`: the look at its files failed, or it is full
    /// or read-only.
    private var trouble: (visit: Int, until: ContinuousClock.Instant, message: String)?
    // MARK: Key guard
    private let dailyRecipient: @Sendable () async -> String?
    /// Set once the destination was listed for key files; a listing that fails is tried again later.
    private var keysChecked = false
    private var nextKeysCheck: ContinuousClock.Instant = .now
    private var foreignKeys = KeyGuard.ForeignKeys.none
    private let live: LiveTransfers

    /// After this many checksum rejections in a row the job waits for the user.
    static let maxMismatches = 3
    /// A file above this size is a large one. Large files never take the last lane, so that a photo does not wait
    /// for hours behind videos.
    static let largeFile: Int64 = 256 << 20

    static func laneCount(_ kind: DestinationKind) -> Int { kind == .sftp ? 3 : 1 }

    /// Two places on one login share its connections (`SFTPLogin`). Two files each leave room for other calls: a delete or a
    /// connection test would else wait for the end of a long video.
    static func laneCount(_ settings: DestinationSettings, among places: [DestinationSettings]) -> Int {
        let sharesLogin = places.contains { $0.id != settings.id && DrivePlaces.isSameLogin($0, settings) }
        return sharesLogin ? 2 : laneCount(settings.kind)
    }

    init(
        settings: DestinationSettings, destination: any Destination, catalog: Catalog, staging: StagingStore,
        policy: PowerNetworkPolicy, clock: @escaping @Sendable () -> Date, timings: WatchdogTimings,
        lanes: Int? = nil,
        idlePoll: Duration, blockedRetry: Duration = .seconds(60), onChange: @escaping @Sendable () -> Void,
        dailyRecipient: @escaping @Sendable () async -> String? = { nil },
        onJobsDropped: @escaping @Sendable () -> Void = {},
        mayUploadLibraryData: @escaping @Sendable (UploadJob) async -> Engine.LibraryDataUpload = { _ in .go },
        saveChecks: @escaping @Sendable () async -> Void = {}
    ) {
        self.mayUploadLibraryData = mayUploadLibraryData
        self.saveChecks = saveChecks
        self.blockedRetry = blockedRetry
        self.dailyRecipient = dailyRecipient
        self.onJobsDropped = onJobsDropped
        self.settings = settings
        self.destination = destination
        self.catalog = catalog
        self.staging = staging
        self.policy = policy
        self.clock = clock
        self.timings = timings
        self.idlePoll = idlePoll
        self.onChange = onChange
        laneCount = lanes ?? Self.laneCount(settings.kind)
        live = LiveTransfers(window: settings.kind == .s3 ? .seconds(60) : .seconds(8))
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { await self.run() }
    }

    func stop() async {
        let task = loop
        loop = nil
        task?.cancel()
        cancelLanes()
        wakeup.signal()
        await task?.value
        (destination as? any ConnectionKeeping)?.closeIdleConnections()
    }

    nonisolated func wake() { wakeup.signal() }

    /// "Pause uploads": stops the transfers in flight like an engine stop does. The jobs wait again (`pending`)
    /// with their saved resume state, so "Resume uploads" continues them.
    func cancelForPause() {
        cancelLanes()
        wakeup.signal()
    }

    private func cancelLanes() {
        for lane in lanes.values { lane.task.cancel() }
    }

    func snapshot() -> WorkerSnapshot {
        noteWorking()
        let drive = self.drive
        return WorkerSnapshot(
            id: settings.id, kind: settings.kind, tier: Tier(settings), reachable: reachable, pause: pause,
            lastError: lastError, inFlight: live.bytes, bytesPerSecond: pause == nil ? live.bytesPerSecond : 0,
            missingDrive: drive.flatMap { $0.isConnected ? nil : $0.volumeName },
            unchecked: drive?.needsCheck ?? false, driveTrouble: currentTrouble?.message)
    }

    private func setReachable(_ ok: Bool) {
        reachable = ok
        live.setWorking(ok)
    }

    /// One lane failed, but the server took bytes from another one after that: it is reachable.
    private func noteWorking() {
        guard laneCount > 1, reachable == false, blocked == nil, live.working else { return }
        reachable = true
        lastError = nil
    }

    /// Records the result of a connection test done by the engine on this worker's destination.
    func noteReachable(_ ok: Bool, error: String?) {
        setReachable(ok)
        lastError = ok ? nil : error
        if ok {
            // The user tested the destination: look at moved objects again now.
            blocked = nil
            nextKeysCheck = .now
            drive?.startVisit()
            wakeup.signal()
        }
    }

    // MARK: - Loop

    private func run() async {
        while !Task.isCancelled {
            // Also while uploads are paused: this sends nothing.
            await checkContents()
            if let reason = policy.pauseReason(needsNetwork: settings.kind != .local) {
                // A network that is away for a moment does not stop the transfers in flight.
                await hold(reason, cancelAfter: reason == .userPaused ? .zero : idlePoll)
                continue
            }
            if !settings.isTrusted {
                // Never send the password to a server whose host key nobody trusted yet.
                await hold(.destinationError(id: settings.id, message: Self.untrustedHostMessage), cancelAfter: .zero)
                continue
            }
            if let drive, !drive.isConnected {
                // The jobs wait untouched. The engine wakes the worker when a disk is mounted.
                await hold(.placeNotConnected(id: settings.id, name: drive.volumeName), cancelAfter: .zero)
                continue
            }
            if let trouble = currentTrouble {
                if ContinuousClock.now < trouble.until {
                    await hold(
                        .destinationError(id: settings.id, message: trouble.message), cancelAfter: .zero,
                        wait: trouble.until - .now)
                    continue
                }
                self.trouble = nil
                // A failed look at the files comes first again.
                if drive?.needsCheck == true { continue }
            }
            await checkForeignKeys()
            if let message = foreignKeys.message {
                await hold(.destinationError(id: settings.id, message: message), cancelAfter: .zero)
                continue
            }
            if let blocked {
                if ContinuousClock.now < blocked.until {
                    // The other checks in flight end by themselves.
                    await hold(blocked.reason, cancelAfter: nil, wait: blocked.until - .now)
                    continue
                }
                self.blocked = nil
            }
            holdSince = nil
            if pause != nil { pause = nil; onChange() }
            noteWorking()
            // The check of the keys took time: a pause may have come.
            guard !Task.isCancelled, policy.pauseReason(needsNetwork: settings.kind != .local) == nil else { continue }
            while lanes.count < openLanes, let job = nextJob() { start(job) }
            await wakeup.wait(upTo: idlePoll)
        }
        // An engine stop: the transfers in flight stop too.
        cancelLanes()
        while let lane = lanes.values.first { await lane.task.value }
    }

    private nonisolated var drive: (any PlaceThatComesAndGoes)? { destination as? any PlaceThatComesAndGoes }

    /// `trouble` while the same visit lasts. A drive that was taken out is only away, and one that comes back is tried at
    /// once.
    private var currentTrouble: (visit: Int, until: ContinuousClock.Instant, message: String)? {
        guard let trouble, let drive, drive.isConnected, drive.visit == trouble.visit else { return nil }
        return trouble
    }

    /// Once in each visit of a drive: jobs whose file is not there any more wait again (`DriveContents`). Until then
    /// nothing there counts as backed up. A look that fails changes no job, and is tried again after `blockedRetry`.
    private func checkContents() async {
        guard let drive, drive.isConnected, drive.needsCheck else { return }
        let visit = drive.visit
        if let trouble, trouble.visit == visit, ContinuousClock.now < trouble.until { return }
        // The app can end in the middle of the look.
        await saveChecks()
        let destination = self.destination
        let catalog = self.catalog
        let looked = await Watchdog.run(timings, progressBased: false) { mark in
            try await DriveContents.missing(at: destination, catalog: catalog) { mark.touch() }
        }
        if Task.isCancelled { return }
        do {
            try catalog.resetMissing(jobIDs: try looked.result.get(), place: drive.volumeName, now: clock())
            drive.checked(visit: visit)
            trouble = nil
            await saveChecks()
        } catch DestinationError.notConnected {
            // The loop waits for the drive.
        } catch {
            var reason = Self.describe(error)
            if case DestinationError.unreachable(let detail) = error { reason = detail }
            trouble = (visit, .now + blockedRetry, "Album could not check the files on \(drive.volumeName). \(reason)")
        }
        onChange()
    }

    /// Starts nothing for now, and stops the transfers in flight when the reason lasts for `cancelAfter`.
    private func hold(_ reason: PauseReason, cancelAfter: Duration?, wait: Duration = .seconds(5)) async {
        if pause != reason { pause = reason; onChange() }
        if let cancelAfter {
            let since = holdSince ?? .now
            holdSince = since
            if ContinuousClock.now - since >= cancelAfter { cancelLanes() }
        }
        await wakeup.wait(upTo: min(wait, lanes.isEmpty ? .seconds(5) : idlePoll))
    }

    // MARK: - Lanes

    /// One lane until the server took bytes (at the start, and after an error that says it is not reachable), so a
    /// wrong password or a dead network does not fail three jobs at a time.
    private var openLanes: Int { laneCount == 1 || live.working ? laneCount : 1 }

    /// The first due job that may start now.
    private func nextJob() -> UploadJob? {
        guard let first = firstDue() else { return nil }
        let reverify = Self.needsReverify(first)
        // An upload makes the folders it needs. Next to it, a check whether a moved destination is really there
        // would find a folder that only the upload made, so the two kinds never run together.
        guard lanes.values.allSatisfy({ $0.reverify == reverify }) else { return nil }
        guard !reverify, Self.isLarge(first), laneCount > 1,
              lanes.values.count(where: \.large) >= laneCount - 1
        else { return first }
        guard let small = firstDue(maxBytes: Self.largeFile), !Self.needsReverify(small) else { return nil }
        return small
    }

    private func firstDue(maxBytes: Int64? = nil) -> UploadJob? {
        // One more than the claimed ones, so that a free one is among them.
        let due = try? catalog.dueJobs(
            destinationID: settings.id, now: clock(), limit: claims.count + 1, maxBytes: maxBytes)
        return due?.first { $0.id.map { !claims.contains($0) } ?? false }
    }

    private static func isLarge(_ job: UploadJob) -> Bool { job.byteCount > largeFile }

    /// The destination moved, and the staging file of the job was already released.
    private static func needsReverify(_ job: UploadJob) -> Bool {
        job.lastError?.hasPrefix(Catalog.relocatedMarker) == true && !FileManager.default.fileExists(atPath: job.localFile)
    }

    /// Runs the job in a task of its own, so that a pause can cancel it.
    private func start(_ job: UploadJob) {
        guard let jobID = job.id else { return }
        claims.insert(jobID)
        let task = Task {
            await self.process(job)
            self.laneEnded(jobID)
        }
        lanes[jobID] = Lane(task: task, reverify: Self.needsReverify(job), large: Self.isLarge(job))
    }

    private func laneEnded(_ jobID: Int64) {
        lanes[jobID] = nil
        onChange()
        wakeup.signal()
    }

    /// Once per worker start (a saved destination gets a new worker): a wrapped daily key under another name
    /// means the place holds a backup made with other keys, and nothing uploads there. While the destination is
    /// paused for that, it is looked at again every ten `blockedRetry` (10 minutes), and after a connection test,
    /// so the pause ends when the foreign key file is gone.
    private func checkForeignKeys() async {
        guard !keysChecked || foreignKeys != .none, ContinuousClock.now >= nextKeysCheck,
              let recipient = await dailyRecipient() else { return }
        do {
            // With the watchdog: a list or a read that hangs must not keep the loop from seeing a pause.
            foreignKeys = try await KeyGuard.foreignKeys(on: destination, dailyRecipient: recipient, timings: timings)
            keysChecked = true
            nextKeysCheck = .now + blockedRetry * 10
        } catch {
            nextKeysCheck = .now + blockedRetry
        }
    }

    private func process(_ original: UploadJob) async {
        guard let jobID = original.id else { return }
        let box = JobBox(original, catalog: catalog, clock: clock)
        let file = URL(fileURLWithPath: original.localFile)

        if original.role == .snapshot || original.role == .library {
            switch await mayUploadLibraryData(original) {
            case .go:
                // Retired while the question ran.
                if (try? catalog.jobStatus(id: jobID)) == .retired { claims.remove(jobID); return }
            case .wait(let seconds):
                try? box.change { job in
                    job.nextAttemptAt = clock().addingTimeInterval(seconds)
                    // It waits for an answer now, not after an error.
                    if job.role == .library { (job.status, job.lastError) = (.pending, nil) }
                }
                claims.remove(jobID)
                return
            case .drop:
                try? catalog.retireJob(id: jobID, reason: Engine.otherMacReason, now: clock())
                staging.releaseIfDone(original.localFile)
                claims.remove(jobID)
                return
            }
            if Task.isCancelled { claims.remove(jobID); return }
        }

        if await EarlierPair.take(
            insteadOf: original, catalog: catalog, destination: destination, timings: timings,
            readsFiles: settings.kind != .s3, now: clock()) {
            for job in (try? catalog.jobs(assetID: original.assetID ?? -1)) ?? [] where job.status == .retired {
                staging.releaseIfDone(job.localFile)
            }
            claims.remove(jobID)
            return
        }
        // A pause during the question.
        if Task.isCancelled { claims.remove(jobID); return }

        // A staging file that is missing or changed cannot be fixed by retrying.
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
        if size == nil, original.lastError?.hasPrefix(Catalog.relocatedMarker) == true {
            await reverifyRelocated(original, box: box, file: file)
            return
        }
        guard let size, size == original.byteCount, FileManager.default.isReadableFile(atPath: file.path) else {
            let message = size == nil
                ? "\(file.lastPathComponent): the local encrypted file is missing; it cannot be uploaded."
                : "\(file.lastPathComponent): the local encrypted file changed size; it cannot be uploaded."
            try? box.change { Self.setAttention(&$0, message) }
            claims.remove(jobID)
            return
        }

        do {
            try box.change { $0.status = .uploading }
        } catch is JobCancelledError {
            // The asset went to Recently Deleted after `dueJobs` returned the job.
            claims.remove(jobID)
            return
        } catch {}
        live.begin(jobID, resumed: original.resumeState != nil || original.attempts > 0)
        let request = UploadRequest(
            localFile: file, key: original.remoteKey, byteCount: original.byteCount,
            sha256Hex: original.sha256Hex, crc64: original.crc64Unsigned)
        let destination = self.destination
        let live = self.live
        let wakeup = self.wakeup
        let resume = original.resumeState

        var operations: [Task<Void, Never>] = []
        let (result, finished) = await Watchdog.run(
            timings, progressBased: true, stall: timings.stall(forStep: progressStep(original.byteCount))
        ) { mark in
            try await destination.upload(
                request, resume: resume,
                saveResume: { data in
                    mark.touch()
                    try box.change { $0.resumeState = data }
                },
                progress: { p in
                    // After the last byte the destination makes a checksum of the whole file before it answers.
                    if p.bytesDone >= p.bytesTotal { mark.allowChecksum(ofBytes: p.bytesTotal) }
                    mark.touch()
                    // The first bytes that got through open the other lanes.
                    if live.report(jobID, bytes: p.bytesDone) { wakeup.signal() }
                })
        }
        operations.append(finished)
        defer {
            live.end(jobID)
            // Keep the claim until every operation really ends, so a job never runs twice at once.
            releaseLater(jobID, after: operations)
        }

        var outcome = result.map { _ in () }
        if case .success = outcome {
            try? box.change { $0.status = .uploaded }
            let verified = await Watchdog.run(
                timings, progressBased: false, limit: timings.overall(forBytes: original.byteCount)
            ) { mark in try await destination.verify(request, progress: { _ in mark.touch() }) }
            switch verified.result {
            case .success(true): outcome = .success(())
            case .success(false): outcome = .failure(DestinationError.verificationMismatch)
            case .failure(let error): outcome = .failure(error)
            }
            // A hung verify is not awaited: the claim waits for it in the background (below).
            operations.append(verified.finished)
        }

        switch outcome {
        case .success:
            try? box.change { job in
                job.status = .verified
                job.lastError = nil
                job.nextAttemptAt = nil
                job.resumeState = nil
            }
            setReachable(true)
            lastError = nil
            staging.releaseIfDone(original.localFile)
        case .failure(let error):
            if Task.isCancelled {
                // The engine is stopping, or uploads are paused: not a failure of the destination. The saved resume
                // state stays. The attempt counts: the object may be complete (stopped during its verify), so a purge of a deleted
                // asset must delete it (`Engine.mayHaveReached`).
                try? box.change { job in
                    job.status = .pending
                    job.attempts += 1
                }
            } else if error is JobCancelledError || isCancelledInCatalog(jobID) {
                // The asset was deleted during the upload: it stopped on purpose, not a destination error.
            } else if case DestinationError.notConnected = error {
                // The drive was taken out: no failure either. The loop waits for it, and the job goes on from its saved
                // resume state.
                try? box.change { job in
                    job.status = .pending
                    job.attempts += 1
                }
            } else if case DestinationError.takesNoFiles(let message) = error, let drive {
                // Every other file would get the same answer, until the user makes space or takes another drive.
                try? box.change { job in
                    job.status = .pending
                    job.attempts += 1
                    job.lastError = message
                }
                trouble = (drive.visit, .now + blockedRetry * 10, message)
            } else {
                record(error, box: box, file: file)
            }
        }
    }

    static let untrustedHostMessage = "Test the connection and trust the server's key first."

    // MARK: - Pause and delete

    /// Jobs this worker is still working on (also operations the watchdog gave up on that still run). The
    /// purge waits for these: an upload in flight could still create the object it would delete.
    func busyJobIDs() -> Set<Int64> { claims }

    private func isCancelledInCatalog(_ jobID: Int64) -> Bool {
        (try? catalog.jobStatus(id: jobID)) == .cancelled
    }

    private func releaseLater(_ jobID: Int64, after operations: [Task<Void, Never>]) {
        Task { [weak self] in
            for operation in operations { await operation.value }
            await self?.release(jobID)
        }
    }

    /// The destination moved and this job's staging file was already released.
    /// - The object is at the new place with the recorded checksum: verified again.
    /// - The verify fails, or the new place itself cannot be confirmed (`checkConnection`: the folder,
    ///   bucket or server root): nothing changes and the destination pauses.
    /// - The object is absent at a confirmed place and the original is not on this Mac: the row stays
    ///   (pending, attention), because nothing can be staged again yet.
    /// - Otherwise the row is retired (it keeps its key) and the asset is staged again under a new key.
    private func reverifyRelocated(_ job: UploadJob, box: JobBox, file: URL) async {
        guard let jobID = job.id else { return }
        let request = UploadRequest(
            localFile: file, key: job.remoteKey, byteCount: job.byteCount, sha256Hex: job.sha256Hex,
            crc64: job.crc64Unsigned)
        let destination = self.destination
        let verified = await Watchdog.run(
            timings, progressBased: false, limit: timings.overall(forBytes: job.byteCount)
        ) { mark in try await destination.verify(request, progress: { _ in mark.touch() }) }
        defer { releaseLater(jobID, after: [verified.finished]) }
        if Task.isCancelled { return }
        switch verified.result {
        case .success(true):
            try? box.change { j in
                j.status = .verified
                j.lastError = nil
                j.nextAttemptAt = nil
                j.resumeState = nil
            }
            setReachable(true)
            lastError = nil
        case .success(false):
            let isThere = await confirmReachable()
            if Task.isCancelled { return }
            guard isThere else { return blockUnreachableNewLocation() }
            // An editing copy has its own file on this Mac.
            if job.role != .editing, let assetID = job.assetID, let asset = try? catalog.asset(id: assetID),
               !(asset.localPath.map { FileManager.default.fileExists(atPath: $0) } ?? false) {
                let message = "\(asset.originalName): the original is not on this Mac, so it cannot be copied to the new location yet."
                try? box.change { j in
                    j.status = .pending
                    j.lastError = Catalog.relocatedMarker + message
                    j.nextAttemptAt = attentionDate
                }
                lastError = message
                return
            }
            try? catalog.retireJob(
                id: jobID, reason: "Retired: not at the new location; staged again under a new key.", now: clock())
            onJobsDropped()
        case .failure(DestinationError.notConnected):
            // The loop waits for the drive.
            return
        case .failure:
            blockUnreachableNewLocation()
        }
    }

    /// Confirms that the new place is really there, each time (no cache: a drive can be unmounted at any
    /// moment, and a wrong "absent" would retire rows). SFTP: `rootExists()`, which never creates the root
    /// (`checkConnection` would create a mistyped one). Local folders and S3: `checkConnection`, which only
    /// checks that the folder or bucket exists.
    private func confirmReachable() async -> Bool {
        let destination = self.destination
        let checked = await Watchdog.run(timings, progressBased: false) { _ -> Bool in
            if let sftp = destination as? any RootChecking { return try await sftp.rootExists() }
            try await destination.checkConnection()
            return true
        }
        if case .success(true) = checked.result {
            setReachable(true)
            return true
        }
        return false
    }

    /// Pauses the destination without touching any job: the new place is not there (an unmounted drive,
    /// a wrong path or bucket). The worker looks again after `blockedRetry`.
    private func blockUnreachableNewLocation() {
        let message = "\(settings.placeName) is not reachable at the new location."
        blocked = (until: .now + blockedRetry, reason: .destinationError(id: settings.id, message: message))
        setReachable(false)
        lastError = message
        onChange()
    }

    /// The most bytes a destination may move between two progress reports: S3 reports after each part
    /// (64 MiB, four in parallel); SFTP and local folders report at least every 4 MiB.
    private func progressStep(_ byteCount: Int64) -> Int64 {
        min(byteCount, settings.kind == .s3 ? 4 * (64 << 20) : 4 << 20)
    }

    private func release(_ jobID: Int64) {
        claims.remove(jobID)
    }

    private func record(_ error: any Error, box: JobBox, file: URL) {
        let message = Self.describe(error)
        switch Self.classify(error, localFile: file) {
        case .attention:
            try? box.change { Self.setAttention(&$0, "\(file.lastPathComponent): \(message)") }
            lastError = message
        case .mismatch:
            let count = Self.mismatchCount(box.job.lastError) + 1
            if count >= Self.maxMismatches {
                let place = settings.placeName.prefix(1).lowercased() + settings.placeName.dropFirst()
                try? box.change {
                    Self.setAttention(&$0, "\(file.lastPathComponent): \(place) rejected the checksum \(count) times")
                }
            } else {
                try? box.change { self.backOff(&$0, "\(Self.mismatchMarker)\(count)] \(message)") }
            }
            lastError = message
        case .retry(let unreachable):
            // A refused login is retried slowly too, but marked: the engine's health asks the user to check
            // the settings (`Catalog.JobTotals.authenticationFailures`).
            let recorded = Self.isAuthenticationFailure(error) ? Catalog.authenticationMarker + message : message
            try? box.change { self.backOff(&$0, recorded) }
            if unreachable { setReachable(false) }
            lastError = message
        }
    }

    private nonisolated func backOff(_ job: inout UploadJob, _ message: String) {
        job.status = .failed
        job.attempts += 1
        job.lastError = message
        job.nextAttemptAt = clock().addingTimeInterval(RetryPolicy.delay(attempt: job.attempts))
    }

    static func setAttention(_ job: inout UploadJob, _ message: String) {
        job.status = .failed
        job.attempts += 1
        job.lastError = message
        job.nextAttemptAt = attentionDate
    }

    static let mismatchMarker = "[checksum mismatch "

    static func mismatchCount(_ lastError: String?) -> Int {
        guard let lastError, lastError.hasPrefix(mismatchMarker) else { return 0 }
        let digits = lastError.dropFirst(mismatchMarker.count).prefix { $0.isNumber }
        return Int(digits) ?? 0
    }

    enum Failure: Equatable {
        /// Waits for the user: retrying cannot help.
        case attention
        /// The destination rejected the checksum: retry with back-off, at most `maxMismatches` times.
        case mismatch
        /// Retry with back-off.
        case retry(unreachable: Bool)
    }

    static func classify(_ error: any Error, localFile: URL) -> Failure {
        switch error {
        case DestinationError.remoteFileChanged, DestinationError.misconfigured, DestinationError.serverNotTrusted,
             DestinationError.serverKeyChanged:
            // Another object holds the key, a host key changed, or the settings are wrong.
            return .attention
        case DestinationError.verificationMismatch:
            return .mismatch
        case DestinationError.unreachable, DestinationError.authenticationFailed, is WatchdogError:
            return .retry(unreachable: true)
        case let cocoa as CocoaError where cocoa.filePath == localFile.path || cocoa.code == .fileReadNoSuchFile:
            return .attention
        default:
            return .retry(unreachable: false)
        }
    }

    static func isAuthenticationFailure(_ error: any Error) -> Bool {
        if case DestinationError.authenticationFailed = error { return true }
        return false
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case let watchdog as WatchdogError: watchdog.description
        case is CancellationError: "The upload was cancelled."
        default: error.localizedDescription
        }
    }
}
