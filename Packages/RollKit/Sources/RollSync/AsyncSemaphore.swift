import Synchronization

/// A counting semaphore for async code. Waiters are served first come, first served; a waiter that needs several
/// permits gets them all at once, so two callers that each need two permits cannot deadlock each other.
/// A cancelled waiter leaves the queue and throws `CancellationError`.
final class AsyncSemaphore: Sendable {
    let limit: Int

    private struct Waiter {
        let id: UInt64
        let count: Int
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct State {
        var available: Int
        var waiters: [Waiter] = []
        var nextID: UInt64 = 0
    }

    private let state: Mutex<State>

    init(limit: Int) {
        precondition(limit > 0, "a semaphore needs at least one permit")
        self.limit = limit
        self.state = Mutex(State(available: limit))
    }

    /// Permits that are free now. For tests and diagnostics.
    var available: Int { state.withLock { $0.available } }
    /// Callers waiting now. For tests.
    var queuedForTests: Int { state.withLock { $0.waiters.count } }

    func acquire(_ count: Int = 1) async throws {
        precondition((1...limit).contains(count), "cannot acquire \(count) of \(limit) permits")
        try Task.checkCancellation()
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Outcome { case granted, queued, cancelled }
                let outcome: Outcome = state.withLock { state in
                    // Checked under the lock: `onCancel` runs after the flag is set and takes the same lock.
                    if Task.isCancelled { return .cancelled }
                    if state.waiters.isEmpty && state.available >= count {
                        state.available -= count
                        return .granted
                    }
                    state.waiters.append(Waiter(id: id, count: count, continuation: continuation))
                    return .queued
                }
                switch outcome {
                case .granted: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .queued: break
                }
            }
        } onCancel: {
            let removed: Waiter? = state.withLock { state in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index)
            }
            removed?.continuation.resume(throwing: CancellationError())
            // The removed waiter may have blocked smaller requests behind it.
            resumeReadyWaiters()
        }
    }

    func release(_ count: Int = 1) {
        state.withLock { state in
            state.available += count
            precondition(state.available <= limit, "released more permits than were acquired")
        }
        resumeReadyWaiters()
    }

    /// Runs `body` while holding `count` permits.
    func withPermits<T>(_ count: Int = 1, _ body: () async throws -> T) async throws -> T {
        try await acquire(count)
        do {
            let result = try await body()
            release(count)
            return result
        } catch {
            release(count)
            throw error
        }
    }

    private func resumeReadyWaiters() {
        let ready: [Waiter] = state.withLock { state in
            var ready: [Waiter] = []
            while let first = state.waiters.first, first.count <= state.available {
                state.available -= first.count
                ready.append(state.waiters.removeFirst())
            }
            return ready
        }
        for waiter in ready { waiter.continuation.resume() }
    }
}
