import Foundation
import RollCore
import RollCrypto

// MARK: - What the places hold

/// Two times when the engine looks through the photos of a place outside of a recovery:
/// - A place that is connected later can hold the backup already. It is listed before anything is staged for it, so no
///   photo goes there twice (`checkNewPlaces`).
/// - Once a day, the active Mac looks for photos that another Mac finished uploading later (`lookForNewPhotos`).
extension Engine {
    /// How often the active Mac looks for photos that it does not know.
    static let lookInterval: TimeInterval = 86_400

    /// The places whose list is not known yet: nothing may be staged for them. Without photos nothing is staged, so there is
    /// nothing to look for yet.
    var unlistedPlaces: Set<String> {
        let ids = Set(currentConfig.destinations.map(\.id))
        guard let open = try? catalog.placeChecks() else { return ids }
        let waiting = open.intersection(ids)
        guard !waiting.isEmpty, !currentConfig.recipients.isEmpty, (try? catalog.hasAssets()) != false else { return [] }
        return waiting
    }

    var isCheckingPlaces: Bool { recovery.placesTask != nil }

    /// Looks through the places that wait for it. Returns true when the list of one of them is known now. Whoever asks
    /// while it runs gets the answer of that run: a place that does not answer is tried once.
    @discardableResult
    func checkNewPlaces() async -> Bool {
        guard !unlistedPlaces.isEmpty else { return false }
        if let running = recovery.placesTask { return await running.value }
        let task = Task { await checkPlacesNow() }
        recovery.placesTask = task
        return await task.value
    }

    private func checkPlacesNow() async -> Bool {
        defer {
            recovery.placesTask = nil
            recovery.checkedPlacesAt = Date()
        }
        let before = unlistedPlaces
        var tried = Set<String>()
        // A place can be added while another one is looked through.
        while !Task.isCancelled, !recovery.isLoading,
              let place = backupPlaces().first(where: { unlistedPlaces.contains($0.id) && !tried.contains($0.id) }) {
            tried.insert(place.id)
            try? await check(place)
        }
        return !before.union(tried).subtracting(unlistedPlaces).isEmpty
    }

    private func check(_ place: BackupPlace) async throws {
        guard let recipient = currentConfig.recipients.first,
              let settings = currentConfig.destinations.first(where: { $0.id == place.id })
        else { return }
        let scratch = try makeRecoveryFolder("place")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let reader = BackupReader(places: [place], timings: engineHooks.watchdog, scratch: scratch)
        // A backup of other keys: the upload worker says so, and nothing goes there.
        let keys = try await reader.list(place, prefix: KeyGuard.prefix)
        guard !keys.contains(where: { KeyObjects.isForeign($0.key, recipient: recipient) }) else { return }
        noteUnopenedCopies(keys.map(\.key), at: place.id)
        var listing = BackupListing()
        listing.places[place.id] = try await reader.photos(
            in: place, hasPhotos: catalog.hasFoundObjects(destinationID: place.id))
        try await take(listing, reader: reader) {
            // The place can have changed while it was listed.
            currentConfig.destinations.first { $0.id == place.id }?.sameLocation(as: settings) == true
        }
    }

    /// Puts what a listing says in the catalog. Photos that nobody knows come from their details files.
    private func take(_ listing: BackupListing, reader: BackupReader, isCurrent: () -> Bool = { true }) async throws {
        let isLoaded = (try catalog.libraryRow())?.isLoaded ?? true
        let archives = Set(reader.places.filter(\.isArchive).map(\.id))
        // A large library takes seconds: the comparison does not hold the engine.
        let look = BackupMatcher(catalog: catalog, listing: listing, archives: archives, now: currentDate())
        let unknown = try await Task.detached { try look.unknownNames() }.value
        var details: [String: DetailsFile] = [:]
        if !unknown.isEmpty {
            guard let daily = ownDailyIdentity() else { throw EngineError.keysMissing }
            details = try await reader.details(of: unknown, in: listing, daily: daily)
        }
        // No photo is staged between the comparison and the change.
        let (changes, report) = try await withStagingHeld {
            let matcher = BackupMatcher(
                catalog: catalog, listing: listing, archives: archives, now: currentDate(), addsPhotos: isLoaded)
            for triesLeft in (0..<3).reversed() {
                let count = catalogChanges
                // The last try is made here, so that nothing changes meanwhile.
                let result = triesLeft == 0
                    ? try matcher.changes(details: details, seen: nil)
                    : try await Task.detached { [details] in try matcher.changes(details: details, seen: nil) }.value
                guard !recovery.isLoading, isCurrent() else { throw CancellationError() }
                guard triesLeft == 0 || catalogChanges == count else { continue }
                if !result.0.isEmpty { try catalog.apply(result.0, now: currentDate()) }
                return result
            }
            throw CancellationError()
        }
        guard !changes.items.isEmpty || report.added > 0 else { return }
        recovery.cachedSummary = nil
        emitEvent(.assetsChanged)
        emitEvent(.recoveryChanged)
        startFillIn()
    }

    // MARK: - The daily look

    func lookForNewPhotosIfDue() async {
        if let last = libraryState.lastLook, (0..<Self.lookInterval).contains(currentDate().timeIntervalSince(last)) { return }
        guard isActiveMac, (try? catalog.libraryRow())??.isLoaded == true else { return }
        try? await lookForNewPhotos()
    }

    func lookForNewPhotos() async throws {
        let scratch = try makeRecoveryFolder("look")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let places = backupPlaces(), before = currentConfig.destinations
        let reader = BackupReader(places: places, timings: engineHooks.watchdog, scratch: scratch)
        // The catalog first: a file that is verified after this is newer than the lists.
        let known = Dictionary(
            uniqueKeysWithValues: try places.map { ($0.id, try catalog.verifiedObjects(destinationID: $0.id)) })
        let listing = await reader.listing(placesWithPhotos: Set(places.map(\.id)))
        guard !listing.places.isEmpty, !Task.isCancelled else { return }
        try await takeNewPhotos(listing, reader: reader)
        await repairLostFiles(known: known, listing: listing, places: places, before: before)
        await repairLostKeyFiles(known: known, reader: reader, before: before)
    }

    private func takeNewPhotos(_ listing: BackupListing, reader: BackupReader) async throws {
        var listing = listing
        // Another Mac can be in the middle of an upload. A photo that is not in every place waits for the next look, and
        // is taken then as it is.
        let matcher = BackupMatcher(catalog: catalog, listing: listing, archives: [], now: currentDate())
        let before = Set(libraryState.unfinishedAtLastLook ?? [])
        let unfinished = try await Task.detached { try matcher.unknownNames() }.value.filter { name in
            !listing.places.values.allSatisfy { $0[name]?.original != nil && $0[name]?.details != nil }
        }
        for name in unfinished where !before.contains(name) {
            for id in listing.places.keys { listing.places[id]?[name] = nil }
        }
        try await take(listing, reader: reader)
        changeLibraryState {
            $0.lastLook = currentDate()
            $0.unfinishedAtLastLook = unfinished.isEmpty ? nil : unfinished
        }
    }
}
