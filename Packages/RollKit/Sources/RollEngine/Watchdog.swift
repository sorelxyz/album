import Foundation
import Synchronization

/// Time limits for destination calls. Citadel and Soto have no request timeouts after connect, so every
/// destination call runs under a watchdog that cancels it.
struct WatchdogTimings: Sendable {
    /// From the start of a call to its first progress report (connect, first byte).
    var firstByte: Duration
    /// Between two progress reports.
    var stall: Duration
    /// How often the watchdog looks.
    var tick: Duration
    /// The slowest transfer rate that still counts as working, in bytes per second. A destination that
    /// reports progress only after a large step (S3: after each 64 MiB part, four parts in parallel) gets
    /// the time that step takes at this rate on top of `stall`.
    var minimumBytesPerSecond: Int64

    init(firstByte: Duration, stall: Duration, tick: Duration, minimumBytesPerSecond: Int64 = 256 << 10) {
        self.firstByte = firstByte
        self.stall = stall
        self.tick = tick
        self.minimumBytesPerSecond = minimumBytesPerSecond
    }

    static let standard = WatchdogTimings(firstByte: .seconds(30), stall: .seconds(120), tick: .seconds(1))

    /// The stall limit when progress arrives in steps of `stepBytes`.
    func stall(forStep stepBytes: Int64) -> Duration {
        stall + .milliseconds(max(0, stepBytes) * 1000 / max(1, minimumBytesPerSecond))
    }

    /// The limit for a call that reports no progress (verify, list, connection check). A verify of a
    /// large object runs a remote `sha256sum`, so it gets one more second per 25 MB. A verify that reads the
    /// object back reports progress, and from its first report on only `stall` counts.
    func overall(forBytes bytes: Int64 = 0) -> Duration {
        firstByte + stall + Self.checksum(ofBytes: bytes)
    }

    /// The same, with at most `limit` for a call that reports no progress.
    func atMost(_ limit: Duration) -> WatchdogTimings {
        var timings = self
        timings.firstByte = min(firstByte, limit * 2 / 5)
        timings.stall = min(stall, limit * 3 / 5)
        return timings
    }

    /// The longest time a remote `sha256sum` takes.
    static func checksum(ofBytes bytes: Int64) -> Duration { .seconds(bytes / 25_000_000) }
}

enum WatchdogError: Error, Equatable, CustomStringConvertible {
    case noFirstByte(Duration)
    case stalled(Duration)
    case timedOut(Duration)

    var description: String {
        switch self {
        case .noFirstByte(let d): "The destination gave no response within \(Int(d.components.seconds)) s."
        case .stalled(let d): "The transfer made no progress for \(Int(d.components.seconds)) s; no response."
        case .timedOut(let d): "The destination gave no response within \(Int(d.components.seconds)) s."
        }
    }
}

/// What a watched operation reports when it makes progress.
final class ProgressMark: Sendable {
    private let state: Mutex<(started: ContinuousClock.Instant, last: ContinuousClock.Instant?, checksum: Duration)>

    init() { state = Mutex((ContinuousClock.now, nil, .zero)) }

    func touch() { state.withLock { $0.last = .now } }

    /// From now on a checksum of this many bytes may run between two reports.
    func allowChecksum(ofBytes bytes: Int64) {
        state.withLock { $0.checksum = WatchdogTimings.checksum(ofBytes: bytes) }
    }

    fileprivate func check(
        _ timings: WatchdogTimings, progressBased: Bool, limit: Duration, stall: Duration
    ) -> WatchdogError? {
        let now = ContinuousClock.now
        return state.withLock { s in
            let stall = stall + s.checksum
            if let last = s.last { return now - last > stall ? .stalled(stall) : nil }
            guard progressBased else { return now - s.started > limit ? .timedOut(limit) : nil }
            return now - s.started > timings.firstByte ? .noFirstByte(timings.firstByte) : nil
        }
    }
}

private final class Once: Sendable {
    private let done = Mutex(false)
    var isDone: Bool { done.withLock { $0 } }
    func claim() -> Bool { done.withLock { if $0 { return false }; $0 = true; return true } }
}

enum Watchdog {
    /// Runs `operation` and cancels it when it stops making progress. Returns as soon as the watchdog fires,
    /// even if the operation ignores cancellation; `finished` completes when the operation really ends
    /// (callers keep the job claimed until then).
    static func run<T: Sendable>(
        _ timings: WatchdogTimings,
        progressBased: Bool,
        limit: Duration? = nil,
        stall: Duration? = nil,
        operation: @escaping @Sendable (ProgressMark) async throws -> T
    ) async -> (result: Result<T, any Error>, finished: Task<Void, Never>) {
        let stall = stall ?? timings.stall
        let mark = ProgressMark()
        let task = Task { try await operation(mark) }
        let finished = Task { _ = await task.result }
        let once = Once()
        let limit = limit ?? timings.overall()
        let result: Result<T, any Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Result<T, any Error>, Never>) in
                Task {
                    let result = await task.result
                    if once.claim() { continuation.resume(returning: result) }
                }
                Task {
                    while !once.isDone {
                        try? await Task.sleep(for: timings.tick)
                        if let error = mark.check(timings, progressBased: progressBased, limit: limit, stall: stall) {
                            if once.claim() {
                                task.cancel()
                                continuation.resume(returning: .failure(error))
                            }
                            return
                        }
                    }
                }
            }
        } onCancel: {
            task.cancel()
        }
        return (result, finished)
    }

    /// `run` for callers that do not need `finished`: waits for neither the operation's end nor its cleanup.
    static func value<T: Sendable>(
        _ timings: WatchdogTimings, progressBased: Bool, limit: Duration? = nil, stall: Duration? = nil,
        operation: @escaping @Sendable (ProgressMark) async throws -> T
    ) async throws -> T {
        try await run(timings, progressBased: progressBased, limit: limit, stall: stall, operation: operation).result.get()
    }
}
