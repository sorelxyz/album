import Foundation
import Synchronization
import XCTest
@testable import RollSync

final class AsyncSemaphoreTests: XCTestCase {
    func testNeverExceedsTheLimit() async throws {
        let semaphore = AsyncSemaphore(limit: 3)
        let gauge = Gauge()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try await semaphore.withPermits {
                        gauge.enter()
                        try await Task.sleep(for: .milliseconds(5))
                        gauge.leave()
                    }
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(gauge.peak, 3)
        XCTAssertEqual(semaphore.available, 3)
    }

    func testMultiplePermitsAreTakenTogetherInOrder() async throws {
        let semaphore = AsyncSemaphore(limit: 3)
        try await semaphore.acquire(2)
        let order = Log()

        // Needs 2 while only 1 is free: it waits, and the later 1-permit request queues behind it.
        let big = Task {
            try await semaphore.acquire(2)
            order.append("big")
        }
        try await waitUntil { semaphore.queuedForTests == 1 }
        let small = Task {
            try await semaphore.acquire(1)
            order.append("small")
        }
        try await waitUntil { semaphore.queuedForTests == 2 }
        // One permit is free, but the 1-permit request does not jump ahead of the 2-permit one.
        XCTAssertEqual(semaphore.available, 1)
        XCTAssertEqual(order.entries, [])

        // Release one permit at a time. Grants happen inside `release`, so each step is checked before
        // any woken task runs: two waiters woken by one release would race to append to `order`.
        semaphore.release(1)
        // Two are free now: the head of the queue takes both together; the small request stays queued.
        XCTAssertEqual(semaphore.available, 0)
        XCTAssertEqual(semaphore.queuedForTests, 1)
        try await big.value
        XCTAssertEqual(order.entries, ["big"])

        semaphore.release(1)
        XCTAssertEqual(semaphore.available, 0)
        XCTAssertEqual(semaphore.queuedForTests, 0)
        try await small.value
        XCTAssertEqual(order.entries, ["big", "small"])

        semaphore.release(2)
        semaphore.release(1)
        XCTAssertEqual(semaphore.available, 3)
    }

    func testCancelledWaiterLeavesTheQueue() async throws {
        let semaphore = AsyncSemaphore(limit: 3)
        try await semaphore.acquire(3)
        let waiter = Task { try await semaphore.acquire(1) }
        try await waitUntil { semaphore.queuedForTests == 1 }
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("a cancelled waiter must throw")
        } catch is CancellationError {}
        XCTAssertEqual(semaphore.queuedForTests, 0)
        semaphore.release(3)
        XCTAssertEqual(semaphore.available, 3)
    }

    func testSFTPDestinationAllowsSixConnections() {
        let destination = SFTPDestination(
            id: "sftp", settings: SFTPSettings(host: "localhost", username: "u", rootPath: "roll"), password: "p")
        XCTAssertEqual(SFTPDestination.maxConnections, 6)
        XCTAssertEqual(destination.connectionLimit.limit, 6)
    }
}

/// An ordered, thread-safe list of strings.
final class Log: Sendable {
    private let state = Mutex<[String]>([])
    var entries: [String] { state.withLock { $0 } }
    func append(_ entry: String) { state.withLock { $0.append(entry) } }
}

/// Tracks how many callers are inside a section at once.
final class Gauge: Sendable {
    private let state = Mutex<(current: Int, peak: Int)>((0, 0))
    var current: Int { state.withLock { $0.current } }
    var peak: Int { state.withLock { $0.peak } }
    func enter() { state.withLock { $0.current += 1; $0.peak = max($0.peak, $0.current) } }
    func leave() { state.withLock { $0.current -= 1 } }
}

/// Polls `condition` every 5 ms for up to 5 s.
func waitUntil(_ condition: @Sendable () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    for _ in 0..<1000 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("condition not met within 5 s", file: file, line: line)
}
