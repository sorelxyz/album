import Foundation
import RollCore

// MARK: - A purge and the catalog copies

/// A purge deletes in the clouds only what a catalog copy in a cloud already knows as deleted. Without this order, a
/// recovery from the newest copy would show photos whose files are gone.
///
/// The purge itself (`Engine+Delete.swift`) records its remote deletions, and a new catalog copy is made. When one cloud
/// has that copy, the deletions run: in cloud copy 1 on their own, in cloud copy 2 when the user removes them.
extension Engine {
    /// The hot deletions that may run now, and a catalog copy for the others.
    func removeKnownUnlockedCopies() async -> [String] {
        guard (try? requireChangesAllowed()) != nil else { return [] }
        let hot = currentConfig.destinations.filter { !$0.needsDeleteKey }.map(\.id)
        guard let last = try? catalog.pendingRemoteDeletions(destinationIDs: hot).compactMap(\.id).max() else { return [] }
        // Before a delete in a cloud: is this still the active Mac?
        let isAnswered = await placesWithoutWord().isEmpty
        guard (try? requireChangesAllowed()) != nil else { return [] }
        let known = (try? catalog.lastDeletionInACloud()) ?? 0
        recovery.removedUpTo = max(recovery.removedUpTo, known)
        // The daily purge asks again.
        guard isAnswered else { return [] }
        let failures = await removeUnlockedCopies(upTo: known)
        if last > known { await saveDeletions(upTo: last) }
        return failures
    }

    /// Asks which Mac is the active one, and returns the places that did not say all that they know. While there is one, nothing
    /// is deleted in any cloud: a new Mac can have said only there that it is the active one, also when that is the place where
    /// Album cannot delete by itself. A delete can always wait.
    func placesWithoutWord(maxAge: Duration = .zero) async -> [String] {
        let said = ownDailyIdentity() == nil
            ? await placesWithoutNews() : await readLibraryInformation(maxAge: maxAge)?.understood ?? []
        return currentConfig.destinations.map(\.id).filter { !said.contains($0) }
    }

    /// Makes a catalog copy that knows the deletion, unless one is on its way.
    private func saveDeletions(upTo last: Int64) async {
        guard (try? catalog.hasOpenCopy(knowingDeletion: last)) == false else { return }
        try? await runCatalogBackup()
    }

    /// From the ticks: a catalog copy arrived in a cloud, so the deletions that it knows can run. A deletion that failed
    /// waits for the next daily purge.
    func startRemovalIfReady() {
        guard recovery.removalTask == nil, let known = try? catalog.lastDeletionInACloud(), known > recovery.removedUpTo else { return }
        let hot = currentConfig.destinations.filter { !$0.needsDeleteKey }.map(\.id)
        guard let rows = try? catalog.pendingRemoteDeletions(destinationIDs: hot),
              rows.contains(where: { ($0.id ?? .max) <= known })
        else {
            recovery.removedUpTo = known
            return
        }
        recovery.removalTask = Task { [weak self] in
            await self?.removeWithLock()
            await self?.removalEnded()
        }
    }

    private func removeWithLock() async {
        _ = await withDestinationsLockHeld { await removeKnownUnlockedCopies() }
        publishSoon()
    }

    private func removalEnded() { recovery.removalTask = nil }

    /// The last deletion that the user may run in cloud copy 2 now. When newer ones wait, a catalog copy is made for them.
    func lastRemovableDeletion(destinationIDs: [String]) async throws -> Int64 {
        let silent = await placesWithoutWord()
        try requireChangesAllowed()
        guard silent.isEmpty else { throw LibraryFinder.checkFailed(silent, name: currentConfig.destinations.placeName) }
        let known = try catalog.lastDeletionInACloud()
        if let last = try catalog.pendingRemoteDeletions(destinationIDs: destinationIDs).compactMap(\.id).max(), last > known {
            await saveDeletions(upTo: last)
        }
        return known
    }
}
