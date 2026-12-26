import AppKit
import Synchronization
import Foundation
import ImageIO
import RollCore
import RollCrypto
import RollIngest
import RollSync
import UniformTypeIdentifiers

/// The real engine: imports cards into the library, backs every object up to each destination, and
/// deletes card files only through the clean-card gate. Runs in the app or in `RollHelper`.
public actor Engine: RollEngineAPI {
    public nonisolated let catalogPath: URL
    nonisolated let catalog: Catalog
    nonisolated let hub = EventHub()
    private nonisolated let clock: @Sendable () -> Date

    var config: EngineConfig
    private let keyVault: KeyVault
    private let factory: @Sendable (DestinationSettings, String?) -> any Destination
    private let watchCards: Bool
    private let hooks: EngineTestHooks
    private let staging: StagingStore
    private let pipeline: ImportPipeline
    let cache: CacheManager
    private let keysPresent: Flag
    private let policy: PowerNetworkPolicy
    private let stageLock = AsyncLock()
    /// Orders the AI edits that are added (`Engine+AIEdits.swift`).
    let aiEditLock = AsyncLock()
    /// Orders destination changes (save, test) against each other and against the steps that trust
    /// verified jobs to delete something (clean card, eviction).
    private let destinationsLock = AsyncLock()
    private var settingUpKeys = false
    /// Held while this engine may write: a second engine on the same folder fails to start.
    private let engineLock: EngineLock
    private var swept = false

    /// One destination instance per id, reused for every call (an SFTP instance limits its own connections).
    private var destinations: [String: any Destination]
    /// Destinations whose saved password the keychain refused to give (id → error). They get no upload worker
    /// and no delete until a read succeeds (`retryUnreadableSecrets`).
    private var unreadableSecrets: [String: String]
    /// When the drive of a place was last seen missing (the start of the engine counts too): waiting for it is no stall.
    private var driveAwayAt: [String: Date]
    private var workers: [String: UploadWorker] = [:]
    private var sessions: [String: CardSession] = [:] {
        didSet { sessionsRevision &+= 1 }
    }
    /// Sessions of cards that were removed (by card id), with no files. The user may take the card out
    /// during the backup: `importStatus` keeps counting its kept files, and the same card put back gets
    /// its kept, imported and skipped items again.
    private var removedSessions: [String: CardSession] = [:] {
        didSet { sessionsRevision &+= 1 }
    }
    /// Renders card photos for the import review (`Engine` answers only with its results).
    private let reviewRenderer = ReviewRenderer()
    private var importTask: Task<Void, Never>? { didSet { importRuns.set(importTask != nil) } }
    /// The same for code that is not on the actor: it reads or deletes a file of a card.
    nonisolated let importRuns = Flag(false)
    private var importProgress: ImportProgress?
    /// The id of the running import (a card id, or the id of an import of dropped files) and its cancel flag.
    private var runningImportID: String?
    private var importCancel = Flag(false)
    /// The imports of dropped files since the engine started, by id (`Engine+Import.swift`).
    private var fileImports: [String: FileImportSession] = [:]
    private var importAttention: String?
    private var stagingAttention: String?
    /// The disk of this Mac did not take which drives are not checked.
    private var saveAttention: String?
    /// When the disk last did not take the state.
    private var saveFailedAt: ContinuousClock.Instant?
    /// See `diskFacts`.
    var knownDisks: DiskFacts?
    /// Cards that are mounted but could not be read completely (card id → mount point and message).
    private var cardReadErrors: [String: (url: URL, message: String)] = [:]
    /// The search for the content of card files, by card id (`readContents`).
    private var contentChecks: [String: (cancel: Flag, task: Task<Void, Never>)] = [:]
    /// The cards that `ejectCard` takes out now: nobody opens a file of them, or the unmount fails.
    private var ejecting: Set<String> = []
    /// What was read of the cards for "delete all", by card id (`Engine+EmptyCard.swift`). It is not in the sessions: a change
    /// here is no change of a card.
    var cardContents: [String: CardContents] = [:]
    private var reconciling = 0
    private var reconcilesAgain = false
    private var wantsFirstCopy = false
    private var started = false
    private var maintenance: Task<Void, Never>?
    private var watcher: CardWatcher?
    private var activity: NSObjectProtocol?
    private var state: EngineState
    private var windowStart: Date
    private var lastStatus: EngineStatus?
    private var lastProgress: BackupProgress?
    /// The last `importStatus` of each card with kept files, to send an event when one changes.
    private var lastCardStatuses: [String: CardImportStatus] = [:]
    /// Counts catalog commits that touch assets, jobs or card files.
    private nonisolated let changes = ChangeCounter()
    private var cachedTotals: (count: UInt64, ids: [String], totals: Catalog.JobTotals)?
    private var cachedWindow: (count: UInt64, ids: [String], since: Date, window: Catalog.WindowTotals)?
    /// Changes with every change of a card session; the card counts are made again after one.
    private var sessionsRevision: UInt64 = 0
    private var lastCardCount: UInt64 = .max
    private var lastCardSessions: UInt64 = .max
    private var lastCardPlaces: [String] = []
    private var lastCardCountAt: Date = .distantPast
    private var lastHourly: Date = .distantPast
    /// When the daily purge of Recently Deleted last ran (`Engine+Delete`).
    private var lastPurgeRun: Date = .distantPast
    /// Uploads, changes and stops links (`Engine+Sharing.swift`), from `start` to `stop`.
    var shareRunner: ShareRunner?
    /// Waits until the next copy of the library data for the links (`Engine+ShareSnapshot.swift`).
    var shareSnapshotTask: Task<Void, Never>?
    /// Finds faces in the background and makes every change to people (see `Engine+Faces.swift`).
    let faces: FaceScanner
    /// Finds the photos that belong together (see `Engine+Groups.swift`).
    let groups: GroupScanner
    /// Makes the thumbnails of many edits (`saveEdits`).
    var thumbnailTask: Task<Void, Never>?
    /// What the recovery and the active Mac need between two calls (`Engine+Recovery.swift`).
    var recovery = RecoveryMemory()
    var space = SpaceMemory()
    nonisolated let localCopies: LocalCopies

    struct CardSession {
        var id: String
        var card: CameraCard
        var files: [CardMediaFile]
        /// Files on the card that are not imported (`CardScanner.otherFiles`).
        var otherFiles: [String] = []
        /// Items imported (or found already imported) in this session: `cleanCard` may delete these.
        var kept: Set<String> = []
        /// Items the user chose to keep in this session (relative path → quick key), imported or not
        /// yet. `importStatus` counts these, also after `cleanCard` removed them from the card.
        var requested: [String: String] = [:]
        /// Items the user skipped: never deleted.
        var skipped: Set<String> = []
        /// Edit recipes of photos in the review (relative path → recipe), in memory only. The import of the file
        /// saves its recipe as the asset's edit; a skip, a cancel or the end of the session drops it.
        var reviewRecipes: [String: EditRecipe] = [:]
        /// The files of cameras that write no serial number.
        var withoutSerial = SerialCheck.Known()
        var serial: String { card.cameraSerial ?? "" }
    }

    // MARK: - Init

    public init(
        config: EngineConfig,
        keyVault: KeyVault = KeyVault(),
        destinationFactory: (@Sendable (DestinationSettings, String?) -> any Destination)? = nil,
        clock: @escaping @Sendable () -> Date = Date.init,
        watchCards: Bool = true
    ) throws {
        var hooks = EngineTestHooks()
        hooks.faceModel = .live
        hooks.looksForGroups = true
        hooks.faceWatchNetwork = true
        hooks.copies = .live
        hooks.takesFolders = false
        try self.init(
            config: config, keyVault: keyVault, destinationFactory: destinationFactory, clock: clock,
            watchCards: watchCards, testHooks: hooks)
    }

    init(
        config: EngineConfig,
        keyVault: KeyVault,
        destinationFactory: (@Sendable (DestinationSettings, String?) -> any Destination)?,
        clock: @escaping @Sendable () -> Date,
        watchCards: Bool,
        testHooks: EngineTestHooks
    ) throws {
        var config = config
        let appSupport = config.appSupport
        let fm = FileManager.default
        try fm.createDirectory(at: config.appSupport, withIntermediateDirectories: true)
        // Before anything is opened or written: one engine per app-support folder, in any process.
        let engineLock = try EngineLock(url: config.engineLockURL)
        self.engineLock = engineLock
        for url in [config.stagingURL, config.thumbsURL, config.libraryRoot] {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
        }
        // A copy of the catalog as it is comes before any change to its tables. Without it, nothing is changed.
        let catalog = try Catalog(path: config.catalogURL, beforeMigration: { old in
            try SafetyCopies.write(old, in: appSupport, before: Catalog.schemaVersion)
        })
        self.catalog = catalog
        config = try Self.finishingRecovery(config, catalog: catalog)
        catalog.database.add(transactionObserver: changes, extent: .observerLifetime)
        self.catalogPath = config.catalogURL
        self.config = config
        self.keyVault = keyVault
        let volumes = testHooks.volumes
        self.factory = destinationFactory ?? { Engine.defaultDestination($0, $1, volumes: volumes) }
        self.clock = clock
        self.watchCards = watchCards
        self.hooks = testHooks
        let staging = StagingStore(directory: config.stagingURL, catalog: catalog, beforeEncrypt: testHooks.beforeEncrypt)
        self.staging = staging
        self.pipeline = ImportPipeline(
            catalog: catalog, libraryRoot: config.libraryRoot, thumbsRoot: config.thumbsURL, staging: staging,
            clock: clock, copySinkFactory: testHooks.copySinkFactory)
        self.cache = CacheManager(
            catalog: catalog, libraryRoot: config.libraryRoot, restoredRoot: config.restoredURL, clock: clock,
            freeBytes: testHooks.freeBytes ?? FreeSpace.bytes)
        self.localCopies = LocalCopies(
            catalog: catalog, appSupport: config.appSupport, maker: testHooks.copies ?? .live, clock: clock,
            build: testHooks.build ?? RollBuild.current, lock: AsyncLock(), freeBytes: testHooks.freeBytes ?? FreeSpace.bytes)
        let keys = Flag(!config.recipients.isEmpty)
        self.keysPresent = keys
        self.policy = testHooks.policyFactory?({ keys.isSet }) ?? PowerNetworkPolicy.live(keysPresent: { keys.isSet })
        policy.setUserPaused(config.uploadsPaused)
        let savedState = EngineState.load(from: config.stateURL)
        self.state = savedState ?? EngineState()
        let startedAt = clock()
        self.windowStart = startedAt
        let factory = self.factory
        var built: [String: any Destination] = [:]
        var unreadable: [String: String] = [:]
        for settings in config.destinations {
            switch Self.loadSecret(keyVault, testHooks, settings, mayAsk: false) {
            case .success(let secret):
                built[settings.id] = factory(settings, secret)
            case .failure(let error):
                built[settings.id] = factory(settings, nil)
                unreadable[settings.id] = "\(error)"
            }
        }
        let unchecked = savedState.map { $0.uncheckedDrives ?? [] } ?? config.destinations.map(\.id)
        for id in unchecked { (built[id] as? any PlaceThatComesAndGoes)?.leaveUnchecked() }
        self.destinations = built
        self.unreadableSecrets = unreadable
        self.driveAwayAt = Dictionary(
            config.destinations.filter { $0.volumeID != nil }.map { ($0.id, startedAt) }, uniquingKeysWith: { a, _ in a })
        let hub = self.hub
        self.faces = FaceScanner(
            catalog: catalog, appSupport: config.appSupport, thumbsRoot: config.thumbsURL, provider: testHooks.faceModel,
            batteryLow: testHooks.faceScanBatteryLow, detect: testHooks.faceDetector, retrySleep: testHooks.faceRetrySleep,
            watchNetwork: testHooks.faceWatchNetwork, onChange: { hub.emit(.assetsChanged) })
        self.groups = GroupScanner(
            catalog: catalog, thumbsRoot: config.thumbsURL, isOn: testHooks.looksForGroups,
            batteryLow: testHooks.groupScanBatteryLow, print: testHooks.photoPrint, onChange: { hub.emit(.assetsChanged) })
    }

    /// An external drive or a folder, SFTP (pinned to the recorded host key) or S3. The key pair of an S3 place with a
    /// delete lock must have no delete rights.
    static func defaultDestination(_ settings: DestinationSettings, _ secret: String?) -> any Destination {
        defaultDestination(settings, secret, volumes: MountedVolumes())
    }

    static func defaultDestination(
        _ settings: DestinationSettings, _ secret: String?, volumes: any VolumeFinding
    ) -> any Destination {
        switch settings.kind {
        case .local:
            if let volumeID = settings.volumeID {
                return DriveDestination(
                    id: settings.id, volumeID: volumeID, volumeName: settings.volumeName ?? "the drive",
                    folder: settings.path ?? "", volumes: volumes)
            }
            return LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path ?? "/nonexistent"))
        case .sftp:
            let port = settings.port ?? 23
            return SFTPDestination(
                id: settings.id,
                settings: SFTPSettings(
                    host: settings.host ?? "", sftpPort: port, sshPort: port, username: settings.username ?? "",
                    rootPath: settings.path ?? "roll", hostPublicKey: settings.hostKey,
                    verifiesByReading: settings.verifiesByReading ?? false),
                password: secret ?? "")
        case .s3:
            return S3Destination(
                id: settings.id,
                settings: S3Settings(
                    endpoint: settings.endpoint ?? "", region: settings.region ?? "", bucket: settings.bucket ?? "",
                    accessKeyID: settings.accessKeyID ?? "",
                    storageClass: settings.storageClass ?? DestinationSettings.defaultStorageClass,
                    refusesChecksums: settings.refusesChecksums ?? false, confirmsDeletes: !settings.needsDeleteKey),
                secretAccessKey: secret ?? "")
        }
    }

    /// The saved password of a destination: `.success(nil)` when none is saved, `.failure` when the keychain
    /// refused the read (the user chose Deny, or it needs the user and `mayAsk` is false). A refused read is never
    /// an empty password. The start reads with `mayAsk: false`, so a keychain dialog that nobody answers never
    /// keeps RollHelper from listening; "Try again" reads with `mayAsk: true`, and macOS asks.
    private static func loadSecret(
        _ vault: KeyVault, _ hooks: EngineTestHooks, _ settings: DestinationSettings, mayAsk: Bool
    ) -> Result<String?, any Error> {
        guard settings.kind != .local else { return .success(nil) }
        let account = secretAccount(settings.id)
        return Result {
            if let read = hooks.readSecret { return try read(account, mayAsk) }
            return mayAsk ? try vault.secret(account: account) : try vault.secretWithoutAsking(account: account)
        }
    }

    static func secretAccount(_ destinationID: String) -> String { "destination.\(destinationID)" }

    // MARK: - Life cycle

    /// Starts the upload workers, the hourly chores and (with `watchCards`) the card watcher.
    /// Calling it again does nothing.
    public func start() {
        guard !started else { return }
        started = true
        if !swept {
            // Before any worker, reconcile or import runs, so stale partial files from a killed process can go.
            // On the engine's executor, not the caller's (the app calls this from the main actor).
            swept = true
            EngineConfig.turnOffOldRule(at: config.configURL)
            sweepPartialFiles(under: config.libraryRoot)
            sweepPartialFiles(under: config.stagingURL)
            sweepPartialFiles(under: config.restoredURL)
            staging.sweep()
        }
        sweepRecoveryFiles()
        for settings in config.destinations { startWorker(settings) }
        maintenance = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(for: self.hooks.tick)
            }
        }
        if watchCards {
            let watcher = CardWatcher(
                onMount: { volume in Task { await self.handleMounted(volume) } },
                onUnmount: { url in Task { await self.handleUnmounted(url) } })
            watcher.start()
            self.watcher = watcher
            Task {
                for volume in CardWatcher.mountedVolumes() { await self.handleMounted(volume) }
            }
        }
        // No AI edit waits for its backup longer than the engine that held it.
        _ = try? catalog.releaseAIEdits(ids: nil)
        scheduleReconcile()
        let faces = self.faces, groups = self.groups
        Task { await faces.schedule() }
        Task { await groups.schedule() }
        startSharing()
    }

    /// Stops the workers, the chores and the watcher, waits for an import in progress to stop, and releases
    /// the engine lock (another engine may then open the folder; this one must not write again).
    public func stop() async {
        started = false
        watcher?.stop()
        watcher = nil
        maintenance?.cancel()
        maintenance = nil
        shareSnapshotTask?.cancel()
        shareSnapshotTask = nil
        importTask?.cancel()
        // First, and at once: launchd waits only for a time (`ExitTimeOut` in the helper's plist), so no video encode waits
        // for the end of another one.
        async let spaceEnds: Void = stopSpaceWork()
        async let fillInEnds: Void = stopFillIn()
        async let sharingEnds: Void = stopSharing()
        _ = await (spaceEnds, fillInEnds, sharingEnds)
        while let task = importTask { await task.value; if importTask == task { importTask = nil } }
        await stopSpaceWork()
        await stopRecovery()
        await stopUploadWorkers()
        if let activity { policy.endActivity(activity); self.activity = nil }
        await stopThumbnailWork()
        await faces.stop()
        await groups.stop()
        engineLock.release()
    }

    private func startWorker(_ settings: DestinationSettings) {
        // Never upload with an empty password: the server would count it as a refused login.
        guard unreadableSecrets[settings.id] == nil, let destination = destinations[settings.id] else { return }
        // A catalog that is being replaced, or one that belongs to another Mac, uploads nothing.
        guard !recovery.isLoading, !isMovedFromAnotherMac else { return }
        let worker = UploadWorker(
            settings: settings, destination: destination, catalog: catalog, staging: staging, policy: policy,
            clock: clock, timings: hooks.watchdog, lanes: UploadWorker.laneCount(settings, among: config.destinations),
            idlePoll: hooks.idlePoll, blockedRetry: hooks.blockedRetry,
            onChange: {},
            dailyRecipient: { [weak self] in await self?.currentDailyRecipient() },
            onJobsDropped: { [weak self] in Task { await self?.restageAfterDroppedJobs() } },
            mayUploadLibraryData: { [weak self] job in
                guard let self else { return .wait(UploadWorker.shortWait) }
                return job.role == .snapshot ? await self.mayUploadCatalogCopy()
                    : await self.mayUploadInformation(job.remoteKey, to: job.destinationID)
            },
            saveChecks: { [weak self] in await self?.saveUncheckedDrives() })
        workers[settings.id] = worker
        Task { await worker.start() }
    }

    /// The destination ids that have a worker now (tests: one worker per id).
    func workerIDsForTesting() -> [String] { workers.keys.sorted() }

    private func restageAfterDroppedJobs() {
        scheduleReconcile()
    }

    /// Runs `body` with `destinationsLock` held.
    private func withDestinationsLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await destinationsLock.lock()
        do {
            let value = try await body()
            await destinationsLock.unlock()
            return value
        } catch {
            await destinationsLock.unlock()
            throw error
        }
    }

    private func wakeWorkers() {
        for worker in workers.values { worker.wake() }
    }

    private var destinationIDs: [String] { config.destinations.map(\.id) }

    private func recipients() throws -> [AgeRecipient] {
        try config.recipients.map(AgeRecipient.init(bech32:))
    }

    private func saveConfig() throws {
        try config.save(to: config.configURL)
        keysPresent.set(!config.recipients.isEmpty)
    }

    // MARK: - Events

    public nonisolated func events() -> AsyncStream<EngineEvent> { hub.stream() }

    // MARK: - Cards

    public func handleMountedForTesting(_ v: MountedVolume) async {
        await handleMounted(v)
    }

    func handleMounted(_ volume: MountedVolume) async {
        if let place = backupPlace(on: volume) {
            // The user connected a backup drive: its copies go on, and what was deleted meanwhile goes from it.
            driveAwayAt[place.id] = clock()
            drive(id: place.id)?.startVisit()
            workers[place.id]?.wake()
            _ = try? await purgeDeleted(ids: [])
            return publish(force: true)
        }
        let allowed = Set(config.allowedCameraModels)
        let found = await Task.detached { () -> (CameraCard, Result<([CardMediaFile], [String]), any Error>)? in
            guard let card = CardIdentifier.identify(volume, allowedModels: allowed) else { return nil }
            return (card, Result { (try CardScanner.scan(card), try CardScanner.otherFiles(card)) })
        }.value
        guard let (card, scanned) = found else { return }
        let id = Self.cardID(volume)
        let files: [CardMediaFile]
        let others: [String]
        switch scanned {
        case .success(let result):
            (files, others) = result
            cardReadErrors[id] = nil
        case .failure(let error):
            // A camera card that cannot be read completely is reported, never silently ignored.
            cardReadErrors[id] = (
                volume.url.standardizedFileURL,
                "The card \(volume.name) could not be read: \(error.localizedDescription) "
                    + "Nothing on it was deleted. Take it out and insert it again.")
            publish(force: true)
            return
        }
        var session = sessions[id] ?? removedSessions.removeValue(forKey: id) ?? CardSession(id: id, card: card, files: files)
        session.card = card
        session.files = files
        session.otherFiles = others
        session.withoutSerial.cardInserted()
        sessions[id] = session
        cardContents[id, default: CardContents()].cardInserted(files)
        hub.emit(.cardInserted(summary(session)))
        publish(force: true)
        checkContent(cardID: id)
    }

    /// Reads the files without a serial number whose key is known, and marks the ones that are in the library. Until
    /// then they count as new.
    private func checkContent(cardID id: String) {
        contentChecks.removeValue(forKey: id)?.cancel.set(true)
        readContents(of: (sessions[id]?.files ?? []).filter { !$0.hasSerial }, cardID: id)
    }

    /// Reads card files in the background, one after the other. An import goes first: it reads the same card, and finds the
    /// same out for its files. A read stops when an import starts, and begins again after it.
    ///
    /// `unread`: "delete all" waits for the content of these files (`countCard`). It starts nothing while a search runs: the
    /// app asks for the status again when that one ends.
    func readContents(of files: [CardMediaFile], cardID id: String, unread: Bool = false) {
        guard !files.isEmpty, contentChecks[id] == nil, !ejecting.contains(id) else { return }
        let catalog = self.catalog
        let importRuns = self.importRuns
        let willRead = hooks.willReadCardFile
        let cancel = Flag(false)
        let task = Task { [weak self] in
            // The counts change with every file; the app hears of it once a second and at the end.
            let throttle = Throttle(interval: 1)
            var readAny = false
            var rest = files[...]
            while let file = rest.first {
                await self?.waitForImport()
                guard let session = await self?.cardSession(id) else { return }
                let kept = await self?.cardContents[id]?[file]
                let look = await Task.detached(priority: .utility) {
                    Result {
                        try CardLook(
                            file, session: session, catalog: catalog, unread: unread, kept: kept, willRead: willRead,
                            isCancelled: { cancel.isSet || importRuns.isSet })
                    }
                }.value
                if cancel.isSet { return }
                if case .failure(let error) = look, error is CancellationError { continue }
                rest.removeFirst()
                guard let look = try? look.get(), let content = look.content else { continue }
                readAny = true
                await self?.contentRead(content, of: file, cardID: id)
                if let known = look.assetID {
                    await self?.contentFound(file.relativePath, assetID: known, cardID: id, emit: throttle.allow())
                }
            }
            await self?.contentCheckEnded(cardID: id, cancel, tellsApp: readAny || !unread)
        }
        contentChecks[id] = (cancel, task)
    }

    private func contentRead(_ content: CardContents.Content, of file: CardMediaFile, cardID: String) {
        cardContents[cardID, default: CardContents()][file] = content
    }

    private func contentCheckEnded(cardID: String, _ cancel: Flag, tellsApp: Bool) {
        guard contentChecks[cardID]?.cancel === cancel else { return }
        contentChecks[cardID] = nil
        if tellsApp { sendSummary(cardID: cardID) }
    }

    private func contentFound(_ path: String, assetID: Int64, cardID: String, emit: Bool) {
        sessions[cardID]?.withoutSerial.found(path, assetID: assetID)
        if emit { sendSummary(cardID: cardID) }
    }

    private func sendSummary(cardID: String) {
        if let session = sessions[cardID] { hub.emit(.cardInserted(summary(session))) }
    }

    /// Stops the search on a card and returns when no file of it is open any more.
    private func stopContentCheck(cardID: String) async {
        guard let check = contentChecks.removeValue(forKey: cardID) else { return }
        check.cancel.set(true)
        await check.task.value
    }

    func handleUnmounted(_ url: URL) {
        // A worker whose drive is gone says so at once.
        for place in config.destinations where place.volumeID != nil { workers[place.id]?.wake() }
        let unmounted = url.standardizedFileURL
        let before = cardReadErrors.count
        cardReadErrors = cardReadErrors.filter { $0.value.url != unmounted }
        if cardReadErrors.count != before { publish(force: true) }
        let gone = sessions.values.filter { $0.card.volume.url.standardizedFileURL == url.standardizedFileURL }
        for session in gone {
            contentChecks.removeValue(forKey: session.id)?.cancel.set(true)
            sessions[session.id] = nil
            var removed = session
            removed.files = []
            removed.reviewRecipes = [:]
            removedSessions[session.id] = removed
            hub.emit(.cardRemoved(id: session.id))
        }
        if !gone.isEmpty { Task { await reviewRenderer.close() } }
    }

    static func cardID(_ volume: MountedVolume) -> String { volume.cardID }

    /// The photo of a file that is not new: it is in the library, or the user deleted it.
    private nonisolated func knownAsset(_ file: CardMediaFile, session: CardSession) -> Int64? {
        guard file.hasSerial else { return session.withoutSerial.inLibrary[file.relativePath] }
        guard let known = try? catalog.cardFile(cameraSerial: session.serial, quickKey: file.quickKey) else { return nil }
        // A photo that waits for its file is not here: this card can bring it back.
        return known.assetID.flatMap { (try? catalog.isWaitingForFile(assetID: $0)) != true ? $0 : nil }
    }

    private nonisolated func deletedPhoto(_ assetID: Int64) -> DeletedPhoto? {
        guard let asset = try? catalog.asset(id: assetID) else { return nil }
        return asset.purgedAt != nil ? .forGood : asset.deletedAt != nil ? .inRecentlyDeleted : nil
    }

    private func summary(_ session: CardSession) -> CardSummary {
        var newCount = 0
        var newBytes: Int64 = 0
        var imported = 0
        var deleted = 0
        for file in session.files {
            if let assetID = knownAsset(file, session: session) {
                imported += 1
                if deletedPhoto(assetID) != nil { deleted += 1 }
            } else {
                newCount += 1
                newBytes += file.byteSize
            }
        }
        return CardSummary(
            id: session.id, volumeName: session.card.volume.name, cameraModel: session.card.cameraModel,
            cameraSerial: session.card.cameraSerial, newCount: newCount, newBytes: newBytes,
            alreadyBackedUpCount: imported, otherFileCount: session.otherFiles.count, deletedCount: deleted)
    }

    public func cards() async -> [CardSummary] {
        sessions.values.sorted { $0.id < $1.id }.map(summary)
    }

    public func reviewItems(cardID: String) async throws -> [ReviewItem] {
        guard let session = sessions[cardID] else { throw EngineError.unknownCard(cardID) }
        return session.files.map { file in
            let known = knownAsset(file, session: session)
            return ReviewItem(
                id: file.relativePath, fileName: file.url.lastPathComponent, kind: file.kind,
                captureDate: file.captureDate, byteSize: file.byteSize,
                alreadyBackedUp: known != nil, deleted: known.flatMap(deletedPhoto))
        }
    }

    public func reviewThumbnail(cardID: String, itemID: String, maxPixel: Int) async throws -> Data? {
        guard let session = sessions[cardID] else { throw EngineError.unknownCard(cardID) }
        guard let file = session.files.first(where: { $0.relativePath == itemID }) else {
            throw EngineError.unknownItem(itemID)
        }
        let tier = ThumbTier.allCases.first { $0.rawValue >= maxPixel } ?? .preview
        var edited: Data?
        if file.kind == .photo, let recipe = session.reviewRecipes[itemID] {
            edited = try? await Thumbnailer.thumbnails(for: file.url, kind: .photo, tiers: [tier], recipe: recipe)[tier]
        }
        let plain = edited == nil
            ? try await Thumbnailer.thumbnails(for: file.url, kind: file.kind, tiers: [tier])[tier] : nil
        guard let data = edited ?? plain else { return nil }
        return tier.rawValue == maxPixel ? data : Self.downscaledJPEG(data, maxPixel: maxPixel) ?? data
    }

    // MARK: - Edits in the import review

    /// The card file of a photo in the review.
    private func reviewPhoto(cardID: String, itemID: String) throws -> CardMediaFile {
        guard let session = sessions[cardID] else { throw EngineError.unknownCard(cardID) }
        guard let file = session.files.first(where: { $0.relativePath == itemID }) else {
            throw EngineError.unknownItem(itemID)
        }
        guard file.kind == .photo else { throw EditError.notAPhoto(file.url.lastPathComponent) }
        return file
    }

    public func reviewRecipe(cardID: String, itemID: String) async throws -> EditRecipe? {
        _ = try reviewPhoto(cardID: cardID, itemID: itemID)
        return sessions[cardID]?.reviewRecipes[itemID]
    }

    public func saveReviewRecipe(cardID: String, itemID: String, recipe: EditRecipe) async throws {
        _ = try reviewPhoto(cardID: cardID, itemID: itemID)
        sessions[cardID]?.reviewRecipes[itemID] = recipe.isIdentity ? nil : recipe
    }

    public func reviewEditSource(cardID: String, itemID: String) async throws -> EditSourceInfo {
        let file = try reviewPhoto(cardID: cardID, itemID: itemID)
        return try await reviewRenderer.open(key: file.url.path) { try Data(contentsOf: file.url) }
    }

    public func renderReviewItem(
        cardID: String, itemID: String, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool
    ) async throws -> Data {
        let file = try reviewPhoto(cardID: cardID, itemID: itemID)
        return try await reviewRenderer.render(
            key: file.url.path, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame
        ) { try Data(contentsOf: file.url) }
    }

    static func downscaledJPEG(_ data: Data, maxPixel: Int) -> Data? {
        guard maxPixel > 0, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                  kCGImageSourceCreateThumbnailWithTransform: true,
              ] as CFDictionary)
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    // MARK: - Import

    public func startImport(cardID: String, decisions: [ReviewDecision]) async throws {
        try requireChangesAllowed()
        guard var session = sessions[cardID] else { throw EngineError.unknownCard(cardID) }
        guard importTask == nil else { throw EngineError.importInProgress }
        let byID = Dictionary(decisions.map { ($0.itemID, $0) }, uniquingKeysWith: { _, last in last })
        for id in byID.keys where !session.files.contains(where: { $0.relativePath == id }) {
            throw EngineError.unknownItem(id)
        }
        let kept = session.files.filter { byID[$0.relativePath]?.keep == true }
        for decision in byID.values {
            if decision.keep { session.skipped.remove(decision.itemID) } else { session.skipped.insert(decision.itemID) }
            if !decision.keep {
                session.requested[decision.itemID] = nil
                session.reviewRecipes[decision.itemID] = nil
            }
        }
        for file in kept {
            session.requested[file.relativePath] = file.quickKey
            session.withoutSerial.keep(file)
        }
        sessions[cardID] = session
        importAttention = nil
        let progress = ImportProgress(
            cardID: cardID, copied: 0, total: kept.count, bytesCopied: 0,
            bytesTotal: kept.reduce(0) { $0 + $1.byteSize }, currentFile: kept.first?.url.lastPathComponent)
        importProgress = progress
        hub.emit(.importProgress(progress))
        let collections = kept.map { byID[$0.relativePath]?.collections ?? [] }
        runningImportID = cardID
        importCancel = Flag(false)
        importTask = Task { await self.runImport(importID: cardID, files: kept, collections: collections, card: true) }
    }

    /// Waits until the import in progress (and its snapshot) is done.
    func waitForImport() async {
        while let task = importTask { await task.value }
    }

    // MARK: - Import cancel and drag-in

    /// Sets the running import's cancel flag and waits until the import stopped. The copier sees the flag at its
    /// next 8 MiB block (or before its rename), throws away the partial file and the import ends there.
    public func cancelImport(importID: String) async throws {
        guard runningImportID == importID, let task = importTask else { return }
        importCancel.set(true)
        await task.value
    }

    /// True once `cancelImport` asked the current (or last) import to stop (tests).
    func importCancelRequestedForTesting() -> Bool { importCancel.isSet }

    public func startFileImport(urls: [URL]) async throws -> String {
        try requireChangesAllowed()
        guard importTask == nil else { throw EngineError.importInProgress }
        let found = await Task.detached(priority: .userInitiated) { DroppedFiles.collect(urls) }.value
        // Checked again after the await: another import may have started meanwhile.
        try requireChangesAllowed()
        guard importTask == nil else { throw EngineError.importInProgress }
        guard !found.files.isEmpty else {
            // Unreadable items are named first: "no photos or videos" would hide the real cause.
            if found.unreadable > 0 { throw EngineError.unreadableDrop(found.unreadable) }
            throw EngineError.noSupportedFiles(found.unsupported)
        }
        let id = "files-" + UUID().uuidString.lowercased()
        fileImports[id] = FileImportSession(total: found.files.count, unsupported: found.unsupported)
        importAttention = nil
        let progress = ImportProgress(
            cardID: id, copied: 0, total: found.files.count, bytesCopied: 0,
            bytesTotal: found.files.reduce(0) { $0 + $1.byteSize }, currentFile: found.files.first?.url.lastPathComponent,
            unsupported: found.unsupported, unreadable: found.unreadable)
        importProgress = progress
        hub.emit(.importProgress(progress))
        runningImportID = id
        importCancel = Flag(false)
        let files = found.files
        importTask = Task {
            await self.runImport(
                importID: id, files: files, collections: Array(repeating: [], count: files.count), card: false)
        }
        return id
    }

    /// Imports `files` one by one: from the card of the session `importID` (`card`), or dropped files (the file
    /// import `importID`). A cancel (`cancelImport`) stops the copy in progress and leaves every file after it out:
    /// those get no asset and no jobs, and a card's kept list forgets them, so they stay new on the card.
    private func runImport(importID: String, files: [CardMediaFile], collections: [[String]], card: Bool) async {
        let serial = sessions[importID]?.serial
        guard !card || serial != nil else { importTask = nil; runningImportID = nil; return }
        var failures: [(name: String, error: any Error)] = []
        var diskFull = false
        var importedAny = false
        var cancelled = false
        var bytesBefore: Int64 = 0
        /// Files done: in Roll (new or already there) or failed.
        var processed = 0
        /// Files that are in Roll now, new or already there. The user may format the card after "all photos are in", so
        /// this counts what came in, and never all files less the known failures: a full disk stops the loop early.
        var succeeded = 0
        var duplicates = 0
        /// Of `duplicates`: photos that the user deleted.
        var deleted: [DeletedPhoto: Int] = [:]
        let hub = self.hub
        let cancel = importCancel
        let isCancelled: @Sendable () -> Bool = { cancel.isSet }
        for (index, file) in files.enumerated() {
            if Task.isCancelled { break }
            if cancel.isSet { cancelled = true; break }
            var progress = importProgress ?? ImportProgress(
                cardID: importID, copied: index, total: files.count, bytesCopied: bytesBefore, bytesTotal: 0,
                currentFile: nil)
            progress.copied = index
            progress.bytesCopied = bytesBefore
            progress.currentFile = file.url.lastPathComponent
            progress.duplicates = duplicates
            progress.inRecentlyDeleted = deleted[.inRecentlyDeleted] ?? 0
            progress.deletedForGood = deleted[.forGood] ?? 0
            importProgress = progress
            hub.emit(.importProgress(progress))
            let base = progress
            let throttle = Throttle(interval: 0.25)
            let report: @Sendable (Int64) -> Void = { bytes in
                guard throttle.allow() else { return }
                var p = base
                p.bytesCopied = base.bytesCopied + bytes
                hub.emit(.importProgress(p))
            }
            do {
                let outcome: ImportPipeline.Outcome
                if let serial {
                    let recipe = sessions[importID]?.reviewRecipes[file.relativePath]
                    outcome = try await pipeline.importItem(
                        file, cameraSerial: serial, collections: collections[index], recipe: recipe, progress: report,
                        isCancelled: isCancelled)
                    // The recipe is the asset's edit now. A file that was already in Roll keeps its own edit.
                    let latest = sessions[importID]?.reviewRecipes.removeValue(forKey: file.relativePath)
                    if case .imported(let assetID) = outcome, sessions[importID] != nil, latest != recipe {
                        // The recipe changed while the file was copied.
                        try? await saveEdit(assetID: assetID, recipe: latest ?? EditRecipe())
                    }
                    // A card taken out during the import keeps its session in `removedSessions`.
                    if sessions[importID] != nil {
                        sessions[importID]?.kept.insert(file.relativePath)
                        sessions[importID]?.withoutSerial.imported(file, assetID: outcome.assetID)
                    } else {
                        removedSessions[importID]?.kept.insert(file.relativePath)
                        removedSessions[importID]?.withoutSerial.imported(file, assetID: outcome.assetID)
                    }
                } else {
                    outcome = try await pipeline.importFile(file, progress: report, isCancelled: isCancelled)
                    if let assetID = outcome.newOnThisMac {
                        fileImports[importID]?.assetIDs.append(assetID)
                    } else {
                        duplicates += 1
                        if let place = deletedPhoto(outcome.assetID) { deleted[place, default: 0] += 1 }
                    }
                }
                succeeded += 1
                if let assetID = outcome.newOnThisMac {
                    importedAny = true
                    await stageNewAsset(assetID)
                }
            } catch is CancellationError {
                // The copy in progress was abandoned and its partial file removed: this file is not imported.
                cancelled = true
                break
            } catch {
                if ImportPipeline.isDiskFull(error) {
                    diskFull = true
                    failures.append((file.url.lastPathComponent, error))
                    break
                }
                failures.append((file.url.lastPathComponent, error))
            }
            bytesBefore += file.byteSize
            processed = index + 1
            fileImports[importID]?.done = processed
        }
        fileImports[importID]?.duplicates = duplicates
        fileImports[importID]?.running = false

        if cancelled, card {
            // Files that did not become assets are not imported: the card status stops counting them as kept.
            let kept = (sessions[importID] ?? removedSessions[importID])?.kept ?? []
            for file in files {
                guard !kept.contains(file.relativePath) else { continue }
                sessions[importID]?.requested[file.relativePath] = nil
                sessions[importID]?.reviewRecipes[file.relativePath] = nil
                removedSessions[importID]?.requested[file.relativePath] = nil
            }
        }

        if diskFull {
            importAttention = "The Mac disk is full. \(files.count - succeeded) of \(files.count) files were not imported. "
                + (card ? "The card is untouched. " : "") + "Free some space and import again."
        } else if let first = failures.first {
            let cardGone = card && failures.contains { ImportPipeline.isSourceGone($0.error) }
            importAttention = cardGone
                ? "The card was removed or could not be read. \(failures.count) files were not imported."
                : "\(failures.count) files were not imported. \(first.name): \(first.error.localizedDescription)"
        }
        // The new count of the card first: the app compares it with the photos that the user left out.
        if card, let session = sessions[importID] { hub.emit(.cardInserted(summary(session))) }
        if var done = importProgress {
            if cancelled {
                // Only the files done before the cancel are part of this import now.
                done.total = processed
                done.bytesTotal = bytesBefore
            }
            done.copied = succeeded
            done.bytesCopied = done.bytesTotal
            done.currentFile = nil
            done.duplicates = duplicates
            done.inRecentlyDeleted = deleted[.inRecentlyDeleted] ?? 0
            done.deletedForGood = deleted[.forGood] ?? 0
            done.finished = true
            done.cancelled = cancelled
            hub.emit(.importProgress(done))
        }
        importProgress = nil
        runningImportID = nil
        if importedAny { await runCatalogBackupQuietly() }
        if importedAny {
            await faces.schedule()
            await groups.schedule()
        }
        if importedAny { tendLibrarySoon() }
        wakeWorkers()
        hub.emit(.assetsChanged)
        publish(force: true)
        importTask = nil
    }

    private func stageNewAsset(_ assetID: Int64) async {
        // A place that can already have the photo is looked through first; the reconcile after that stages it there.
        let unlisted = unlistedPlaces
        if !unlisted.isEmpty { scheduleReconcile() }
        let ids = destinationIDs.filter { !unlisted.contains($0) }
        guard let recipients = try? recipients(), !recipients.isEmpty, !ids.isEmpty else { return }
        let pipeline = self.pipeline
        do {
            try await stageLock.withLock { try pipeline.stage(assetID: assetID, recipients: recipients, destinationIDs: ids) }
            wakeWorkers()
        } catch {
            stagingAttention = error.localizedDescription
        }
    }

    // MARK: - Reconcile

    /// Makes sure every asset has its jobs on every destination, and every destination has the wrapped
    /// daily key: after keys are set up, a destination is added, or a crash between the catalog row and
    /// its jobs.
    ///
    /// A place that was connected later can have the photos already. Until its list is known, it gets none, and the other
    /// places do not wait for it.
    func reconcile() async {
        await stageForListedPlaces()
        if await checkNewPlaces() { await stageForListedPlaces() }
    }

    private func stageForListedPlaces() async {
        guard !recovery.isLoading, !isMovedFromAnotherMac else { return }
        guard let recipients = try? recipients(), !recipients.isEmpty, !config.destinations.isEmpty else { return }
        let unlisted = unlistedPlaces
        let ids = destinationIDs.filter { !unlisted.contains($0) }
        guard !ids.isEmpty else { return }
        let catalog = self.catalog
        let pipeline = self.pipeline
        let staging = self.staging
        let wrapped = config.wrappedKeys().first
        let wrappedKey = wrapped?.file ?? config.wrappedKeyURL
        let keyName = KeyObjects.passphraseCopy(recipient: config.recipients[0], number: wrapped?.number ?? 1)
        let now = clock()
        let failures: [String] = await stageLock.withLock {
            var failures: [String] = []
            var missing = Set<Int64>()
            for id in ids { missing.formUnion((try? catalog.assetIDsMissingJobs(destinationID: id)) ?? []) }
            for assetID in missing.sorted() {
                do {
                    try pipeline.stage(assetID: assetID, recipients: recipients, destinationIDs: ids)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            if FileManager.default.fileExists(atPath: wrappedKey.path) {
                let lacking = ids.filter { id in
                    !((try? catalog.keyJobs(destinationID: id)) ?? []).contains { $0.remoteKey == keyName }
                }
                if !lacking.isEmpty {
                    do {
                        try staging.enqueueObject(
                            file: wrappedKey, role: .key, key: keyName, destinationIDs: lacking, now: now)
                    } catch {
                        failures.append(error.localizedDescription)
                    }
                }
            }
            return failures
        }
        stagingAttention = failures.isEmpty ? nil
            : failures.count == 1 ? failures[0]
            : "\(failures.count) files could not be prepared for backup. \(failures[0])"
        wakeWorkers()
    }

    // MARK: - Snapshots

    /// Takes an encrypted catalog snapshot and enqueues it on every destination.
    func runCatalogBackup() async throws {
        let catalog = self.catalog
        let fingerprint = await Task.detached { try? catalog.snapshotFingerprint() }.value
        guard mayMakeCatalogCopies else { return }
        ensureLibraryRow()
        let backup = CatalogBackup(catalog: catalog, staging: staging, clock: clock)
        let recipients = try recipients()
        let ids = destinationIDs
        if let at = try await stageLock.withLock({ try backup.run(recipients: recipients, destinationIDs: ids) }) {
            state.lastSnapshotRun = at
            state.snapshotFingerprint = fingerprint
            state.save(to: config.stateURL)
        }
        wakeWorkers()
    }

    @discardableResult
    private func runCatalogBackupQuietly() async -> Bool {
        do {
            try await runCatalogBackup()
            return true
        } catch {
            stagingAttention = "The catalog snapshot failed: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Cleaning and ejecting

    public func cleanCard(cardID: String, includeOlderBackedUp: Bool) async throws -> CleanResult {
        try await withDestinationsLock {
            try await cleanCardLocked(cardID: cardID, includeOlderBackedUp: includeOlderBackedUp)
        }
    }

    private func cleanCardLocked(cardID: String, includeOlderBackedUp: Bool) async throws -> CleanResult {
        guard let session = sessions[cardID] else { throw EngineError.unknownCard(cardID) }
        guard importTask == nil else { throw EngineError.importInProgress }
        let card = session.card
        let files = try await Task.detached { try CardScanner.scan(card) }.value
        guard let session = sessions[cardID] else { throw EngineError.unknownCard(cardID) }
        let serial = session.serial
        let skipped = files.filter { session.skipped.contains($0.relativePath) && !session.kept.contains($0.relativePath) }
        let candidates = files.filter { file in
            if session.skipped.contains(file.relativePath) && !session.kept.contains(file.relativePath) { return false }
            if session.kept.contains(file.relativePath) { return true }
            return includeOlderBackedUp && knownAsset(file, session: session) != nil
        }
        var deleted = 0
        for file in candidates where await cleanIfSafe(file, cameraSerial: serial) == .deleted { deleted += 1 }
        let refused = candidates.count - deleted
        var otherFiles = sessions[cardID]?.otherFiles.count ?? 0
        if var updated = sessions[cardID] {
            let rescanned = try? await Task.detached { (try CardScanner.scan(card), try CardScanner.otherFiles(card)) }.value
            if let (files, others) = rescanned {
                updated.files = files
                updated.otherFiles = others
            }
            otherFiles = updated.otherFiles.count
            if sessions[cardID] != nil { sessions[cardID] = updated }
            hub.emit(.cardInserted(summary(updated)))
        }
        return CleanResult(deleted: deleted, refused: refused, skippedNotKept: skipped.count, otherFiles: otherFiles)
    }

    enum CleanOutcome {
        case deleted
        /// It did not pass `CardCleanGate`.
        case refused
        /// It passed, but the card did not let it go.
        case failed
    }

    /// Checks one card file (catalog, then a fresh hash of the card file, then the catalog again) and deletes it right
    /// away, with no await between the check and the delete. The caller holds `destinationsLock`.
    /// `found`: see `CardCleanGate.passesCatalogChecks`.
    func cleanIfSafe(_ file: CardMediaFile, cameraSerial serial: String, found: Int64? = nil) async -> CleanOutcome {
        let drives = self.drives
        let catalog = self.catalog
        let counts = hooks.answersCount
        let now = clock()
        // Its original left this Mac: the places say themselves that they have it.
        var answered: ContinuousClock.Instant?
        if let assetID = CardCleanGate.assetOnlyInBackup(file, cameraSerial: serial, catalog: catalog, found: found) {
            answered = await confirmedInBackup(assetID: assetID)
        }
        // Read after the last await. Destination changes wait for `destinationsLock`.
        let ids = confirmedIDs
        return await Task.detached {
            let ok = (try? CardCleanGate.isDeletable(
                file, cameraSerial: serial, catalog: catalog, destinationIDs: ids, found: found,
                confirmed: { asset in answered.map { .now - $0 < counts(asset.byteSize) } ?? false })) ?? false
            // A drive that came back meanwhile proves nothing until its files were looked at.
            guard ok, file.isOnCard, !drives.contains(where: \.needsCheck) else { return .refused }
            guard (try? FileManager.default.removeItem(at: file.url)) != nil else { return .failed }
            // The key of a file without a serial number can be that of another photo.
            if let known = try? catalog.cardFile(cameraSerial: serial, quickKey: file.quickKey), let id = known.id,
               found == nil || known.assetID == found {
                try? catalog.noteCleaned(cardFileIDs: [id], at: now)
            }
            return .deleted
        }.value
    }

    public func ejectCard(cardID: String) async throws {
        guard let session = sessions[cardID] else { throw EngineError.unknownCard(cardID) }
        guard importTask == nil else { throw EngineError.importInProgress }
        let url = session.card.volume.url
        let unmount = hooks.unmountCard ?? { try NSWorkspace.shared.unmountAndEjectDevice(at: $0) }
        ejecting.insert(cardID)
        await stopContentCheck(cardID: cardID)
        do {
            try await Task.detached { try unmount(url) }.value
            ejecting.remove(cardID)
        } catch {
            ejecting.remove(cardID)
            checkContent(cardID: cardID)
            // The app had no numbers for "delete all" meanwhile. This starts the reading for them.
            _ = await countCard(cardID)
            throw EngineError.ejectFailed(error.localizedDescription)
        }
        if var removed = sessions.removeValue(forKey: cardID) {
            removed.files = []
            removed.reviewRecipes = [:]
            removedSessions[cardID] = removed
        }
        await reviewRenderer.close()
        hub.emit(.cardRemoved(id: cardID))
    }

    // MARK: - Library

    public func addToCollection(assetIDs: [Int64], name: String) async throws {
        try requireChangesAllowed()
        try catalog.addAssets(assetIDs, toCollection: name)
        hub.emit(.assetsChanged)
    }

    public func removeFromCollection(assetIDs: [Int64], name: String, deletingIfEmpty: Bool) async throws {
        try requireChangesAllowed()
        try catalog.removeAssets(assetIDs, fromCollection: name, deletingIfEmpty: deletingIfEmpty)
        hub.emit(.assetsChanged)
    }

    /// A name another person has (ignoring case) merges this person into that one.
    public func renamePerson(id: Int64, name: String) async throws {
        try requireChangesAllowed()
        try await faces.renamePerson(id: id, name: name)
        hub.emit(.assetsChanged)
    }

    public func originalURL(assetID: Int64) async throws -> URL {
        // First: from here on the space rule leaves it alone.
        await noteUse(assetIDs: [assetID])
        let url = try await resolveOriginal(assetID: assetID)
        originalBecameAvailable(assetID: assetID)
        return url
    }

    /// For `resolveOriginal` (`OriginalDownloads.swift`).
    func localOrDownloadedOriginal(assetID: Int64) async throws -> URL {
        let ordered = CacheManager.restoreOrder(config.destinations.filter(\.isTrusted))
            .compactMap { settings in destinations[settings.id].map { (settings: settings, destination: $0) } }
        let vault = keyVault
        let wasHere = try catalog.asset(id: assetID)?.localPath
        // The numbers of the photos mean other photos as soon as the library is there.
        if recovery.isLoading, wasHere.map({ FileManager.default.fileExists(atPath: $0) }) != true {
            throw EngineError.recoveryInProgress
        }
        let url = try await Self.sayingOutOfReach {
            try await cache.originalURL(
                assetID: assetID, destinations: ordered, identity: { try vault.dailyIdentity() }, timings: hooks.watchdog)
        }
        if url.path != wasHere {
            hub.emit(.assetsChanged)
            hub.emit(.spaceChanged)
        }
        return url
    }

    /// See `RestoredCopies.swift`.
    func removeUnusedRestoredCopies() async {
        let cache = self.cache
        _ = await Task.detached(priority: .utility) { try? cache.removeUnusedRestoredCopies() }.value
    }

    // MARK: - Keys

    /// The keychain account of keys made by `setupKeys` and not confirmed yet (`PendingKeys` as JSON).
    static let pendingKeysAccount = "keys.pending"

    /// Keys that `setupKeys` made and `confirmRecoveryKey` has not committed. The daily identity is a
    /// secret, so the whole record stays in the keychain; the recovery identity is never stored.
    struct PendingKeys: Codable {
        var dailyIdentity: String
        var dailyRecipient: String
        var recoveryRecipient: String
    }

    private func pendingKeys() -> PendingKeys? {
        guard let json = try? keyVault.secret(account: Self.pendingKeysAccount) else { return nil }
        return try? JSONDecoder().decode(PendingKeys.self, from: Data(json.utf8))
    }

    /// Makes new daily and recovery keys as *pending*: the daily identity and both recipients go to the keychain
    /// under `pendingKeysAccount`, and the passphrase-wrapped daily key to `pendingWrappedKeyURL`. Nothing is
    /// saved in the config, nothing is encrypted with them and nothing is uploaded until `confirmRecoveryKey`.
    /// Pending keys that were never confirmed (the app quit with the recovery key on screen) are replaced.
    public func setupKeys(passphrase: String) async throws -> RecoveryKit {
        let normalized = passphrase.precomposedStringWithCanonicalMapping
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EngineError.emptyPassphrase
        }
        guard config.recipients.isEmpty else { throw EngineError.keysAlreadySetUp }
        // Set before the first await: a second call while this one runs is refused (actor reentrancy).
        guard !settingUpKeys else { throw EngineError.keySetupInProgress }
        settingUpKeys = true
        defer { settingUpKeys = false }
        try await refuseNewKeysIfBackupExists()

        let daily = AgeIdentity.generate()
        let recovery = AgeIdentity.generate()
        let identityFile = """
            # Roll daily identity. Decrypt this file with your passphrase, then use it with `age -d -i`.
            # public key: \(daily.recipient.bech32)
            \(daily.bech32)

            """
        let workFactor = hooks.keyWorkFactor
        let wrapped = try await Task.detached {
            try Age.encrypt(Data(identityFile.utf8), passphrase: normalized, workFactor: workFactor)
        }.value

        try? FileManager.default.removeItem(at: config.pendingWrappedKeyURL)
        try StagingStore.writeAtomically(wrapped, to: config.pendingWrappedKeyURL)
        let pending = PendingKeys(
            dailyIdentity: daily.bech32, dailyRecipient: daily.recipient.bech32,
            recoveryRecipient: recovery.recipient.bech32)
        try keyVault.storeSecret(
            String(decoding: try JSONEncoder().encode(pending), as: UTF8.self), account: Self.pendingKeysAccount)
        publish(force: true)
        return RecoveryKit(
            recoveryIdentityBech32: recovery.bech32, dailyRecipient: daily.recipient.bech32,
            recoveryRecipient: recovery.recipient.bech32)
    }

    /// Commits the pending keys whose recovery recipient is `recoveryRecipient`, after the user confirmed
    /// the recovery key: the daily identity goes to its keychain item, the wrapped daily key is enqueued as
    /// `keys/daily-identity-<hash>.age` on every destination, and the recipients are saved (the commit
    /// point). Every step can run again, so a failed call can be retried. Calling it for keys that are
    /// already committed does nothing.
    public func confirmRecoveryKey(recoveryRecipient: String) async throws {
        guard !settingUpKeys else { throw EngineError.keySetupInProgress }
        if config.recipients.count == 2, config.recipients[1] == recoveryRecipient { return }
        guard config.recipients.isEmpty else { throw EngineError.keysAlreadySetUp }
        guard let pending = pendingKeys() else { throw EngineError.noPendingKeys }
        guard pending.recoveryRecipient == recoveryRecipient else { throw EngineError.pendingKeysChanged }
        let daily = try AgeIdentity(bech32: pending.dailyIdentity)
        guard daily.recipient.bech32 == pending.dailyRecipient else { throw EngineError.pendingKeysChanged }
        let wrapped = try Data(contentsOf: config.pendingWrappedKeyURL)

        try keyVault.storeDailyIdentity(daily)
        removeKeyFiles()
        try StagingStore.writeAtomically(wrapped, to: config.wrappedKeyURL)
        // Workers upload nothing while the config has no recipients, so these jobs wait for the commit below.
        try enqueueWrappedKey(recipient: pending.dailyRecipient, destinationIDs: destinationIDs)

        // New keys, new library: what an earlier restore of other keys left does not count.
        ensureLibraryRow(isLoaded: true)
        config.recipients = [pending.dailyRecipient, pending.recoveryRecipient]
        do {
            try saveConfig()
        } catch {
            config.recipients = []
            keysPresent.set(false)
            throw error
        }
        try? keyVault.delete(account: Self.pendingKeysAccount)
        try? FileManager.default.removeItem(at: config.pendingWrappedKeyURL)
        changeLibraryState { $0 = LibraryState(passphraseSetAt: clock()) }
        tendLibrarySoon()
        wakeWorkers()
        // Imports done before the keys existed are encrypted now, in the background, then the first snapshot.
        scheduleReconcile(snapshotIfNone: true)
        publish(force: true)
    }

    /// Enqueues the wrapped daily key under `RemoteKeys.dailyIdentity(recipient:)` on `destinationIDs` that do
    /// not have that job yet. Open key jobs under another name (from keys that were never committed) are
    /// retired: they would name the file of other keys.
    private func enqueueWrappedKey(recipient: String, destinationIDs ids: [String]) throws {
        let key = RemoteKeys.dailyIdentity(recipient: recipient)
        var lacking: [String] = []
        for id in ids {
            let jobs = try catalog.jobs(destinationID: id, role: .key)
            for job in jobs where job.remoteKey != key && job.isOpen {
                if let jobID = job.id {
                    try catalog.retireJob(id: jobID, reason: "Retired: the key of keys that were never confirmed.", now: clock())
                }
            }
            if !jobs.contains(where: { $0.remoteKey == key }) { lacking.append(id) }
        }
        guard !lacking.isEmpty else { return }
        try staging.enqueueObject(file: config.wrappedKeyURL, role: .key, key: key, destinationIDs: lacking, now: clock())
    }

    /// Runs `reconcile` in the background. `pendingUploads` counts it until it ends, so callers that wait
    /// for an empty queue also wait for the jobs it adds.
    /// One run at a time, and one more when something changed meanwhile: an import asks for one with every photo.
    private func scheduleReconcile(snapshotIfNone: Bool = false) {
        if snapshotIfNone { wantsFirstCopy = true }
        guard reconciling == 0 else { return reconcilesAgain = true }
        reconciling = 1
        Task { await self.runReconciles() }
    }

    private func runReconciles() async {
        repeat {
            reconcilesAgain = false
            await stageForListedPlaces()
            if wantsFirstCopy {
                wantsFirstCopy = false
                if state.lastSnapshotRun == nil, !config.recipients.isEmpty, !config.destinations.isEmpty {
                    await runCatalogBackupQuietly()
                }
            }
        } while reconcilesAgain
        reconciling = 0
        // A place that does not answer can take minutes.
        guard !unlistedPlaces.isEmpty, !isCheckingPlaces else { return }
        Task { if await self.checkNewPlaces() { self.scheduleReconcile() } }
    }

    // MARK: - Key guard

    // Access for `Engine+KeyGuard.swift`: the engine's state is private to this file.

    /// Not a server whose key the user did not trust yet: every question there needs a login.
    func keyGuardDestinations() -> [(id: String, destination: any Destination)] {
        config.destinations.filter(\.isTrusted).compactMap { settings in destinations[settings.id].map { (settings.id, $0) } }
    }

    /// The daily recipient of the current keys; nil without keys.
    func currentDailyRecipient() -> String? { config.recipients.first }

    func beginKeyRestore() throws {
        guard config.recipients.isEmpty else { throw EngineError.keysAlreadySetUp }
        guard !settingUpKeys else { throw EngineError.keySetupInProgress }
        settingUpKeys = true
    }

    func endKeyRestore() { settingUpKeys = false }

    /// Commits restored keys like `confirmRecoveryKey`, without the key upload: the wrapped key is already on
    /// the destinations. Nothing is kept when the config cannot be saved.
    ///
    /// Only the keys come back here. When the backup has files (`hasLibrary`), this Mac does not have the library, and says
    /// nothing about it in the clouds until `recoverLibrary`; its places are looked through before it uploads there.
    func commitRestoredKeys(
        daily: AgeIdentity, recoveryRecipient: String, wrapped: Data, number: Int, copies: [String: Set<String>],
        hasLibrary: Bool
    ) throws {
        guard config.recipients.isEmpty else { throw EngineError.keysAlreadySetUp }
        try keyVault.storeDailyIdentity(daily)
        do {
            removeKeyFiles()
            try StagingStore.writeAtomically(wrapped, to: config.wrappedKeyURL(number: number))
            try catalog.noteKeyCopies(copies, opened: number, recipient: daily.recipient.bech32, now: clock())
            ensureLibraryRow(isLoaded: !hasLibrary)
            if hasLibrary {
                for id in destinationIDs { try catalog.requestPlaceCheck(destinationID: id, now: clock()) }
            }
            config.recipients = [daily.recipient.bech32, recoveryRecipient]
            try saveConfig()
        } catch {
            config.recipients = []
            keysPresent.set(false)
            removeKeyFiles()
            throw error
        }
        // Keys that were made and never confirmed are not wanted now.
        try? keyVault.delete(account: Self.pendingKeysAccount)
        try? FileManager.default.removeItem(at: config.pendingWrappedKeyURL)
        changeLibraryState { $0 = LibraryState(paperKeyCheckedAt: clock()) }
        wakeWorkers()
        scheduleReconcile(snapshotIfNone: true)
        publish(force: true)
    }

    // MARK: - Destinations

    public func saveDestination(_ d: DestinationSettings, secret: String?, anyway: Bool) async throws {
        var settings = d
        settings.id = d.id.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.validate(settings)
        try await withDestinationsLock {
            try await saveDestinationLocked(settings, secret: secret, anyway: anyway)
        }
        recovery.refusedAt[settings.id] = nil
        askAgainNow()
        scheduleReconcile()
        publish(force: true)
    }

    /// `makesFolder` false: the place must be as it is (`connectBackupPlace`). `anyway`: also when originals are lost with the old
    /// place.
    func saveDestinationLocked(_ new: DestinationSettings, secret: String?, makesFolder: Bool = true, anyway: Bool = false) async throws {
        // Under the lock, as in `testShareStorage`: of two saves at once, the second one sees the first.
        try refuseShareStorage(new)
        if !anyway { try refuseToLoseOriginals(new) }
        var settings = new
        let isEmptyPlace = try await preparePlace(settings, makesFolder: makesFolder)
        // The secret goes in first (the new destination instance reads it), and back out when the config
        // cannot be saved, so the keychain never holds a secret for settings that were not saved.
        let account = Self.secretAccount(settings.id)
        var rollBackSecret: (() -> Void)?
        if let secret, settings.kind != .local {
            let previous = try keyVault.secret(account: account)
            try keyVault.storeSecret(secret, account: account)
            let vault = keyVault
            rollBackSecret = {
                if let previous { try? vault.storeSecret(previous, account: account) } else { try? vault.delete(account: account) }
            }
        }
        let old = config.destinations.first { $0.id == settings.id }
        settings.keepHostKey(of: old)
        if let old, old.sameLocation(as: settings) {
            // What the connection test found out about this place stays known.
            settings.deleteLock = settings.deleteLock ?? old.deleteLock
            settings.verifiesByReading = settings.verifiesByReading ?? old.verifiesByReading
            settings.refusesChecksums = settings.refusesChecksums ?? old.refusesChecksums
        }
        // The old worker stops before anything changes, so it cannot mark a job verified at the old place.
        if let worker = workers.removeValue(forKey: settings.id) { await worker.stop() }
        do {
            // Again without a wait before the change: an original can have left this Mac meanwhile.
            if !anyway { try refuseToLoseOriginals(settings) }
            if let old, isEmptyPlace || !old.sameLocation(as: settings) {
                // Another place under the same id: nothing there is verified until uploaded or verified
                // again. One transaction, before the new settings take effect.
                try catalog.resetJobsForNewLocation(destinationID: settings.id, now: clock())
                forgetUnheard(settings.id)
            }
            if !config.recipients.isEmpty, old.map({ !$0.sameLocation(as: settings) }) ?? true {
                // The new place can hold this backup already: it is looked through before anything goes there.
                try catalog.requestPlaceCheck(destinationID: settings.id, now: clock())
            }
            if isEmptyPlace || old.map({ !$0.sameLocation(as: settings) }) ?? true { notePlaceChanged() }
            var updated = config
            if let index = updated.destinations.firstIndex(where: { $0.id == settings.id }) {
                updated.destinations[index] = settings
            } else {
                updated.destinations.append(settings)
            }
            try updated.save(to: updated.configURL)
            config = updated
            if placeToChange?.id == settings.id, old?.sameLocation(as: settings) != true { placeToChange = nil }
        } catch {
            // Keep the old destination, and its secret, running when the change could not be saved.
            rollBackSecret?()
            if let old { await replaceDestination(old) }
            throw error
        }
        await replaceDestination(settings)
        try resetAttentionJobs(destinationID: settings.id)
        for session in sessions.values where backupPlace(on: session.card.volume) != nil {
            handleUnmounted(session.card.volume.url)
        }
    }

    /// Takes a place out of the settings, with its worker and its password. The place itself stays as it is.
    func forgetDestinationLocked(id: String) async throws {
        guard let place = config.destinations.first(where: { $0.id == id }) else { return }
        if let worker = workers.removeValue(forKey: id) { await worker.stop() }
        var updated = config
        updated.destinations.removeAll { $0.id == id }
        do {
            try updated.save(to: updated.configURL)
        } catch {
            await replaceDestination(place)
            throw error
        }
        config = updated
        (destinations.removeValue(forKey: id) as? any ConnectionKeeping)?.closeIdleConnections()
        (unreadableSecrets[id], driveAwayAt[id]) = (nil, nil)
        try keyVault.delete(account: Self.secretAccount(id))
    }

    static func validate(_ d: DestinationSettings) throws {
        func require(_ value: String?, _ what: String) throws {
            guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw EngineError.invalidDestination("The destination needs \(what).")
            }
        }
        try require(d.id, "an id")
        switch d.kind {
        case .local: try require(d.path, "a folder")
        case .sftp:
            try require(d.host, "a host")
            try require(d.username, "a user name")
            if let key = d.hostKey, HostKeyFingerprint.sha256(openSSHPublicKey: key) == nil {
                throw EngineError.invalidDestination("The server key is not a valid OpenSSH public key.")
            }
        case .s3:
            try require(d.endpoint, "an endpoint")
            try require(d.region, "a region")
            try require(d.bucket, "a bucket")
            try require(d.accessKeyID, "an access key id")
        }
    }

    /// Builds the one destination instance for `settings.id` again, with a new worker. A worker that is
    /// still there is stopped first. The caller holds `destinationsLock`.
    private func replaceDestination(_ settings: DestinationSettings) async {
        if let old = workers.removeValue(forKey: settings.id) { await old.stop() }
        // The user saved or tested this destination, or chose Try again: macOS may ask for the password.
        switch Self.loadSecret(keyVault, hooks, settings, mayAsk: true) {
        case .success(let secret):
            unreadableSecrets[settings.id] = nil
            destinations[settings.id] = factory(settings, secret)
        case .failure(let error):
            unreadableSecrets[settings.id] = "\(error)"
            destinations[settings.id] = factory(settings, nil)
        }
        if state.uncheckedDrives?.contains(settings.id) == true { drive(id: settings.id)?.leaveUnchecked() }
        if started, workers[settings.id] == nil { startWorker(settings) }
    }

    /// Reads again each saved password that the keychain refused (the user may have chosen Always Allow since;
    /// macOS asks again for one that was denied), and starts the uploads of each destination that has it now.
    /// "Try again" (a destination test) and "Resume uploads" call this.
    func retryUnreadableSecrets() async {
        defer { askForDailyKey() }
        guard !unreadableSecrets.isEmpty else { return }
        await withDestinationsLock {
            for settings in config.destinations where unreadableSecrets[settings.id] != nil {
                await replaceDestination(settings)
            }
        }
        publish(force: true)
    }

    /// The work in the background reads the daily key without a dialog. When only an older build of Album may read it, macOS asks
    /// here: the user has just chosen "Try again" or "Resume uploads". Without a key in the keychain there is no dialog.
    private func askForDailyKey() {
        guard !config.recipients.isEmpty else { return }
        do { _ = try readDailyKey(mayAsk: false) } catch { _ = try? readDailyKey(mayAsk: true) }
    }

    func readDailyKey(mayAsk: Bool) throws -> AgeIdentity? {
        if let read = hooks.readDailyKey { return try read(mayAsk) }
        return mayAsk ? try keyVault.dailyIdentity() : try keyVault.dailyIdentityWithoutAsking()
    }

    /// Jobs that wait for the user on this destination, or whose last try was refused at login, get one
    /// more try now (the user changed or tested it).
    private func resetAttentionJobs(destinationID: String) throws {
        for var job in try catalog.dueJobs(destinationID: destinationID, now: .distantFuture, limit: .max)
        where job.needsAttention || job.lastError?.hasPrefix(Catalog.authenticationMarker) == true {
            job.nextAttemptAt = nil
            job.status = .failed
            job.updatedAt = clock()
            try catalog.update(job)
        }
        wakeWorkers()
    }

    public func testDestination(id: String) async throws -> DestinationTestResult {
        await retryUnreadableSecrets()
        let result = try await withDestinationsLock { try await testDestinationLocked(id: id) }
        if result.ok {
            recovery.refusedAt[id] = nil
            askAgainNow()
        }
        publish(force: true)
        return result
    }

    /// The message of a first test of an SFTP server whose key is not trusted yet.
    static func trustMessage(_ fingerprint: String) -> String {
        "Album has not sent the password yet. Check that the server's key is \(fingerprint), then choose Trust this server."
    }

    /// Tests the connection. An SFTP server whose key nobody trusted yet only shows its key: the test ends
    /// after the key exchange, before the password is sent, and nothing is pinned. The user trusts the key
    /// by saving the destination with `presentedHostKey` as its `hostKey`; the next test logs in.
    private func testDestinationLocked(id: String) async throws -> DestinationTestResult {
        guard let before = config.destinations.first(where: { $0.id == id }), let destination = destinations[id]
        else { throw EngineError.unknownDestination(id) }
        if unreadableSecrets[id] != nil {
            return DestinationTestResult(ok: false, message: Self.secretReadMessage(destinationID: id))
        }
        let timings = hooks.watchdog
        if !before.isTrusted {
            let question: DestinationTestResult
            do {
                question = try await askForTrust(destination)
            } catch {
                await workers[id]?.noteReachable(false, error: UploadWorker.describe(error))
                return DestinationTestResult(ok: false, message: UploadWorker.describe(error))
            }
            // Read the settings again after the await: the key belongs to the place it came from.
            guard let now = config.destinations.first(where: { $0.id == id }), now.sameLocation(as: before) else {
                return DestinationTestResult(ok: false, message: "The destination changed during the test. Test it again.")
            }
            return question
        }
        let checked = destination
        do {
            try await Watchdog.value(timings, progressBased: false) { _ in try await checked.checkConnection() }
            await workers[id]?.noteReachable(true, error: nil)
            try resetAttentionJobs(destinationID: id)
            var result = DestinationTestResult(ok: true, message: "Connected.", hostKeyFingerprint: pinnedFingerprint(id))
            if let finder = checked as? any FactFinding,
               let facts = try? await Watchdog.value(
                   timings, progressBased: false, operation: { _ in await finder.facts(deleteLock: before.deleteLock) }) {
                await remember(facts, of: before)
                result.suggestsReading = facts.answersNoCommands && before.verifiesByReading != true
            }
            let saved = config.destinations.first { $0.id == id }
            result.deleteLock = saved?.deleteLock
            result.verifiesByReading = saved?.verifiesByReading
            return result
        } catch DestinationError.notConnected(let name) {
            return DestinationTestResult(ok: false, message: "Connect \(name), then test again.")
        } catch {
            let message = UploadWorker.describe(error)
            await workers[id]?.noteReachable(false, error: message)
            return DestinationTestResult(ok: false, message: message, hostKeyFingerprint: pinnedFingerprint(id))
        }
    }

    /// Reads the key of a server that nobody trusted yet, for the question to the user. No user name or password goes there.
    func askForTrust(_ destination: any Destination) async throws -> DestinationTestResult {
        guard let fetcher = destination as? any HostKeyFetching else {
            return DestinationTestResult(ok: false, message: UploadWorker.untrustedHostMessage)
        }
        let key = try await Watchdog.value(hooks.watchdog, progressBased: false) { _ in try await fetcher.fetchHostKey() }
        guard let fingerprint = HostKeyFingerprint.sha256(openSSHPublicKey: key) else {
            return DestinationTestResult(ok: false, message: "The server sent a host key that Album cannot read.")
        }
        return DestinationTestResult(
            ok: false, message: Self.trustMessage(fingerprint), hostKeyFingerprint: fingerprint, presentedHostKey: key)
    }

    /// Saves what a connection test or an upload showed, for the place that was asked. An unclear answer changes nothing,
    /// and what the user said about a delete lock stays.
    func remember(_ facts: PlaceFacts, of tested: DestinationSettings) async {
        guard let index = config.destinations.firstIndex(where: { $0.id == tested.id }),
              config.destinations[index].sameLocation(as: tested) else { return }
        var settings = config.destinations[index]
        settings.deleteLock = settings.deleteLock ?? facts.deleteLock
        settings.verifiesByReading = facts.verifiesByReading ?? settings.verifiesByReading
        if let refuses = facts.refusesChecksums {
            // A server that takes them after all is like one that never refused.
            if !refuses, settings.refusesChecksums == true { settings.verifiesByReading = facts.verifiesByReading }
            settings.refusesChecksums = refuses ? true : nil
        }
        guard settings != config.destinations[index] else { return }
        let before = config.destinations[index]
        var updated = config
        updated.destinations[index] = settings
        guard (try? updated.save(to: updated.configURL)) != nil else { return }
        config = updated
        // An SFTP server is asked in another way from now on (a bucket says it with each file), and a place without a lock
        // confirms its deletes.
        let readsBack = settings.kind == .sftp && settings.verifiesByReading ?? false != before.verifiesByReading ?? false
        if readsBack || settings.needsDeleteKey != before.needsDeleteKey { await replaceDestination(settings) }
    }

    /// The fingerprint of the host key pinned for an SFTP destination.
    private func pinnedFingerprint(_ id: String) -> String? {
        guard let settings = config.destinations.first(where: { $0.id == id }), settings.kind == .sftp,
              let key = settings.hostKey
        else { return nil }
        return HostKeyFingerprint.sha256(openSSHPublicKey: key)
    }

    // MARK: - Setup and card status

    public func setupState() async -> SetupState {
        SetupState(
            hasKeys: !config.recipients.isEmpty, destinations: config.destinations,
            keysPending: config.recipients.isEmpty && pendingKeys() != nil)
    }

    /// Also for a card that was removed in this session: its kept files still count, and nothing on
    /// it is deletable until it is back.
    public func importStatus(cardID: String) async -> CardImportStatus? {
        if let files = fileImports[cardID] { return await fileImportStatus(files) }
        guard sessions[cardID] != nil || removedSessions[cardID] != nil else { return nil }
        guard var status = await computeCardStatuses(only: cardID)[cardID] else { return nil }
        if let all = await countCard(cardID) {
            status.onCard = all.count.onCard
            status.notInAlbum = all.count.onlyOnCard.count
            status.inAlbumNotSafe = all.notSafe
            status.notInAlbumMark = all.count.mark
        }
        return status
    }

    /// `CardImportStatus` of every card session, mounted or removed (or of one), counted off the actor.
    private func computeCardStatuses(only cardID: String? = nil) async -> [String: CardImportStatus] {
        let all = Array(sessions.values) + removedSessions.values.filter { sessions[$0.id] == nil }
        let inputs = all.filter { cardID == nil ? !$0.requested.isEmpty : $0.id == cardID }
        guard !inputs.isEmpty else { return [:] }
        let catalog = self.catalog
        let ids = confirmedIDs
        return await Task.detached(priority: .utility) {
            var result: [String: CardImportStatus] = [:]
            for session in inputs {
                result[session.id] = CardStatusCounter.status(
                    files: session.files, requested: session.requested, imported: session.kept,
                    skipped: session.skipped, withoutSerial: session.withoutSerial, cameraSerial: session.serial, catalog: catalog, destinationIDs: ids)
            }
            return result
        }.value
    }

    // MARK: - Status and progress

    public func status() async -> EngineStatus {
        await computeStatus()
    }

    public func backupProgress() async -> BackupProgress {
        await computeProgress()
    }

    private func snapshots() async -> [WorkerSnapshot] {
        await hooks.duringStatus?()
        var result: [WorkerSnapshot] = []
        for settings in config.destinations {
            if let worker = workers[settings.id] { result.append(await worker.snapshot()) }
        }
        return result
    }

    static let setUpPlaceMessage = "Set up a backup place."
    /// Open uploads that did not move for this long make the health ask for attention.
    static let stallInterval: TimeInterval = 6 * 3600

    static let secretReadPrefix = "Album cannot read the saved password for "

    /// The keychain refused a saved password (not the server): "Roll cannot read the saved password for Cloud
    /// copy 1. Choose Try again, then allow access when macOS asks."
    public static func secretReadMessage(destinationID: String) -> String {
        // Only a server has a password, so this is never a drive.
        secretReadPrefix + DestinationSettings.placeName(id: destinationID, kind: nil) + ". Choose Try again, then allow access when macOS asks."
    }

    /// True for a `secretReadMessage` (the app then offers "Try again").
    public static func isSecretReadMessage(_ message: String) -> Bool {
        // The second prefix: messages that the app saved before its name changed.
        message.hasPrefix(secretReadPrefix) || message.hasPrefix("Roll cannot read the saved password for ")
    }

    /// "Cloud copy 1 refused the user name or password: … Check it in Settings. Roll keeps trying."
    static func authenticationMessage(destinationID: String, kind: DestinationKind?, detail: String) -> String {
        let name = DestinationSettings.placeName(id: destinationID, kind: kind)
        let what = kind == .s3 ? "the access key or secret key" : "the user name or password"
        return "\(name) refused \(what). Check it in Settings; Album keeps trying every hour. (\(detail))"
    }

    /// "Backups have not moved for 6 hours: <reason>".
    static func stallMessage(_ reason: String) -> String {
        "Backups have not moved for 6 hours: \(reason)"
    }

    /// The pause reason in words, for the stall message.
    static func describe(_ pause: PauseReason) -> String {
        switch pause {
        case .noNetwork: "there is no network."
        case .expensiveNetwork: "the Mac is on a limited network."
        case .lowBattery: "the battery is low and the Mac is not on power."
        case .missingKeys: "the encryption keys are not set up."
        case .destinationError(_, let message): message
        case .userPaused: "you paused uploads."
        case .placeNotConnected(_, let name): "\(name) is not connected."
        }
    }

    /// `JobTotals` from SQLite, computed again only after a catalog change (`ChangeCounter`) or a change of
    /// the destinations.
    private func currentTotals() -> Catalog.JobTotals {
        let ids = destinationIDs
        let count = changes.value
        if let cached = cachedTotals, cached.count == count, cached.ids == ids { return cached.totals }
        let totals = (try? catalog.jobTotals(destinationIDs: ids)) ?? Catalog.JobTotals()
        cachedTotals = (count, ids, totals)
        return totals
    }

    private func computeStatus() async -> EngineStatus {
        let ids = destinationIDs
        // Before the totals: a check that ends in between has put its missing files among the waiting ones already.
        let confirmed = confirmedIDs
        let unchecked = ids.count - confirmed.count
        // Also before the totals: work that ends in between has put its uploads among the waiting ones already.
        let working = reconciling + (importTask == nil ? 0 : 1)
        // Before the totals for the same reason: a photo of a recovery, or the first look at a place, that ends in between.
        let recovering = recoverySummary()
        let isUnlisted = !unlistedPlaces.isEmpty
        saveUncheckedDrives()
        let totals = currentTotals()
        let workers = await snapshots()
        // A place that waits for its first listing has photos to get, as far as anybody knows.
        let toLookAt = max(unchecked, isUnlisted ? 1 : 0)
        let pending = totals.pending + working + toLookAt
        let now = clock()
        // Since when uploads have been waiting; kept across launches.
        if totals.pending > 0, state.openSince == nil {
            state.openSince = now
            state.save(to: config.stateURL)
        } else if totals.pending == 0, state.openSince != nil {
            state.openSince = nil
            state.save(to: config.stateURL)
        }
        // A destination with open uploads that finished none for 6 hours (counted from when the queue
        // filled, or from its last verified upload).
        // Paused by the user, or waiting for a drive: that is not a stop. The time starts again when the drive is back.
        for worker in workers where worker.missingDrive != nil { driveAwayAt[worker.id] = now }
        let stalled = config.uploadsPaused ? nil : ids.first { id in
            guard (totals.pendingByDestination[id] ?? 0) > 0,
                  let lastMove = [state.openSince, totals.lastVerifiedAt[id], driveAwayAt[id]].compactMap({ $0 }).max()
            else { return false }
            return now.timeIntervalSince(lastMove) >= Self.stallInterval
        }
        let health: Health
        if isMovedFromAnotherMac {
            health = .attention(Self.movedMessage)
        } else if let message = importAttention {
            health = .attention(message)
        } else if let message = cardReadErrors.sorted(by: { $0.key < $1.key }).first?.value.message {
            health = .attention(message)
        } else if config.recipients.isEmpty {
            health = .attention("Set up the encryption keys to start backups.")
        } else if BackupRule.placesConfigured(ids) == 0 {
            health = .attention(Self.setUpPlaceMessage)
        } else if let id = ids.first(where: { unreadableSecrets[$0] != nil }) {
            health = .attention(Self.secretReadMessage(destinationID: id))
        } else if let (id, detail) = totals.authenticationFailures.sorted(by: { $0.key < $1.key }).first {
            let kind = config.destinations.first { $0.id == id }?.kind
            health = .attention(Self.authenticationMessage(destinationID: id, kind: kind, detail: detail))
        } else if totals.attention > 0 {
            health = .attention("\(totals.attention) uploads need attention. \(totals.lastAttentionError ?? "")")
        } else if let message = stagingAttention ?? saveAttention ?? workers.compactMap(\.driveTrouble).first {
            health = .attention(message)
        } else if let stalled {
            let worker = workers.first { $0.id == stalled }
            let reason = worker?.pause.map(Self.describe) ?? worker?.lastError ?? totals.lastOpenError
                ?? "no upload finished, and no error was reported."
            health = .attention(Self.stallMessage(reason))
        } else if let message = recovering.waiting {
            health = .attention(message)
        } else if pending > 0 || recovering.open > recovering.needsSpace {
            health = .backingUp
        } else if recovering.needsSpace > 0 {
            health = .attention(spaceMessage)
        } else if !BackupRule.bothCopiesConfigured(ids) {
            health = .onePlace
        } else {
            health = .safe
        }
        let disks = diskFacts(missing: ids.map { id in workers.first { $0.id == id }?.missingDrive })
        let statuses = config.destinations.map { settings in
            DestinationStatus(
                id: settings.id, kind: settings.kind,
                reachable: workers.first { $0.id == settings.id }?.reachable,
                verifiedBytes: totals.verifiedBytes[settings.id] ?? 0,
                missingDrive: workers.first { $0.id == settings.id }?.missingDrive,
                isUnchecked: !confirmed.contains(settings.id), sharesDisk: disks.areOne,
                riskyDisk: disks.risky[settings.id])
        }
        let lastSnapshot = (try? catalog.lastVerifiedSnapshot()) ?? nil
        return EngineStatus(
            health: health, pendingUploads: pending, lastSnapshotAt: lastSnapshot, destinations: statuses,
            uploadsPaused: config.uploadsPaused, build: RollBuild.current)
    }

    static let notSavedMessage = "Album cannot save what it knows about your drive. Check that this Mac has free space, "
        + "and keep Album open until this message goes away."

    /// Keeps on the disk which drives are not checked. The next start knows it from there: the drive can be away then, and
    /// a drive that is away counts as it was left. When the disk does not take it, the status says so, and one tries again
    /// after `saveRetry`: each try writes through to the disk.
    private func saveUncheckedDrives() {
        let ids = config.destinations.map(\.id).filter {
            (destinations[$0] as? any PlaceThatComesAndGoes)?.needsCheck == true
        }
        if ids == state.uncheckedDrives ?? [] {
            guard let saveFailedAt, ContinuousClock.now - saveFailedAt >= hooks.saveRetry else { return }
        }
        state.uncheckedDrives = ids.isEmpty ? nil : ids
        let isSaved = state.saveThrough(to: config.stateURL, flush: hooks.flushState)
        saveFailedAt = isSaved ? nil : .now
        saveAttention = isSaved ? nil : Self.notSavedMessage
    }

    /// The window totals and the newest files, from SQLite, computed again only after a catalog change.
    private func currentWindow() -> Catalog.WindowTotals {
        let ids = destinationIDs
        let count = changes.value
        if let cached = cachedWindow, cached.count == count, cached.ids == ids, cached.since == windowStart {
            return cached.window
        }
        let window = (try? catalog.windowTotals(since: windowStart, destinationIDs: ids, fileLimit: 200))
            ?? Catalog.WindowTotals()
        cachedWindow = (count, ids, windowStart, window)
        return window
    }

    private func computeProgress() async -> BackupProgress {
        let workers = await snapshots()
        let ids = destinationIDs
        let safetyIDs = BackupRule.safetyIDs(confirmedIDs)
        let tierOf = Dictionary(config.destinations.map { ($0.id, Tier($0)) }, uniquingKeysWith: { a, _ in a })
        let window = currentWindow()
        let inFlight = workers.reduce(into: [Int64: Int64]()) { $0.merge($1.inFlight) { a, _ in a } }

        func stage(_ tier: Tier) -> StageProgress {
            let parts = window.byDestination.filter { tierOf[$0.key] == tier }.map(\.value)
            let total = parts.reduce(0) { $0 + $1.total }
            guard total > 0 else { return .idle }
            let moving = workers.filter { $0.tier == tier }.flatMap(\.inFlight.values).reduce(0, +)
            let bytesTotal = parts.reduce(Int64(0)) { $0 + $1.bytesTotal }
            let rate = workers.filter { $0.tier == tier }.reduce(0) { $0 + $1.bytesPerSecond }
            return StageProgress(
                done: parts.reduce(0) { $0 + $1.done }, total: total,
                bytesDone: min(bytesTotal, parts.reduce(Int64(0)) { $0 + $1.bytesDone } + moving),
                bytesTotal: bytesTotal, bytesPerSecond: rate)
        }

        var local = StageProgress.idle
        if let p = importProgress {
            local = StageProgress(done: p.copied, total: p.total, bytesDone: p.bytesCopied, bytesTotal: p.bytesTotal, bytesPerSecond: 0)
        }

        var files: [FileBackupState] = []
        for asset in window.assets {
            guard let assetID = asset.id, let assetJobs = window.assetJobs[assetID] else { continue }
            func fraction(_ tier: Tier) -> Double {
                let t = assetJobs.filter { tierOf[$0.destinationID] == tier }
                guard !t.isEmpty else { return 0 }
                let total = t.reduce(Int64(0)) { $0 + $1.byteCount }
                let done = t.reduce(Int64(0)) { sum, job in
                    sum + (job.status == .verified ? job.byteCount : min(job.byteCount, inFlight[job.id ?? -1] ?? 0))
                }
                return total > 0 ? Double(done) / Double(total) : 0
            }
            // `Catalog.isFullyBackedUp`, from the rows already loaded: the local copy, and both roles
            // verified on every destination (only when both cloud copies are configured).
            let verified = Set(assetJobs.filter { $0.status == .verified }.map { "\($0.destinationID)|\($0.role.rawValue)" })
            let fullyBackedUp = (asset.localVerified || asset.localPath == nil) && !safetyIDs.isEmpty && safetyIDs.allSatisfy { id in
                [ObjectRole.original, .sidecar].allSatisfy { verified.contains("\(id)|\($0.rawValue)") }
            }
            files.append(FileBackupState(
                assetID: assetID, fileName: asset.originalName, local: asset.localVerified ? 1 : 0,
                hot: fraction(.hot), cold: fraction(.cold),
                note: assetJobs.first { $0.status != .verified && $0.lastError != nil }?.lastError
                    .map(Catalog.withoutMarker),
                fullyBackedUp: fullyBackedUp))
        }

        var pause: PauseReason?
        if config.uploadsPaused {
            pause = .userPaused
        } else if config.recipients.isEmpty {
            pause = .missingKeys
        } else if let id = ids.first(where: { unreadableSecrets[$0] != nil }) {
            pause = .destinationError(id: id, message: Self.secretReadMessage(destinationID: id))
        } else if let reason = workers.compactMap(\.pause).first(where: { !$0.isMissingDrive }) {
            pause = reason
        } else if let failing = workers.first(where: {
            $0.missingDrive == nil && ($0.reachable == false || ($0.lastError != nil && $0.inFlight.isEmpty))
        }),
                  let message = failing.lastError {
            pause = .destinationError(id: failing.id, message: message)
        } else if let away = workers.first(where: {
            $0.pause?.isMissingDrive == true && ($0.unchecked || (currentTotals().pendingByDestination[$0.id] ?? 0) > 0)
        }),
                  !workers.contains(where: { $0.id != away.id && !$0.inFlight.isEmpty }) {
            // Only when it is the one thing that keeps files waiting: the other place goes on without the drive.
            pause = away.pause
        }
        return BackupProgress(
            local: local, hot: stage(.hot), cold: stage(.cold), files: files, pause: pause,
            filesTotal: window.assetsTotal, filesSafe: safetyIDs.isEmpty ? 0 : window.assetsDone)
    }

    /// Publishes status and progress when they changed.
    private func publish(force: Bool = false) {
        Task { await self.publishNow(force: force) }
    }

    private func publishNow(force: Bool) async {
        let status = await computeStatus()
        let progress = await computeProgress()
        let statusChanged = force || status != lastStatus
        let progressChanged = force || progress != lastProgress
        // A card's import status changes only with a catalog change or a session change; count it again
        // only then (and once a minute, for local files that changed on disk).
        var cardsChanged = false
        let count = changes.value
        let now = Date()
        let places = confirmedIDs
        if force || count != lastCardCount || sessionsRevision != lastCardSessions || places != lastCardPlaces
            || now.timeIntervalSince(lastCardCountAt) >= 60 {
            lastCardCount = count
            lastCardSessions = sessionsRevision
            lastCardPlaces = places
            lastCardCountAt = now
            let cards = await computeCardStatuses()
            cardsChanged = cards != lastCardStatuses
            lastCardStatuses = cards
        }
        if statusChanged {
            lastStatus = status
            hub.emit(.statusChanged(status))
        }
        if progressChanged || cardsChanged {
            lastProgress = progress
            hub.emit(.backupProgress(progress))
        }
    }

    // MARK: - Chores

    private func tick() async {
        await rememberWhatUploadsShowed()
        await publishNow(force: false)
        let busy = importTask != nil || (lastStatus?.pendingUploads ?? 0) > 0
        let awake = await hasWorkNow()
        if awake, activity == nil {
            activity = policy.beginActivity("Album is importing or backing up photos")
        } else if !awake, let token = activity {
            policy.endActivity(token)
            activity = nil
        }
        if !busy { windowStart = clock() }

        recoveryTick()
        await runWaitingRemovals()
        startSpaceWork()
        let now = Date()
        guard now.timeIntervalSince(lastHourly) >= 3600 else { return }
        lastHourly = now
        await runHourlyChores()
    }

    func runHourlyChores() async {
        tendLibrarySoon()
        if importTask == nil {
            releaseForgottenAIEdits()
            await runDailySnapshotIfChanged()
            if stagingAttention != nil { scheduleReconcile() }
            await remakeStaleThumbnails()
            await removeUnusedRestoredCopies()
            recovery.removalsWait = true
        }
        await runWaitingRemovals()
    }

    /// The space rule and the daily purge, once an hour. They wait until a cloud said which Mac is active.
    private func runWaitingRemovals() async {
        guard recovery.removalsWait, knowsWhoIsActive, importTask == nil else { return }
        recovery.removalsWait = false
        await runDailyPurgeIfDue()
    }

    /// True while the Mac must not go to sleep. Files that only wait for the user to connect a drive, or to make space on
    /// one, wait as well while the Mac sleeps.
    private func hasWorkNow() async -> Bool {
        if importTask != nil || reconciling > 0 { return true }
        let workers = await snapshots()
        let resting = Set(workers.filter { $0.missingDrive != nil || $0.driveTrouble != nil }.map(\.id))
        return workers.contains { $0.unchecked && !resting.contains($0.id) }
            || currentTotals().pendingByDestination.contains { $0.value > 0 && !resting.contains($0.key) }
    }

    /// The daily catalog snapshot, only when the catalog changed since the last one.
    func runDailySnapshotIfChanged() async {
        let catalog = self.catalog, stored = state.snapshotFingerprint
        // At the first chance after an update, not when the next copy is due: a change until then would not be seen.
        if let stored, let renewed = await Task.detached(operation: { try? catalog.renewedFingerprint(for: stored) }).value,
           state.snapshotFingerprint == stored {
            state.snapshotFingerprint = renewed
            state.save(to: config.stateURL)
        }
        guard (state.lastSnapshotRun.map { clock().timeIntervalSince($0) >= CatalogBackup.interval } ?? true),
              !config.recipients.isEmpty, !config.destinations.isEmpty,
              (try? catalog.search(SearchQuery(), limit: 1).isEmpty) == false
        else { return }
        let last = state.snapshotFingerprint
        if await Task.detached(operation: { try? catalog.isUnchanged(since: last) }).value == true { return }
        await runCatalogBackupQuietly()
    }
}

/// Lets at most one call through per interval.
private final class Throttle: Sendable {
    private let interval: TimeInterval
    private let last = Mutex<Date>(.distantPast)
    init(interval: TimeInterval) { self.interval = interval }
    func allow() -> Bool {
        last.withLock { last in
            let now = Date()
            guard now.timeIntervalSince(last) >= interval else { return false }
            last = now
            return true
        }
    }
}

// MARK: - Pause and delete

/// Access for `Engine+Pause.swift` and `Engine+Delete.swift` to members that are private to this file.
extension Engine {
    var currentConfig: EngineConfig { config }

    /// Changes the config and saves it (atomically); the engine keeps the old config when the save fails.
    func changeConfig(_ change: (inout EngineConfig) -> Void) throws {
        var updated = config
        change(&updated)
        try updated.save(to: updated.configURL)
        config = updated
    }

    var uploadPolicy: PowerNetworkPolicy { policy }
    var engineHooks: EngineTestHooks { hooks }
    var stagingStore: StagingStore { staging }
    var importPipeline: ImportPipeline { pipeline }
    func currentDate() -> Date { clock() }
    nonisolated func fillClock() -> Date { clock() }
    func emitEvent(_ event: EngineEvent) { hub.emit(event) }
    func publishSoon() { publish(force: true) }
    func wakeUploadWorkers() { wakeWorkers() }

    /// "Pause uploads": every worker stops its transfer in flight.
    func cancelUploadsInFlight() async {
        for worker in workers.values { await worker.cancelForPause() }
    }
    func reconcileSoon() { scheduleReconcile() }
    /// Nil while the keychain refuses the destination's password: nothing is sent with an empty one.
    func destination(id: String) -> (any Destination)? {
        unreadableSecrets[id] == nil ? destinations[id] : nil
    }
    func makeDestination(_ settings: DestinationSettings, secret: String?) -> any Destination { factory(settings, secret) }
    /// The saved password. macOS may ask the user, who is at the settings of this place now.
    func savedSecret(_ settings: DestinationSettings) throws -> String? {
        try Self.loadSecret(keyVault, hooks, settings, mayAsk: true).get()
    }

    /// Since when uploads have been waiting starts again now (after "Resume uploads", so a long pause is no stall).
    func restartStallClock() {
        guard state.openSince != nil else { return }
        state.openSince = clock()
        state.save(to: config.stateURL)
    }

    var purgeLastRun: Date {
        get { lastPurgeRun }
        set { lastPurgeRun = newValue }
    }

    /// The jobs any worker is still working on.
    func busyJobIDs() async -> Set<Int64> {
        var busy = Set<Int64>()
        for worker in workers.values { busy.formUnion(await worker.busyJobIDs()) }
        return busy
    }

    /// True while the engine keeps the Mac from idle sleep.
    var keepsMacAwake: Bool { activity != nil }

    /// The pause each worker reports (tests).
    func workerPausesForTesting() async -> [String: PauseReason?] {
        var result: [String: PauseReason?] = [:]
        for snapshot in await snapshots() { result[snapshot.id] = snapshot.pause }
        return result
    }

    /// Runs `body` with the destinations lock held (destination changes and clean-card wait for it).
    func withDestinationsLockHeld<T>(_ body: () async throws -> T) async rethrows -> T {
        try await withDestinationsLock(body)
    }
}

// MARK: - Recovery

/// Access for the recovery (`Engine+Recovery.swift` and `Recovery/`) to members that are private to this file.
extension Engine {
    var vault: KeyVault { keyVault }
    var isImporting: Bool { importTask != nil }
    var isSettingUpKeys: Bool { settingUpKeys }
    var hasStarted: Bool { started }
    var catalogChanges: UInt64 { changes.value }
    var libraryState: LibraryState { state.library ?? LibraryState() }

    func changeLibraryState(_ change: (inout LibraryState) -> Void) {
        var library = libraryState
        change(&library)
        guard library != state.library else { return }
        state.library = library
        state.save(to: config.stateURL)
        hub.emit(.recoveryChanged)
    }

    var lastCatalogCopy: Date? { state.lastSnapshotRun }

    /// Kept across launches.
    var placeToChange: PlaceToChange? {
        get { state.placeToChange }
        set {
            guard newValue != state.placeToChange else { return }
            state.placeToChange = newValue
            state.save(to: config.stateURL)
            hub.emit(.spaceChanged)
        }
    }

    /// The next daily chore makes a catalog copy, also when nothing changes until then.
    func forgetLastCatalogCopy() {
        state.lastSnapshotRun = nil
        state.snapshotFingerprint = nil
        state.save(to: config.stateURL)
    }

    /// Saves the public keys of a recovered library. Its catalog has them too, so a stop before this loses nothing.
    func adoptRecipients(_ recipients: [String]) throws {
        config.recipients = recipients
        try saveConfig()
        try? keyVault.delete(account: Self.pendingKeysAccount)
        try? FileManager.default.removeItem(at: config.pendingWrappedKeyURL)
    }

    /// Runs `body` while no import, reconcile or catalog copy prepares uploads.
    func withStagingHeld<T>(_ body: () async throws -> T) async rethrows -> T {
        await stageLock.lock()
        do {
            let value = try await body()
            await stageLock.unlock()
            return value
        } catch {
            await stageLock.unlock()
            throw error
        }
    }

    func stopUploadWorkers() async {
        let current = workers
        workers = [:]
        for worker in current.values { await worker.stop() }
    }

    func startUploadWorkers() {
        guard started else { return }
        for settings in config.destinations where workers[settings.id] == nil { startWorker(settings) }
    }
}

// MARK: - Sharing

/// Access for `Engine+Sharing.swift` to members that are private to this file.
extension Engine {
    var secretVault: KeyVault { keyVault }
    var shareClock: @Sendable () -> Date { clock }
    var engineState: EngineState { state }
    func changeState(_ change: (inout EngineState) -> Void) {
        change(&state)
        state.save(to: config.stateURL)
    }
    /// False when the copy of the library data could not be made.
    func snapshotNow() async -> Bool { await runCatalogBackupQuietly() }
    func workerSnapshots() async -> [WorkerSnapshot] { await snapshots() }
}

// MARK: - Empty card

/// Access for `Engine+EmptyCard.swift` to members that are private to this file.
extension Engine {
    func cardSession(_ id: String) -> CardSession? { sessions[id] }

    /// Changes what is known of a mounted card; the app hears of it.
    func changeCardSession(_ id: String, _ change: (inout CardSession) -> Void) {
        guard var session = sessions[id] else { return }
        change(&session)
        sessions[id] = session
        hub.emit(.cardInserted(summary(session)))
    }
}
