import Foundation
import RollCore

/// After a recovery, only the links that the copy of the library data has can be stopped, and a link that was stopped after
/// the copy comes back. So a new link, its first list and every stop get a copy soon, not only once a day.
extension Engine {
    /// Several changes within a few minutes go into one copy.
    func scheduleShareSnapshot() {
        if engineState.shareSnapshotDue != true { changeState { $0.shareSnapshotDue = true } }
        takeShareSnapshot(after: engineHooks.sharing.snapshotDelay, failures: 0)
    }

    /// The Mac was off, or the app was closed, before the copy was made.
    func resumeShareSnapshot() {
        if engineState.shareSnapshotDue == true { scheduleShareSnapshot() }
    }

    private func takeShareSnapshot(after delay: Duration, failures: Int) {
        guard shareSnapshotTask == nil else { return }
        shareSnapshotTask = Task { [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            await self?.takeShareSnapshot(failures: failures)
        }
    }

    private func takeShareSnapshot(failures: Int) async {
        // From here on a change needs the next copy.
        shareSnapshotTask = nil
        guard shareRunner != nil else { return }
        // Without keys or a backup place there is no copy at all; the first one has everything.
        if !currentConfig.recipients.isEmpty, !currentConfig.destinations.isEmpty, await !snapshotNow() {
            // The engine can have stopped meanwhile. The next start makes the copy.
            guard shareRunner != nil else { return }
            return takeShareSnapshot(after: engineHooks.sharing.retryDelay(failures), failures: failures + 1)
        }
        if shareSnapshotTask == nil { changeState { $0.shareSnapshotDue = nil } }
    }
}
