import Foundation
import RollCore
import RollCrypto

/// The first steps of a recovery: Unlock (which key opens this backup) and Find (which copy of the catalog comes back).
/// They write nothing on this Mac outside `folder`, and nothing in a cloud.
struct LibraryFinder: Sendable {
    let reader: BackupReader
    /// Where the opened catalog copies go.
    let folder: URL
    let now: Date
    /// The start of one encrypted file of the backup (`Engine.findProofHeader`).
    let proofHeader: @Sendable () async throws -> Data?
    /// The configured places that are not in `reader`, with a sentence for each one.
    var leftOut: [String: String] = [:]

    /// The id of the copy that stands for "no copy of the catalog can be used": the photos come from their details files.
    static let detailsOnly = LibraryCopy.detailsOnlyID
    /// How many copies after the suggested one are opened, and how many of the largest others.
    static let nextCopies = 4
    static let largestCopies = 2

    // MARK: - Unlock

    func unlock(_ key: RecoveryKey) async throws -> UnlockedKeys {
        guard reader.places.contains(where: { !$0.isArchive }) else { throw EngineError.onlyColdArchive }
        let files = await reader.listEverywhere(prefix: KeyGuard.prefix)
        let holders = files.stored.mapValues { Set($0.keys) }
        let passphraseFiles = holders.filter { $0.key.hasPrefix(KeyObjects.passphrasePrefix) && $0.key.hasSuffix(".age") }
        let paperFiles = holders.filter { $0.key.hasPrefix(KeyObjects.paperPrefix) && $0.key.hasSuffix(".age") }
        guard !passphraseFiles.isEmpty || !paperFiles.isEmpty else {
            if !files.failed.isEmpty { throw Self.checkFailed(files.failed, name: reader.places.placeName) }
            throw EngineError.invalidDestination(
                (["No saved folder or bucket holds keys for a backup."] + leftOut.values.sorted()).joined(separator: " "))
        }

        let opened: OpenedKeyFile
        var paper: AgeIdentity?
        let kind: RecoveryKeyKind
        switch key {
        case .passphrase(let text):
            opened = try await open(passphraseFiles, passphrase: text)
            kind = .passphrase
        case .paperKey(let text):
            let identity = try Self.paperIdentity(text)
            guard !paperFiles.isEmpty else { throw EngineError.bothKeysNeeded }
            opened = try await open(paperFiles, paper: identity)
            paper = identity
            kind = .paperKey
        case .both(let passphrase, let text):
            paper = try Self.paperIdentity(text)
            opened = try await open(passphraseFiles, passphrase: passphrase)
            kind = .both
        }
        if let paper, let header = try await proofHeader(), !Age.opensHeader(of: header, identities: [paper]) {
            throw EngineError.recoveryKeyDoesNotMatch
        }

        let recipient = opened.daily.recipient.bech32
        var keys = UnlockedKeys(daily: opened.daily, recoveryRecipient: paper?.recipient.bech32 ?? "", kind: kind)
        if let number = KeyObjects.number(of: opened.name, recipient: recipient) {
            keys.passphraseCopy = (
                KeyObjects.ownNumber(ofCopy: number, among: passphraseFiles.keys, recipient: recipient), opened.data)
        } else {
            keys.paperCopy = opened.data
        }
        let answered = try await complete(&keys, files: holders)
        if let information = keys.information {
            guard paper == nil || information.recoveryRecipient == keys.recoveryRecipient else {
                throw EngineError.recoveryKeyDoesNotMatch
            }
            keys.recoveryRecipient = information.recoveryRecipient
        } else if paper == nil {
            // The public paper key is only in the library information.
            guard !answered.isEmpty else { throw Self.checkFailed(reader.places.map(\.id), name: reader.places.placeName) }
            throw EngineError.bothKeysNeeded
        }
        return keys
    }

    /// The keys that this Mac has ("Use this Mac again"): nothing is typed.
    func ownKeys(daily: AgeIdentity, recoveryRecipient: String) async throws -> UnlockedKeys {
        guard reader.places.contains(where: { !$0.isArchive }) else { throw EngineError.onlyColdArchive }
        let files = await reader.listEverywhere(prefix: KeyGuard.prefix)
        var keys = UnlockedKeys(daily: daily, recoveryRecipient: recoveryRecipient, kind: .both, isTyped: false)
        try await complete(&keys, files: files.stored.mapValues { Set($0.keys) })
        return keys
    }

    /// The library information, and which key files there are. Returns the places that gave all their information.
    @discardableResult
    private func complete(_ keys: inout UnlockedKeys, files: [String: Set<String>]) async throws -> Set<String> {
        let reading = await reader.information(daily: keys.daily).reading
        if reading.valid.contains(where: { $0.requiredFormat > LibraryInformation.currentFormat }) {
            throw EngineError.newerAlbumNeeded
        }
        keys.information = reading.current
        keys.allInformation = reading.valid
        if !reading.invalid.isEmpty { keys.problems.append(InformationReading.invalidMessage) }
        let recipient = keys.daily.recipient.bech32
        keys.passphraseCopies = files.filter { KeyObjects.number(of: $0.key, recipient: recipient) != nil }
        keys.hasPaperCopies = files.keys.contains { KeyObjects.paperNumber(of: $0, recipient: recipient) != nil }
        return reading.answered
    }

    private static func paperIdentity(_ text: String) throws -> AgeIdentity {
        guard let compact = RecoveryKey.paperKey(in: text), let identity = try? AgeIdentity(bech32: compact) else {
            throw EngineError.recoveryKeyDoesNotMatch
        }
        return identity
    }

    /// A key file that a typed key opened.
    private struct OpenedKeyFile {
        var daily: AgeIdentity
        var name: String
        var data: Data
    }

    private func open(_ files: [String: Set<String>], passphrase: String) async throws -> OpenedKeyFile {
        let normalized = passphrase.precomposedStringWithCanonicalMapping
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw EngineError.emptyPassphrase }
        return try await open(files, error: .passphraseDoesNotMatch, name: { recipient, key in
            KeyObjects.number(of: key, recipient: recipient) != nil
        }) { try Age.decrypt($0, passphrase: normalized) }
    }

    private func open(_ files: [String: Set<String>], paper: AgeIdentity) async throws -> OpenedKeyFile {
        try await open(files, error: .recoveryKeyDoesNotMatch, name: { KeyObjects.paperNumber(of: $1, recipient: $0) != nil }) {
            try Age.decrypt($0, identities: [paper])
        }
    }

    /// The daily key of this backup, in the newest file that opens and gives it. A file that opens can hold any key, so the key
    /// must also open a file that is already in the backup. Every place that has a file is asked: a damaged copy in one of them
    /// says nothing about the other one. `name` checks that a file is what its name says.
    private func open(
        _ files: [String: Set<String>], error: EngineError, name: (String, String) -> Bool,
        decrypt: @escaping @Sendable (Data) throws -> Data
    ) async throws -> OpenedKeyFile {
        var failure: (any Error)?
        var header: Data??
        var damaged = DamagedKeyFiles()
        for key in KeyObjects.newestFirst(Array(files.keys)) {
            var tried: Set<Data> = []
            for place in reader.places where files[key]?.contains(place.id) == true {
                let file: Data
                do { file = try await reader.data(key, from: place) } catch { failure = error; continue }
                guard tried.insert(file).inserted else {
                    damaged.noteSameFile(key, in: place.id)
                    continue
                }
                let opened = await damaged.open(file, of: key, in: place.id, decrypt: decrypt)
                guard let opened, let daily = KeyObjects.identity(in: opened), name(daily.recipient.bech32, key) else { continue }
                if header == nil { header = .some(try await proofHeader()) }
                if let header = header ?? nil, !Age.opensHeader(of: header, identities: [daily]) { continue }
                return OpenedKeyFile(daily: daily, name: key, data: file)
            }
        }
        // A key file that could not be read may be the one that opens, and so may a damaged one.
        if let failure { throw failure }
        guard let places = damaged.places else { throw error }
        throw EngineError.keyNotChecked(KeyGuard.damagedKeyFile(in: Self.names(of: places, name: reader.places.placeName)))
    }

    static func checkFailed(_ places: [String], name: (String) -> String) -> EngineError {
        .backupCheckFailed(names(of: places, name: name))
    }

    /// "Storage box and OVH", with the names that the user sees.
    static func names(of places: [String], name: (String) -> String) -> String {
        let names = places.map(name).sorted()
        return names.enumerated().map { $0 == 0 ? $1 : $1.prefix(1).lowercased() + $1.dropFirst() }.joined(separator: " and ")
    }

    // MARK: - Find

    /// The copies of the catalog that can come back, the suggested one first.
    func find(_ keys: UnlockedKeys) async throws -> HeldLibrary {
        let catalogs = await reader.listEverywhere(prefix: "catalog/")
        // A place that lists no copy can have none, or no folder.
        let silent = reader.places.map(\.id).filter { !catalogs.failed.contains($0) && catalogs.isEmpty(in: $0) }
        let roots = await reader.withoutFolder(silent)
        var listing = await reader.listing(placesWithPhotos: Set(catalogs.stored.values.flatMap(\.keys)))
        for id in roots.missing { listing.places[id] = nil }
        // A place that gave its photos and not its copies can hold a newer copy.
        let failed = Set(catalogs.failed + roots.failed + listing.failed).subtracting(roots.missing).sorted()
        guard !listing.places.isEmpty, catalogs.failed.count < reader.places.count else {
            throw Self.checkFailed(reader.places.map(\.id), name: reader.places.placeName)
        }
        let hasPhotos = listing.places.values.contains { place in
            place.contains { BackupListing.isPhoto($0.key) && $0.value.original != nil && $0.value.details != nil }
        }

        var held = HeldLibrary(
            found: FoundLibrary(id: UUID().uuidString, macName: nil, copies: [], needsBothKeys: false), keys: keys,
            foundAt: now, files: [:], folder: folder, details: [:])
        held.unanswered = failed
        held.withoutFolder = roots.missing
        var search = CatalogSearch(reader: reader, folder: folder, keys: keys, list: catalogs)
        defer { search.close() }
        guard let suggested = try await search.findNewest() else {
            guard hasPhotos else {
                if !failed.isEmpty { throw Self.checkFailed(failed, name: reader.places.placeName) }
                throw EngineError.nothingToRecover
            }
            held.damage = Self.detailsOnlyNote
            var copy = try await detailsOnly(listing: listing, keys: keys, details: &held.details)
            copy.isSuggested = true
            copy.note = note(for: copy, others: [], held: held)
            return finish(held, copies: [copy])
        }
        held.newest = (suggested.name, suggested.turn)
        held.damage = Self.damage(search.damaged, before: suggested.name)
        let emptyCopy = held.damage == nil ? Self.emptyCopy(search.empty, before: suggested.name) : nil
        let next = search.rest.prefix(Self.nextCopies)
        let largest = search.rest.dropFirst(Self.nextCopies)
            .map { (size: catalogs.size(of: $0), name: $0) }.sorted { $0 > $1 }.prefix(Self.largestCopies).map(\.name)
        for name in Array(next) + largest {
            // An earlier copy that cannot be read now is only not offered.
            do { try await search.open(name) } catch { continue }
        }

        var first = try await describe(
            suggested.catalog, name: suggested.name, listing: listing, keys: keys, readsDetails: true, details: &held.details)
        var others: [LibraryCopy] = []
        for other in search.opened.sorted(by: { $0.name > $1.name }) where other.name != suggested.name {
            var copy = try await describe(
                other.catalog, name: other.name, listing: listing, keys: keys, readsDetails: false, details: &held.details)
            // It is older although its name is not.
            let isLate = other.name > suggested.name
            let mac = copy.macName.map { "“\($0)”" } ?? "Another Mac"
            copy.note = [
                isLate ? "\(mac) made this copy after the library was moved to a new Mac." : nil,
                "Photos that you deleted for good after this day can come back.",
            ].compactMap(\.self).joined(separator: " ")
            others.append(copy)
        }
        first.isSuggested = true
        first.note = note(for: first, others: others, emptyCopy: emptyCopy, held: held)
        for copy in search.opened { held.files[copy.name] = copy.file }
        return finish(held, copies: [first] + others)
    }

    private func finish(_ held: HeldLibrary, copies: [LibraryCopy]) -> HeldLibrary {
        var held = held
        held.found.copies = copies
        held.found.macName = held.keys.information?.activeMac.name ?? copies.first?.macName
        held.found.needsBothKeys = held.keys.information == nil || !held.keys.hasPaperCopies
        return held
    }

    private func describe(
        _ catalog: Catalog, name: String, listing: BackupListing, keys: UnlockedKeys, readsDetails: Bool,
        details: inout [String: DetailsFile]
    ) async throws -> LibraryCopy {
        let matcher = BackupMatcher(catalog: catalog, listing: listing, archives: [], now: now)
        let unknown = try matcher.unknownNames()
        if readsDetails { try await read(unknown, listing: listing, keys: keys, details: &details) }
        let known = Set(try catalog.allAssets().map(\.contentHash))
        // By content where the details file was read: a photo that was encrypted twice is no new one.
        var added = Set<String>()
        for name in unknown {
            guard let hash = details[name]?.details.contentHash else {
                if !readsDetails { added.insert(name) }
                continue
            }
            if !known.contains(hash) { added.insert(hash) }
        }
        let counts = try catalog.libraryCounts()
        return LibraryCopy(
            id: name, date: RemoteKeys.snapshotDate(name) ?? now, macName: try catalog.libraryRow()?.macName,
            photos: counts.photos, videos: counts.videos, collections: counts.collections, edits: counts.edits,
            people: counts.people, addedLater: added.count, isSuggested: false)
    }

    private func read(
        _ names: [String], listing: BackupListing, keys: UnlockedKeys, details: inout [String: DetailsFile]
    ) async throws {
        let missing = names.filter { details[$0] == nil }
        guard !missing.isEmpty else { return }
        details.merge(try await reader.details(of: missing, in: listing, daily: keys.daily)) { first, _ in first }
    }

    /// No copy of the catalog can be used, but the photos are there.
    private func detailsOnly(
        listing: BackupListing, keys: UnlockedKeys, details: inout [String: DetailsFile]
    ) async throws -> LibraryCopy {
        let empty = try Catalog.inMemory()
        var copy = try await describe(
            empty, name: Self.detailsOnly, listing: listing, keys: keys, readsDetails: true, details: &details)
        copy.id = Self.detailsOnly
        return copy
    }

    /// A details file is written once, when its photo is backed up.
    static let detailsOnlyNote = "Album could not open a saved copy of your library, so it uses the details of each photo. "
        + "Edits, people, favourites, and albums that you made after the import do not come back. Photos that you deleted can."

    private static func day(_ name: String) -> String {
        (RemoteKeys.snapshotDate(name) ?? .distantPast).formatted(date: .abbreviated, time: .shortened)
    }

    /// Damaged copies that were tried before the suggested one was found. Nobody can say which Mac made them, so one with an
    /// earlier name can be the newer one too.
    private static func damage(_ damaged: [String], before suggested: String) -> String? {
        guard let newest = damaged.max() else { return nil }
        return newest > suggested
            ? "The newest copy, from \(day(newest)), is damaged. This is the one before it."
            : "The copy from \(day(newest)) is damaged. It can be newer than this one."
    }

    private static func emptyCopy(_ empty: [String], before suggested: String) -> String? {
        empty.filter { $0 > suggested }.max().map { "The newest copy, from \(day($0)), has no photos. This is the one before it." }
    }

    static func noFolderMessage(_ name: String) -> String {
        "The backup folder of \(name) is not there."
    }

    private func note(for copy: LibraryCopy, others: [LibraryCopy], emptyCopy: String? = nil, held: HeldLibrary) -> String? {
        var notes = [held.damage, emptyCopy].compactMap(\.self)
        let size = copy.photos + copy.videos
        if let larger = others.filter({ $0.photos + $0.videos > 2 * size }).max(by: { $0.photos + $0.videos < $1.photos + $1.videos }) {
            notes.append("The copy from \(Self.day(larger.id)) has many more photos: \(larger.photos + larger.videos).")
        }
        if !held.unanswered.isEmpty { notes.append("\(Self.names(of: held.unanswered, name: reader.places.placeName)) did not answer.") }
        notes += leftOut.values.sorted()
        notes += held.withoutFolder.map { Self.noFolderMessage(reader.places.placeName($0)) } + held.keys.problems
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}
