import Foundation
import Observation
import RollCore
import RollEngine

/// The photos whose backup is not complete: each has a dot in the library.
///
/// One query, off the main thread, reads all of them when the library or the backup changes. While the backup runs, only the
/// photos whose uploads changed are read, as on the backup page (`BackupWall`). A tile asks a set, never the catalog.
@MainActor
@Observable
final class NotSafeYet {
    enum Photos: Equatable {
        /// No dots: every photo is safe, or no backup place is set up.
        case none
        /// Nobody looked at a drive since it was connected: nothing on it counts, so no photo is safe.
        case all
        case some(Set<Int64>)

        func contains(_ id: Int64?) -> Bool {
            switch self {
            case .none: false
            case .all: true
            case .some(let ids): id.map(ids.contains) ?? false
            }
        }
    }

    private(set) var photos = Photos.none

    /// The backup places, as far as a dot needs them.
    struct Places: Equatable, Sendable {
        var setUp: [String] = []
        /// Its files count now (`BackupWall.confirmed`).
        var confirmed: [String] = []

        init(setUp: [String] = [], confirmed: [String] = []) {
            (self.setUp, self.confirmed) = (setUp, confirmed)
        }

        init(_ status: EngineStatus?) {
            let known = Set(status?.destinations.map(\.id) ?? [])
            setUp = BackupWall.clouds.filter(known.contains)
            confirmed = (BackupWall.confirmed(status) ?? []).filter(known.contains)
        }

        /// The backup of a photo is complete when each place that is set up has it. With one place, that is the one: else every
        /// photo would have its dot for ever.
        func isComplete(_ state: BackupPhoto.State) -> Bool {
            switch state {
            case .onlyOnThisMac: false
            case .inOneCloud: setUp.count == 1
            case .inBothClouds: true
            }
        }
    }

    /// All photos are read again when one of these changes.
    private struct LibraryKey: Equatable {
        var catalog: ObjectIdentifier
        var revision: Int
        var health: Health?
        var places: Places
    }

    @ObservationIgnored private var libraryKey: LibraryKey?
    @ObservationIgnored private var uploads: [Int] = []
    @ObservationIgnored private let reads = Coalescer()
    @ObservationIgnored private var readsAll = false
    @ObservationIgnored private var lastRead = Date.distantPast
    @ObservationIgnored private var places = Places()
    @ObservationIgnored private var catalog: Catalog?
    /// Between two reads, so that a fast backup does not read all the time.
    @ObservationIgnored private let pause: Duration

    init(pause: Duration = .milliseconds(500)) {
        self.pause = pause
    }

    /// Call it in an `ObservationLoop`: it reads what it depends on.
    func follow(_ environment: AppEnvironment) {
        let status = environment.status, progress = environment.backupProgress
        let key = LibraryKey(
            catalog: ObjectIdentifier(environment.catalog), revision: environment.libraryRevision, health: status?.health,
            places: Places(status))
        let uploads = [progress.hot.done, progress.cold.done, progress.filesSafe, progress.filesTotal]
        if key != libraryKey {
            (libraryKey, self.uploads) = (key, uploads)
            read(environment.catalog, places: key.places)
        } else if uploads != self.uploads {
            self.uploads = uploads
            readChanges()
        }
    }

    /// Reads the whole library.
    func read(_ catalog: Catalog, places: Places) {
        (self.catalog, self.places) = (catalog, places)
        guard !places.setUp.isEmpty else { return show(.none) }
        guard places.confirmed.count == places.setUp.count else { return show(.all) }
        readsAll = true
        run()
    }

    /// Reads the photos whose uploads changed since the last read.
    func readChanges() {
        if catalog != nil, !places.setUp.isEmpty, places.confirmed.count == places.setUp.count { run() }
    }

    private func run() {
        reads.run { [weak self] in
            guard let self else { return }
            await readOnce()
            try? await Task.sleep(for: pause)
        }
    }

    private func readOnce() async {
        guard let catalog else { return }
        let all = readsAll, places = places, started = Date()
        // A job is stamped a moment before it is saved: look back a little.
        let since = lastRead.addingTimeInterval(-10)
        readsAll = false
        let states = await Task.detached(priority: .utility) { () -> [Int64: BackupPhoto.State]? in
            guard all else { return try? catalog.backupStates(changedSince: since, destinationIDs: places.setUp) }
            guard let photos = try? catalog.backupOverview(destinationIDs: places.setUp, limit: .max).photos else { return nil }
            return Dictionary(photos.map { ($0.assetID, $0.state) }) { first, _ in first }
        }.value
        guard let states else {
            // The next change reads all of them again.
            if all { readsAll = true }
            return
        }
        guard catalog === self.catalog, places == self.places else { return }
        show(.some(Self.waiting(all ? [] : known, states, places)))
        lastRead = started
    }

    private var known: Set<Int64> {
        if case .some(let ids) = photos { ids } else { [] }
    }

    /// `known`, with these states read since.
    nonisolated static func waiting(_ known: Set<Int64>, _ states: [Int64: BackupPhoto.State], _ places: Places) -> Set<Int64> {
        states.reduce(into: known) { ids, photo in
            if places.isComplete(photo.value) { ids.remove(photo.key) } else { ids.insert(photo.key) }
        }
    }

    private func show(_ new: Photos) {
        let new = new == .some([]) ? .none : new
        if new != photos { photos = new }
    }
}
