import Foundation
import Synchronization

/// What every place on one login (a host and a user) shares: at most `SFTPDestination.maxConnections` SSH connections
/// together. A server counts them for the login, not for a folder.
///
/// - A call holds a permit of `calls` for each connection that it needs, so calls wait in the order they came.
/// - A connection has a slot from before it opens until it is closed: in use, kept for the next call, or closing. A call
///   that opens one waits for a slot (`makeRoom`), and a kept connection of any place goes for it.
///
/// A call never waits for the slot of a call that runs: both have their permits, so together they fit. It waits only for
/// connections that close.
final class SFTPLogin: Sendable {
    struct Kept {
        /// The pool of the place that opened it. Another place has another password or server key, so it never uses it.
        let owner: ObjectIdentifier
        let connection: SFTPConnection
        let since: ContinuousClock.Instant
    }
    private struct State {
        var slots = 0
        /// The part of `slots` that is free soon: nobody has these connections any more.
        var closing = 0
        /// The slots that calls wait for now.
        var wanted = 0
        /// Oldest first.
        var kept: [Kept] = []
    }

    /// A close ends on this Mac at once. When one does not, the others go on after this time.
    static let longestClose: Duration = .seconds(2)

    let calls = AsyncSemaphore(limit: SFTPDestination.maxConnections)
    private let state = Mutex(State())

    private static let all = Mutex<[String: SFTPLogin]>([:])

    /// The same one for every place on this login, and for a connection test of settings that are not saved yet.
    static func shared(host: String, username: String) -> SFTPLogin {
        func plain(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces).lowercased() }
        return all.withLock { all in
            let name = plain(username) + "@" + plain(host)
            if let login = all[name] { return login }
            let login = SFTPLogin()
            all[name] = login
            return login
        }
    }

    // MARK: - Slots

    /// Takes the slots for connections that a call opens next, and waits until they are free.
    func makeRoom(for count: Int) async throws {
        let deadline = ContinuousClock.now + Self.longestClose
        state.withLock { $0.wanted += count }
        while true {
            let (hasRoom, old) = state.withLock { state -> (Bool, SFTPConnection?) in
                if state.slots + count <= calls.limit || ContinuousClock.now >= deadline {
                    state.slots += count
                    state.wanted -= count
                    return (true, nil)
                }
                // Another call can take the room that this one made, so all that is wanted counts.
                guard state.slots - state.closing + state.wanted > calls.limit, !state.kept.isEmpty else { return (false, nil) }
                let old = state.kept.removeFirst().connection
                state.closing += old.slots
                return (false, old)
            }
            if hasRoom { return }
            if let old {
                close(old)
                continue
            }
            do {
                try await Task.sleep(for: .milliseconds(5))
            } catch {
                state.withLock { $0.wanted -= count }
                throw error
            }
        }
    }

    func free(_ count: Int) {
        state.withLock { $0.slots -= count }
    }

    /// Closes a connection that no call has. Its slots are free once it is closed.
    func discard(_ connection: SFTPConnection) {
        state.withLock { $0.closing += connection.slots }
        close(connection)
    }

    private func close(_ connection: SFTPConnection) {
        connection.closeNow()
        Task {
            await connection.close()
            state.withLock { state in
                state.slots -= connection.slots
                state.closing -= connection.slots
            }
        }
    }

    // MARK: - Kept connections

    func keep(_ kept: Kept) { state.withLock { $0.kept.append(kept) } }

    /// The connection of this place that was used last.
    func takeLast(of owner: ObjectIdentifier) -> Kept? {
        state.withLock { state in
            state.kept.lastIndex { $0.owner == owner }.map { state.kept.remove(at: $0) }
        }
    }

    /// Takes out the connections of this place that `isOver` names, and returns the oldest of the others.
    func remove(of owner: ObjectIdentifier, where isOver: (Kept) -> Bool) -> (removed: [Kept], next: Kept?) {
        state.withLock { state in
            let removed = state.kept.filter { $0.owner == owner && isOver($0) }
            state.kept.removeAll { kept in removed.contains { $0.connection === kept.connection } }
            return (removed, state.kept.first { $0.owner == owner })
        }
    }

    func count(of owner: ObjectIdentifier) -> Int { state.withLock { $0.kept.count { $0.owner == owner } } }
}
