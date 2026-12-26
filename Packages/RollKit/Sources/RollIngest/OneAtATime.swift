import Synchronization

/// Lets async work through one at a time, first come, first served. Nobody holds a thread while they wait, and a
/// cancelled one leaves the line and throws `CancellationError`.
final class OneAtATime: Sendable {
    private struct State {
        var isTaken = false
        var line: [(id: UInt64, turn: CheckedContinuation<Void, any Error>)] = []
        var nextID: UInt64 = 0
    }

    private let state = Mutex(State())

    /// How many wait now. For tests.
    var waiting: Int { state.withLock { $0.line.count } }

    /// Waits for the turn. Every `take` that does not throw needs one `give`.
    func take() async throws {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                let now: Result<Void, any Error>? = state.withLock { state in
                    // Under the lock: a cancel sets the flag first, and then `onCancel` needs the same lock.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    guard state.isTaken else {
                        state.isTaken = true
                        return .success(())
                    }
                    state.line.append((id, turn))
                    return nil
                }
                if let now { turn.resume(with: now) }
            }
        } onCancel: {
            let turn = state.withLock { state in
                state.line.firstIndex { $0.id == id }.map { state.line.remove(at: $0).turn }
            }
            turn?.resume(throwing: CancellationError())
        }
    }

    /// Gives the turn to the next one in the line.
    func give() {
        let next = state.withLock { state in
            guard state.line.isEmpty else { return Optional(state.line.removeFirst().turn) }
            state.isTaken = false
            return nil
        }
        next?.resume()
    }
}
