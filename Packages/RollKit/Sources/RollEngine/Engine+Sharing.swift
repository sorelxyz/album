import CryptoKit
import Foundation
import RollCore
import RollCrypto
import RollShare
import RollSync

/// Links to albums. The catalog keeps what every link is for and what is stored of it; `ShareRunner` does the work.
extension Engine {
    static let shareSecretAccount = "share-storage"

    /// Whether this Mac may make, change or stop links: only the active Mac may, because two Macs that write the list of
    /// one link would undo each other's work.
    func mayChangeShares() -> Bool {
        (engineHooks.sharing.mayChange?() ?? true) && (try? requireChangesAllowed()) != nil
    }

    /// A link that another Mac stopped opens again when this one writes its list. So before a file goes up or a list changes, a backup
    /// place says that this is still the active Mac. What the user asks for is saved meanwhile, and a stop does not wait.
    var linksWaitForPlace: Bool {
        hasPlacesToAsk && mayChangeShares() && (!knowsWhoIsActive || recovery.linksWaitUntil.map { $0 > .now } == true)
    }

    /// Asked right before a list is written. This Mac can run for an hour without a question, so an older answer than `answerLasts` does not
    /// count, and the places are asked again. When nobody answers, the links wait until one does (`noteAnswer`), and look again after
    /// the same time: an answer that says nothing about the active Mac is followed by no other question for an hour.
    func mayWriteLinks() async -> Bool {
        let lasts = engineHooks.sharing.answerLasts, oldest = ContinuousClock.now - lasts
        func isHeard() -> Bool { recovery.understoodAt.map { $0 >= oldest } ?? false }
        guard mayChangeShares(), !linksWaitForPlace else { return false }
        guard hasPlacesToAsk, !isHeard() else { return true }
        // A question that nobody answered is asked again later (`askAgainIfDue`).
        if recovery.askTask == nil, recovery.asksAgainAt == nil { await askQuickly(maxAge: .zero) }
        // The link did not wait for the end of the question.
        if Task.isCancelled { return false }
        guard isHeard() else {
            recovery.linksWaitUntil = .now + lasts
            return false
        }
        return mayChangeShares() && !linksWaitForPlace
    }

    /// A place said who is active. Without the library, nothing for a link goes on.
    func tellLinks() {
        guard let runner = shareRunner else { return }
        let mayChange = mayChangeShares()
        Task { if mayChange { await runner.wake() } else { await runner.letGo() } }
    }

    private func requireActiveMac() throws {
        guard engineHooks.sharing.mayChange?() ?? true else { throw EngineError.sharingOnOtherMac }
        try requireChangesAllowed()
    }

    // MARK: - Links

    public func shares() async throws -> [ShareSummary] {
        let waiting = await shareRunner?.waiting
        let losing = linksWaitForPlace ? try Set(catalog.deletedAssetsInShares().keys) : []
        return try catalog.shareOverviews().map {
            var share = try Self.summary($0, waiting: waiting)
            // What visitors get still names a photo that left. A link that waits for the user says more than that.
            if losing.contains(share.id), share.isOpen || share.mayBeOpen {
                switch share.state {
                case .ready, .preparing: share.waits = share.waits == .look ? .look : .listOfPhotos
                case .stopping, .failed: break
                }
            }
            return share
        }
    }

    /// Throws when the link cannot be read. Without it in the list, the app would say that it is gone, and people could
    /// still open it.
    static func summary(_ overview: Catalog.ShareOverview, waiting: ShareWait? = nil) throws -> ShareSummary {
        let share = overview.share
        guard let url = share.url else { throw EngineError.shareUnreadable(share.title) }
        let stored = Dictionary(grouping: overview.files.filter(\.isStored), by: \.assetID)
        let items = overview.items.filter { $0.record.leftOut == nil }
        let done = items.count { item in
            let files = stored[item.record.assetID] ?? []
            return ShareContent.roles(kind: item.kind, name: item.name, allowsRAW: share.allowsRAW).allSatisfy { role in
                files.contains { $0.role == role && $0.source == ShareContent.source(of: role, item.record.source) }
            }
        }
        let interrupted = overview.items.filter { $0.record.leftOut == .interrupted }.map(\.name)
        let state: ShareSummary.State = switch share.state {
        case .stopping: .stopping
        case .working: share.problem.map { .failed($0) } ?? .preparing(done: done, total: items.count)
        case .ready: share.problem.map { .failed($0) } ?? .ready
        case .held: .failed(share.problem ?? ShareWords.unfinished)
        }
        return ShareSummary(
            id: share.id, collection: overview.collection, title: share.title, url: url, hasPassword: share.hasPassword,
            allowsRAW: share.allowsRAW, state: state, changesSince: changes(overview),
            leftOut: overview.items.filter { ![nil, .interrupted].contains($0.record.leftOut) }.map(\.name), isOpen: share.isOpen,
            problem: share.state == .stopping ? share.problem : nil,
            waits: waits(share, waiting),
            bucket: ShareBucket(
                endpoint: share.endpoint, region: share.region, bucket: share.bucket, publicAddress: SharePlace.ownAddress(share)),
            rawFiles: items.count { ShareContent.roles(kind: $0.kind, name: $0.name, allowsRAW: share.allowsRAW).contains(.raw) },
            mayBeOpen: share.mayBeOpen, interrupted: interrupted.isEmpty ? nil : interrupted)
    }

    private static func waits(_ share: ShareRecord, _ waiting: ShareWait?) -> ShareWait? {
        switch share.state {
        case .held where share.listMark == .kept, .working where share.listMark == .kept: .look
        case .held: .user
        case .working: waiting
        case .ready, .stopping: nil
        }
    }

    private static func changes(_ overview: Catalog.ShareOverview) -> Int {
        guard overview.collection != nil else { return 0 }
        let shared = Dictionary(uniqueKeysWithValues: overview.items.map { ($0.record.assetID, $0.record.source) })
        let album = Dictionary(uniqueKeysWithValues: overview.album.compactMap { item in
            item.asset.id.map { ($0, ShareContent.source(item)) }
        })
        let addedOrEdited = album.count { shared[$0.key] != $0.value }
        return addedOrEdited + shared.keys.count { album[$0] == nil }
    }

    public func sharePreview(collection: String) async throws -> SharePlan {
        guard let album = try catalog.albumForSharing(name: collection), !album.items.isEmpty
        else { throw EngineError.nothingToShare(collection) }
        return await ShareContent.plan(album.name, album.items, limit: engineHooks.sharing.maximumVideoBytes)
    }

    public func createShare(collection: String, password: String?, allowsRAW: Bool) async throws -> ShareSummary {
        try requireActiveMac()
        guard let settings = currentConfig.shareStorage else { throw EngineError.shareStorageMissing }
        guard settings.isTested else { throw EngineError.shareStorageNotTested }
        try SharePlace.refuseBackup(settings, destinations: currentConfig.destinations)
        if let password, let problem = SharePasswordRules.check(password) {
            throw EngineError.sharePasswordRefused(problem.words)
        }
        guard let album = try catalog.albumForSharing(name: collection) else { throw EngineError.nothingToShare(collection) }
        // It takes a moment on purpose, so not on the engine's own thread.
        let secret = try await Task.detached { try ShareSecret.make(password: password) }.value
        let id = ShareLink.newShareID()
        let items = await shareItems(id, album.items, before: nil)
        guard items.contains(where: { $0.leftOut == nil }) else { throw EngineError.nothingToShare(album.name) }
        let share = ShareRecord(
            id: id, collectionID: album.id, title: album.name, createdAt: currentDate(), allowsRAW: allowsRAW,
            hasPassword: secret.hasPassword, linkKey: secret.linkKey, salt: secret.salt,
            shareKey: secret.shareKey.withUnsafeBytes { Data($0) }, endpoint: settings.endpoint, region: settings.region,
            bucket: settings.bucket, publicAddress: SharePlace.publicAddress(settings))
        // Both can have changed during the two waits.
        try requireActiveMac()
        guard currentConfig.shareStorage == settings else { throw EngineError.shareStorageNotTested }
        guard try catalog.insertShare(share, items: items) else { throw EngineError.alreadyShared(album.name) }
        scheduleShareSnapshot()
        await shareRunner?.wake(id)
        emitEvent(.sharesChanged)
        guard let overview = try catalog.shareOverviews().first(where: { $0.share.id == id }) else { throw EngineError.unknownShare }
        return try Self.summary(overview)
    }

    public func updateShare(id: String) async throws {
        try requireActiveMac()
        guard let overview = try catalog.shareOverviews().first(where: { $0.share.id == id }) else { throw EngineError.unknownShare }
        guard overview.share.state != .stopping else { throw EngineError.shareIsStopping }
        guard let name = overview.collection else { throw EngineError.sharedAlbumGone }
        let items = await shareItems(id, overview.album, before: overview)
        guard items.contains(where: { $0.leftOut == nil }) else { throw EngineError.nothingToShare(name) }
        try requireActiveMac()
        guard try catalog.requestShareUpdate(id: id, title: name, items: items, now: currentDate())
        else { throw EngineError.shareIsStopping }
        await shareRunner?.interrupt(id)
        emitEvent(.sharesChanged)
    }

    public func stopShare(id: String) async throws {
        try requireActiveMac()
        guard try catalog.share(id: id) != nil else { throw EngineError.unknownShare }
        try catalog.requestShareStop(id: id)
        scheduleShareSnapshot()
        // Whatever goes up now can wait: people can open this link until its files are gone.
        await shareRunner?.interrupt()
        await shareRunner?.wake(id)
        emitEvent(.sharesChanged)
    }

    /// The photos and videos of a link in their order. A video that is too large stays outside from the start.
    private func shareItems(_ id: String, _ album: [AlbumItem], before: Catalog.ShareOverview?) async -> [ShareItemRecord] {
        let stored = Set((before?.files ?? []).filter { $0.role == .video && $0.isStored }.map(\.assetID))
        // Its video was made before, and was too large: it is not made again.
        let known = Set((before?.items ?? []).filter { $0.record.leftOut == .size }.map(\.record.assetID))
        let tooLarge = await ShareContent.tooLarge(
            album, limit: engineHooks.sharing.maximumVideoBytes, knownGood: stored.union(known)).union(known)
        return album.enumerated().compactMap { position, item in
            item.asset.id.map {
                ShareItemRecord(
                    shareID: id, assetID: $0, position: position, source: ShareContent.source(item),
                    leftOut: tooLarge.contains($0) ? .size : nil)
            }
        }
    }

    /// Photos went to Recently Deleted: they leave every link at once, before any upload goes on.
    func takeDeletedPhotosFromLinks() {
        guard let runner = shareRunner, (try? catalog.deletedAssetsInShares())?.isEmpty == false else { return }
        Task { await runner.interrupt() }
    }

    /// Only after a stop that did not work: a link that can be stopped has to be stopped.
    public func forgetShare(id: String) async throws {
        try requireActiveMac()
        guard let share = try catalog.share(id: id) else { throw EngineError.unknownShare }
        guard share.state == .stopping, share.problem != nil else { throw EngineError.shareCannotBeForgotten }
        try catalog.deleteShare(id: id)
        scheduleShareSnapshot()
        await shareRunner?.removeClearCopies()
        emitEvent(.sharesChanged)
    }

    /// "Try again" for the videos that Album or the Mac did not survive. An update of the link does not try them.
    public func retryShareVideos(id: String) async throws {
        try requireActiveMac()
        guard try catalog.share(id: id) != nil else { throw EngineError.unknownShare }
        guard try catalog.retryInterruptedShareVideos(id: id) else { return }
        await shareRunner?.interrupt(id)
        emitEvent(.sharesChanged)
    }

    // MARK: - Storage

    public func shareStorage() async -> ShareStorageSettings? { currentConfig.shareStorage }

    /// First the test, and then the save: the links that exist keep the address and the key that work.
    public func testShareStorage(_ settings: ShareStorageSettings, secret: String?) async throws -> DestinationTestResult {
        try requireActiveMac()
        let hooks = engineHooks.sharing, before = currentConfig.shareStorage
        var new = try SharePlace.checked(settings, allowsHTTP: hooks.allowsHTTP)
        try refuseUsedPlace(new)
        let typed = secret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = try typed.isEmpty ? readShareSecret(mayAsk: true) ?? "" : typed
        guard !key.isEmpty else { throw EngineError.invalidShareStorage("Enter the secret key.") }
        let result = await ShareStorageTest(
            settings: new, store: makeShareStore(new, key), read: hooks.read ?? ShareStorageTest.network, settle: hooks.settle
        ).run()
        guard result.ok else { return result }
        new.isTested = true
        let isSaved = try await withDestinationsLockHeld {
            guard currentConfig.shareStorage == before else { return false }
            try requireActiveMac()
            try refuseUsedPlace(new)
            try saveShareStorage(new, secret: typed.isEmpty ? nil : typed)
            return true
        }
        guard isSaved else { return DestinationTestResult(ok: false, message: "The settings changed during the test. Test again.") }
        for share in try catalog.shares() { await shareRunner?.wake(share.id) }
        emitEvent(.sharesChanged)
        return result
    }

    /// Not the bucket or the key of a backup, and not another bucket than the one with the links.
    private func refuseUsedPlace(_ settings: ShareStorageSettings) throws {
        try SharePlace.refuseBackup(settings, destinations: currentConfig.destinations)
        if currentConfig.destinations.contains(where: { SharePlace.isSameKey($0, as: settings) }) {
            throw EngineError.invalidShareStorage("This key is for your backup. Make a key only for sharing.")
        }
        let links = try catalog.shares()
        if let other = links.first(where: { $0.bucket != settings.bucket }) { throw EngineError.shareStorageInUse(other.bucket) }
        if let other = links.first(where: { $0.endpoint != settings.endpoint }) {
            throw EngineError.invalidShareStorage(
                "Your links use the endpoint “\(other.endpoint)”. Enter this endpoint again, or stop the links first.")
        }
    }

    /// The key, the settings and the address of the links: all of them, or none.
    private func saveShareStorage(_ new: ShareStorageSettings, secret: String?) throws {
        let vault = secretVault, account = Self.shareSecretAccount, old = currentConfig.shareStorage
        var takeBack: [() -> Void] = []
        do {
            if let secret {
                let previous = try vault.secret(account: account)
                takeBack.append {
                    if let previous { try? vault.storeSecret(previous, account: account) } else { try? vault.delete(account: account) }
                }
                try vault.storeSecret(secret, account: account)
            }
            try changeConfig { $0.shareStorage = new }
            takeBack.append { try? self.changeConfig { $0.shareStorage = old } }
            try catalog.setSharePublicAddress(SharePlace.publicAddress(new), endpoint: new.endpoint, bucket: new.bucket)
        } catch {
            for step in takeBack.reversed() { step() }
            throw error
        }
    }

    private func readShareSecret(mayAsk: Bool) throws -> String? {
        let account = Self.shareSecretAccount
        if let read = engineHooks.readSecret { return try read(account, mayAsk) }
        return mayAsk ? try secretVault.secret(account: account) : try secretVault.secretWithoutAsking(account: account)
    }

    private func makeShareStore(_ settings: ShareStorageSettings, _ secret: String) -> any ShareStore {
        if let make = engineHooks.sharing.store { return make(settings, secret) }
        return S3ShareStore(
            settings: ShareStoreSettings(
                endpoint: settings.endpoint, region: settings.region, bucket: settings.bucket, accessKeyID: settings.accessKeyID),
            secretAccessKey: secret)
    }

    /// A backup in the public bucket would be there for everybody. The caller holds the lock of the destinations.
    func refuseShareStorage(_ destination: DestinationSettings) throws {
        // The links count too: a recovery brings them back, and not the settings of their storage.
        let used = try catalog.shares().map(SharePlace.settings) + [currentConfig.shareStorage].compactMap(\.self)
        // A place that was there before the links came back still takes a new key: its backup has to go on.
        let isThere = currentConfig.destinations.contains { $0.id == destination.id && $0.sameLocation(as: destination) }
        if !isThere, used.contains(where: { SharePlace.isSameBucket(destination.endpoint, destination.bucket, as: $0) }) {
            throw EngineError.backupInShareStorage
        }
        if let share = currentConfig.shareStorage, SharePlace.isSameKey(destination, as: share) {
            throw EngineError.invalidDestination("This key is for shared albums. Make another key for the backup.")
        }
    }

    // MARK: - Runner

    func startSharing() {
        let hub = self.hub
        let runner = ShareRunner(ShareRunner.Context(
            catalog: catalog, folder: currentConfig.sharesURL, hooks: engineHooks.sharing,
            clock: shareClock,
            mayChange: { [weak self] in await self?.mayChangeShares() ?? false },
            waitsForPlace: { [weak self] in await self?.linksWaitForPlace ?? false },
            confirm: { [weak self] in await self?.mayWriteLinks() ?? false },
            pause: { [weak self] in await self?.uploadPolicy.pauseReason(needsNetwork: true) },
            backupWaits: { [weak self] in await self?.backupWaits() ?? true },
            mayEncode: { [weak self] in await self?.mayEncodeForLinks ?? false },
            store: { [weak self] share in
                guard let self else { throw CancellationError() }
                return try await self.shareStore(for: share)
            },
            withOriginal: { [weak self] assetID, work in
                guard let self else { throw CancellationError() }
                try await self.withOriginal(assetID: assetID, work)
            },
            onFirstList: { [weak self] in await self?.scheduleShareSnapshot() },
            onChange: { hub.emit(.sharesChanged) }))
        shareRunner = runner
        Task { await runner.start() }
        resumeShareSnapshot()
    }

    /// Returns when no link is worked on. After a recovery the numbers of the photos mean others: work from before would
    /// give a link the wrong ones.
    func stopSharing() async {
        await shareRunner?.stop()
        shareRunner = nil
    }

    /// The backup goes first: an import runs, or a file waits for a place that takes files. The small copies do not count:
    /// they come last in every place (`dueJobs`), and in a large library they take days.
    private func backupWaits() async -> Bool {
        if isImporting { return true }
        for worker in await workerSnapshots() where worker.pause == nil {
            let next = try? catalog.dueJobs(destinationID: worker.id, now: currentDate(), limit: 1).first
            if let next, next.role != .editing { return true }
        }
        return false
    }

    /// The rule of the small copies (`mayMakeCopies`), with one difference: somebody waits for a link, so on battery its videos
    /// are made for as long as its files go up.
    var mayEncodeForLinks: Bool {
        guard !isImporting, !uploadPolicy.isBatteryLow else { return false }
        if let hook = engineHooks.sharing.mayEncode { return hook() }
        let process = ProcessInfo.processInfo
        return !process.isLowPowerModeEnabled && process.thermalState != .serious && process.thermalState != .critical
    }

    private func shareStore(for share: ShareRecord) throws -> any ShareStore {
        // Only after a recovery, when the new Mac got this bucket for its backup. The photos come first there.
        let place = SharePlace.settings(share)
        guard !currentConfig.destinations.contains(where: { SharePlace.isSameBucket($0.endpoint, $0.bucket, as: place) })
        else { throw ShareWorkError.bucketIsBackup }
        guard let settings = currentConfig.shareStorage, settings.endpoint == share.endpoint, settings.bucket == share.bucket
        else { throw ShareWorkError.noStorage }
        guard let secret = try? readShareSecret(mayAsk: false), !secret.isEmpty else { throw ShareWorkError.noSecret }
        return makeShareStore(settings, secret)
    }
}

extension SharePasswordRules.Problem {
    /// The rule in words, for the sheet and for a refusal.
    public var words: String {
        switch self {
        case .tooShort: "The password needs at least \(SharePasswordRules.minimumLength) characters."
        case .spaceAtTheEnds: "The password cannot begin or end with a space."
        case .cannotBeTyped: "The password has a character that people cannot type."
        }
    }
}
