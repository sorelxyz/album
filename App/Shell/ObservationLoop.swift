import Observation

/// Runs `body` now and again after every change to the observable properties it read.
/// AppKit controllers use it to follow `AppEnvironment`. Keep a reference; `cancel()` or
/// releasing the loop stops it.
@MainActor
final class ObservationLoop {
    private var isActive = true
    private let body: @MainActor @Sendable () -> Void

    init(_ body: @escaping @MainActor @Sendable () -> Void) {
        self.body = body
        run()
    }

    func cancel() {
        isActive = false
    }

    private func run() {
        guard isActive else { return }
        withObservationTracking {
            body()
        } onChange: { [weak self] in
            // onChange fires before the new value is stored; run again after it is.
            Task { @MainActor in self?.run() }
        }
    }
}
