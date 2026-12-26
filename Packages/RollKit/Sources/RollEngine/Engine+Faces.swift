import CoreGraphics
import Foundation
import Network
import RollCore
import RollIngest
import Synchronization

// MARK: - Faces

extension Engine {
    public func faceScanProgress() async -> FaceScanProgress {
        faces.progress()
    }

    public func mergePeople(_ ids: [Int64], into target: Int64) async throws {
        try requireChangesAllowed()
        try await faces.mergePeople(ids, into: target)
    }

    public func setPersonHidden(id: Int64, hidden: Bool) async throws {
        try requireChangesAllowed()
        try await faces.setPersonHidden(id: id, hidden: hidden)
    }

    public func faceCropURL(faceID: Int64) async throws -> URL {
        try await faces.cropURL(faceID: faceID)
    }

    /// A purge removed faces: the matcher reads the people's faces again.
    func purgedFaces() {
        Task { await faces.forgetModels() }
    }

    /// Starts a face scan, or one more pass after the running one (new photos).
    func scheduleFaceScan() async {
        await faces.schedule()
    }

    /// Tests: schedules a scan and waits until no scan runs.
    func waitForFaceScan() async {
        await faces.schedule()
        await faces.waitUntilIdle()
    }
}

/// Where the face model comes from and how it runs. Tests replace it with a fake embedder.
struct FaceModelProvider: Sendable {
    /// True when the model file is in place (no download needed).
    var isReady: @Sendable (_ appSupport: URL) -> Bool
    /// Downloads and checks the model when needed; returns its file.
    var prepare: @Sendable (_ appSupport: URL) async throws -> URL
    var makeEmbedder: @Sendable (_ modelURL: URL) throws -> any FaceEmbedding

    /// AuraFace-v1 from the official repository, pinned in `FaceModelStore`, run by `FaceEmbedder`.
    static let live = FaceModelProvider(
        isReady: { FaceModelStore.isInstalled(appSupport: $0) },
        prepare: { try await FaceModelStore.install(appSupport: $0) },
        makeEmbedder: { try FaceEmbedder(modelURL: $0) })
}

/// Finds the faces in every photo, in the background, one photo at a time, oldest first, and assigns
/// them to people with `FaceClusterer`. Each photo is saved in one transaction and marked with
/// `asset.facesScannedAt`, so a scan that stops (quit, low battery) goes on where it stopped and never
/// scans a photo twice. At most one scan runs. RAW photos use the 2560 px preview made at import (or
/// the RAW file's embedded preview), never a full RAW decode.
///
/// Every change to people (rename, merge, hide) goes through this actor too: a face is assigned and
/// saved with no suspension in between, so it never lands on a person that a merge just removed.
actor FaceScanner {
    /// Photos fetched per catalog read.
    static let batchSize = 16
    /// How long the scan waits before it checks the battery again.
    static let batteryWait: Duration = .seconds(60)
    /// The People tab reloads after this many photos or seconds of scanning.
    static let changeEveryPhotos = 20
    static let changeEverySeconds: TimeInterval = 10

    static let downloadingMessage = "Downloading the face model"
    static let lowBatteryMessage = "Finding faces waits while the battery is low."
    /// Waits before the next try after a failed model download: the last one repeats. A network change
    /// tries again at once.
    static let retryDelays: [Duration] = [.seconds(5 * 60), .seconds(30 * 60), .seconds(2 * 3600)]

    nonisolated let catalog: Catalog
    nonisolated let thumbsRoot: URL
    private let appSupport: URL
    private let provider: FaceModelProvider?
    private let batteryLow: @Sendable () -> Bool
    private let onChange: @Sendable () -> Void
    private let detect: @Sendable (CGImage) throws -> [DetectedFace]
    private let retrySleep: @Sendable (Duration) async throws -> Void
    private let watchNetwork: Bool
    private nonisolated let status: Mutex<(modelReady: Bool, message: String?)>

    /// Loaded when a scan starts and released when it ends.
    private var embedder: (any FaceEmbedding)?
    /// Every person's faces, loaded on first use in a scan and kept up to date; nil after a merge (load again).
    private var models: [Int64: PersonModel]?
    private var task: Task<Void, Never>?
    private var again = false
    private var stopped = false
    private var paused = false
    /// Failed model downloads in a row.
    private var prepareFailures = 0
    /// The wait before the next try after a failed download.
    private var retryTask: Task<Void, Never>?
    /// Watches the network while a download retry waits.
    private var networkWatcher: NetworkChangeWatcher?

    init(
        catalog: Catalog, appSupport: URL, thumbsRoot: URL, provider: FaceModelProvider?,
        batteryLow: (@Sendable () -> Bool)?, detect: (@Sendable (CGImage) throws -> [DetectedFace])? = nil,
        retrySleep: (@Sendable (Duration) async throws -> Void)? = nil, watchNetwork: Bool = false,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.catalog = catalog
        self.appSupport = appSupport
        self.thumbsRoot = thumbsRoot
        self.provider = provider
        self.batteryLow = batteryLow ?? {
            let battery = PowerNetworkPolicy.readBattery()
            return battery.onBattery && (battery.level ?? 1) < PowerNetworkPolicy.lowBatteryLevel
        }
        self.onChange = onChange
        self.detect = detect ?? { try FaceDetector.detect(cgImage: $0) }
        self.retrySleep = retrySleep ?? { try await Task.sleep(for: $0) }
        self.watchNetwork = watchNetwork
        self.status = Mutex((provider?.isReady(appSupport) ?? false, nil))
    }

    nonisolated func progress() -> FaceScanProgress {
        let counts = (try? catalog.faceScanCounts()) ?? (done: 0, total: 0)
        let (ready, message) = status.withLock { $0 }
        return FaceScanProgress(done: counts.done, total: counts.total, modelReady: ready, message: message)
    }

    // MARK: - Running

    /// Starts a scan; while one runs, it makes one more pass when it ends. Does nothing without a model provider.
    func schedule() {
        guard !stopped, !paused, provider != nil else { return }
        if task != nil {
            again = true
            return
        }
        task = Task { await self.run() }
    }

    /// Stops the scan after the photo in progress; no scan starts again.
    func stop() async {
        stopped = true
        retryTask?.cancel()
        retryTask = nil
        networkWatcher = nil
        task?.cancel()
        while let running = task { await running.value }
    }

    func waitUntilIdle() async {
        while let running = task { await running.value }
    }

    // MARK: Recovery

    /// Ends the scan after the photo in progress, until `resume`: the whole catalog is about to be replaced.
    func pause() async {
        paused = true
        task?.cancel()
        while let running = task { await running.value }
    }

    func resume() {
        paused = false
        forgetModels()
        schedule()
    }

    /// The network changed: a download retry that waits runs now.
    func networkChanged() {
        guard retryTask != nil else { return }
        retryTask?.cancel()
        retryTask = nil
        schedule()
    }

    private func scheduleRetry() {
        let delay = Self.retryDelays[min(prepareFailures, Self.retryDelays.count - 1)]
        prepareFailures += 1
        retryTask?.cancel()
        let sleep = retrySleep
        retryTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            await self?.retryAfterWait()
        }
        if watchNetwork, networkWatcher == nil {
            networkWatcher = NetworkChangeWatcher { [weak self] in Task { await self?.networkChanged() } }
        }
    }

    private func retryAfterWait() {
        retryTask = nil
        schedule()
    }

    private func run() async {
        repeat {
            again = false
            await scanPending()
        } while again && !stopped && !paused && !Task.isCancelled
        task = nil
    }

    private func scanPending() async {
        guard let provider, (try? catalog.assetsNeedingFaceScan(limit: 1).isEmpty) == false else { return }
        if embedder == nil {
            if !provider.isReady(appSupport) { setStatus(ready: false, message: Self.downloadingMessage) }
            retryTask?.cancel()
            retryTask = nil
            do {
                let url = try await provider.prepare(appSupport)
                embedder = try provider.makeEmbedder(url)
                setStatus(ready: true, message: nil)
                prepareFailures = 0
                networkWatcher = nil
            } catch {
                setStatus(ready: provider.isReady(appSupport), message: Self.describe(error))
                if !stopped && !(error is CancellationError) { scheduleRetry() }
                return
            }
        }
        var changed = 0
        var lastChange = Date()
        /// Photos left for a later scan in this pass (a detection error, or deleted while scanned).
        var skipped = Set<Int64>()
        defer {
            if changed > 0 {
                do {
                    try consolidate()
                } catch {
                    setStatus(ready: true, message: Self.describe(error))
                }
                onChange()
            }
            // The model holds about 260 MB and the people's faces 2 KB each: free them between scans.
            embedder = nil
            models = nil
        }
        while !stopped && !Task.isCancelled {
            if batteryLow() {
                setStatus(ready: true, message: Self.lowBatteryMessage)
                try? await Task.sleep(for: Self.batteryWait)
                continue
            }
            setStatus(ready: true, message: nil)
            let batch: [Asset]
            do {
                batch = try catalog.assetsNeedingFaceScan(limit: Self.batchSize, excluding: skipped)
            } catch {
                setStatus(ready: true, message: Self.describe(error))
                return
            }
            if batch.isEmpty { return }
            for asset in batch {
                if stopped || Task.isCancelled || batteryLow() { break }
                do {
                    try await scan(asset)
                } catch is DetectionFailed {
                    // Vision failed on this photo: it stays unscanned and is tried again in the next scan.
                    if let id = asset.id { skipped.insert(id) }
                    continue
                } catch CatalogError.notFound {
                    // The photo was deleted while it was scanned.
                    if let id = asset.id { skipped.insert(id) }
                    continue
                } catch {
                    // The model or the catalog failed: stop, and try again on the next schedule.
                    setStatus(ready: true, message: Self.describe(error))
                    return
                }
                changed += 1
                if changed % Self.changeEveryPhotos == 0 || Date().timeIntervalSince(lastChange) >= Self.changeEverySeconds {
                    onChange()
                    lastChange = Date()
                }
            }
        }
    }

    private struct DetectionFailed: Error {}

    /// Finds, embeds, assigns and saves the faces of one photo. A photo without a readable image is
    /// saved with no faces, so it is not tried again and again. A detection error throws
    /// `DetectionFailed` and saves nothing.
    private func scan(_ asset: Asset) async throws {
        guard let assetID = asset.id, let embedder else { return }
        let thumbsRoot = self.thumbsRoot
        let detect = self.detect
        let detected = await Task.detached(priority: .utility) { () -> (ImageBox?, [DetectedCrop])? in
            guard let image = Self.image(for: asset, thumbsRoot: thumbsRoot) else { return (nil, []) }
            guard let faces = try? detect(image) else { return nil }
            return (ImageBox(image: image), faces.map { DetectedCrop(face: $0, crop: FaceDetector.alignedCrop(cgImage: image, face: $0)) })
        }.value
        guard let (image, found) = detected else { throw DetectionFailed() }
        let embeddings = found.isEmpty ? [] : try embedder.embed(found.map(\.crop))
        guard embeddings.count == found.count else {
            throw FaceModelError.invalidModel("The model gave \(embeddings.count) vectors for \(found.count) faces.")
        }

        // From here to the save, no suspension: the people cannot change in between.
        var people = try loadModels()
        var taken = Set<Int64>()
        var newFaces: [NewFace] = []
        for (detected, embedding) in zip(found, embeddings) {
            let record = FaceRecord(id: nil, embedding: embedding, captureDate: asset.captureDate, assetID: assetID)
            // Two faces in one photo are two people.
            let candidates = people.values.filter { !taken.contains($0.id) }
            let decision = FaceClusterer.decide(face: record, quality: detected.face.quality, people: candidates)
            var personID: Int64?
            if case .person(let id) = decision {
                personID = id
                taken.insert(id)
            }
            newFaces.append(NewFace(
                rect: detected.face.rect, quality: detected.face.quality, embedding: embedding, personID: personID,
                startsPerson: decision == .newPerson))
        }
        let saved = try catalog.saveFaces(assetID: assetID, faces: newFaces, scannedAt: Date())
        for face in saved {
            guard let personID = face.personID else { continue }
            people[personID, default: PersonModel(id: personID, faces: [])].faces.append(
                FaceRecord(id: face.id, embedding: face.embedding, captureDate: face.captureDate, assetID: face.assetID))
        }
        models = people

        // The picture of each new cover face, while the photo is loaded: the photo details read it from disk.
        if let image, !saved.isEmpty {
            let covers = (try? catalog.coverFaceIDs(personIDs: Set(saved.compactMap(\.personID)))) ?? []
            for face in saved where covers.contains(face.id) {
                let url = Self.cropFile(thumbsRoot: thumbsRoot, faceID: face.id)
                guard !FileManager.default.fileExists(atPath: url.path),
                      let data = try? FaceDetector.faceThumbnailJPEG(cgImage: image.image, rect: face.rect)
                else { continue }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private struct DetectedCrop: @unchecked Sendable {
        // @unchecked: CGImage is immutable.
        var face: DetectedFace
        var crop: CGImage
    }

    private struct ImageBox: @unchecked Sendable {
        // @unchecked: CGImage is immutable.
        var image: CGImage
    }

    /// `thumbs/faces/<faceID>.jpg`.
    static func cropFile(thumbsRoot: URL, faceID: Int64) -> URL {
        thumbsRoot.appendingPathComponent("faces", isDirectory: true).appendingPathComponent("\(faceID).jpg", isDirectory: false)
    }

    private func loadModels() throws -> [Int64: PersonModel] {
        if let models { return models }
        var loaded: [Int64: PersonModel] = [:]
        for face in try catalog.facesWithPeople() {
            guard let personID = face.personID else { continue }
            loaded[personID, default: PersonModel(id: personID, faces: [])].faces.append(
                FaceRecord(id: face.id, embedding: face.embedding, captureDate: face.captureDate, assetID: face.assetID))
        }
        models = loaded
        return loaded
    }

    /// Merges unnamed people that are one person split in two (`FaceClusterer.mergeSuggestions`), and unnamed people
    /// that are a split of an ignored person into that person: they stay ignored. The scan never merges a named or an
    /// ignored person into anybody, and nobody into a named one. Returns the merges.
    @discardableResult
    func consolidate() throws -> Int {
        let free = try catalog.unnamedShownPersonIDs(), ignored = try catalog.hiddenPersonIDs()
        let all = Array(try loadModels().values)
        let merges = FaceClusterer.mergeSuggestions(
            all.filter { free.contains($0.id) }, ignored: all.filter { ignored.contains($0.id) },
            named: all.filter { !free.contains($0.id) && !ignored.contains($0.id) })
        for merge in merges {
            try catalog.mergePeople([merge.from], into: merge.into)
        }
        if !merges.isEmpty { models = nil }
        return merges.count
    }

    private nonisolated func setStatus(ready: Bool, message: String?) {
        status.withLock { $0 = (ready, message) }
    }

    static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    /// The photo's 2560 px preview from the import, else its local original (RAW: the embedded preview).
    static func image(for asset: Asset, thumbsRoot: URL) -> CGImage? {
        let preview = ImportPipeline.thumbnailURL(root: thumbsRoot, contentHash: asset.contentHash, tier: .preview)
        let fm = FileManager.default
        if fm.fileExists(atPath: preview.path),
           let image = try? FaceDetector.image(contentsOf: preview, maxPixelSize: ThumbTier.preview.rawValue) {
            return image
        }
        guard let path = asset.localPath, fm.fileExists(atPath: path) else { return nil }
        return try? FaceDetector.image(contentsOf: URL(fileURLWithPath: path), maxPixelSize: ThumbTier.preview.rawValue)
    }

    // MARK: - People

    func renamePerson(id: Int64, name: String) throws {
        let survivor = try catalog.renameOrMergePerson(id: id, name: name)
        if survivor != id { models = nil }
    }

    func mergePeople(_ ids: [Int64], into target: Int64) throws {
        try catalog.mergePeople(ids, into: target)
        models = nil
        onChange()
    }

    func setPersonHidden(id: Int64, hidden: Bool) throws {
        try catalog.setPersonHidden(id: id, hidden: hidden)
        onChange()
    }

    /// Faces were removed outside the scanner (a purge): read the people's faces again on the next match.
    func forgetModels() {
        models = nil
    }

    // MARK: - Face pictures

    /// `thumbs/faces/<faceID>.jpg`, 256 px square, made on first use.
    nonisolated func cropURL(faceID: Int64) async throws -> URL {
        let url = Self.cropFile(thumbsRoot: thumbsRoot, faceID: faceID)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let catalog = self.catalog
        let thumbsRoot = self.thumbsRoot
        try await Task.detached(priority: .userInitiated) {
            guard let face = try catalog.face(id: faceID) else { throw CatalogError.notFound("face \(faceID)") }
            guard let asset = try catalog.asset(id: face.assetID) else { throw CatalogError.notFound("asset \(face.assetID)") }
            guard let image = Self.image(for: asset, thumbsRoot: thumbsRoot) else {
                throw EngineError.originalMissing(asset.originalName)
            }
            let data = try FaceDetector.faceThumbnailJPEG(cgImage: image, rect: face.rect)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }.value
        return url
    }
}

/// Decides when a network change should retry: only on a change from no usable network to a usable
/// one. The first update only records the state (`NWPathMonitor` sends one at once after `start`), so
/// it never cuts a backoff wait short.
struct NetworkTransition: Sendable {
    private var lastSatisfied: Bool?

    /// True when this update turns a network that was not usable into a usable one.
    mutating func update(satisfied: Bool) -> Bool {
        defer { lastSatisfied = satisfied }
        guard let last = lastSatisfied else { return false }
        return !last && satisfied
    }
}

/// Calls `onChange` when the network goes from not usable to usable (see `NetworkTransition`).
final class NetworkChangeWatcher: Sendable {
    private final class State: Sendable {
        let transition = Mutex(NetworkTransition())
    }

    private let monitor = NWPathMonitor()

    init(onChange: @escaping @Sendable () -> Void) {
        let state = State()
        monitor.pathUpdateHandler = { path in
            let satisfied = path.status == .satisfied
            if state.transition.withLock({ $0.update(satisfied: satisfied) }) { onChange() }
        }
        monitor.start(queue: DispatchQueue(label: "app.roll.engine.faces.network"))
    }

    deinit { monitor.cancel() }
}
