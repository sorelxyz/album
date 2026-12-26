import Foundation
import NIOCore
import Synchronization
import XCTest
@testable import RollSync

/// One login never has more than six connections, also while old ones are closing. A server counts them per login, and
/// refuses more.
final class SFTPLimitTests: XCTestCase, @unchecked Sendable {
    private var box: SFTPBox!

    override func setUp() async throws { box = try await SFTPBox.start() }
    override func tearDown() async throws { box.stop() }

    /// Six calls that meet, so that six connections are kept after them.
    private func openSix(_ destination: SFTPDestination) async throws {
        box.setDelay(.milliseconds(100))
        try await list(destination, times: 6)
        box.setDelay(.zero)
        XCTAssertEqual(destination.pool.count, 6)
        XCTAssertEqual(box.client.open, 6)
    }

    private func list(_ destination: SFTPDestination, times: Int = 1) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<times { group.addTask { _ = try await destination.rootExists() } }
            try await group.waitForAll()
        }
    }

    /// After a sleep of the Mac, a call finds only connections that are too old.
    func testACallWaitsForTheCloseOfTheOldConnectionsItFinds() async throws {
        let later = Mutex<Duration>(.zero)
        let destination = box.destination(timings: .init(now: { .now + later.withLock { $0 } }))
        try await openSix(destination)
        later.withLock { $0 = .seconds(61) }
        box.client.setDelays(close: .milliseconds(300))
        try await list(destination)
        XCTAssertEqual(box.client.mostOpen, 6)
        XCTAssertEqual(box.log.logins, 7)
        XCTAssertEqual(destination.pool.count, 1)
    }

    func testACallWaitsForTheCloseOfConnectionsThatNobodyUsed() async throws {
        let destination = box.destination(timings: .init(idleTimeout: .milliseconds(300)))
        try await openSix(destination)
        box.client.setDelays(close: .milliseconds(400))
        try await waitUntil { destination.pool.count == 0 }
        try await list(destination)
        XCTAssertEqual(box.client.mostOpen, 6)
        XCTAssertEqual(box.log.logins, 7)
    }

    func testACancelledCallIsOverWhenItsConnectionIsClosed() async throws {
        let destination = box.destination()
        box.client.setDelays(connect: .milliseconds(400), close: .milliseconds(100))
        let calls = (0..<6).map { _ in Task { try await self.list(destination) } }
        try await waitUntil { self.box.client.open == 6 }
        let start = ContinuousClock.now
        for call in calls { call.cancel() }
        for call in calls {
            let result = await call.result
            XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertEqual(box.client.open, 0, "nothing is left that connects later")
        box.client.setDelays()
        try await openSix(destination)
        XCTAssertEqual(box.client.mostOpen, 6)
        XCTAssertEqual(box.log.logins, 6)
    }

    func testTwoPlacesOnOneLoginStayBelowTheLimitTogether() async throws {
        let first = box.destination(id: "hot"), second = box.destination(id: "cold")
        box.setDelay(.milliseconds(20))
        let start = ContinuousClock.now
        for _ in 0..<3 {
            async let some: Void = list(first, times: 8)
            async let others: Void = list(second, times: 8)
            _ = try await (some, others)
        }
        XCTAssertLessThanOrEqual(box.client.mostOpen, 6)
        XCTAssertLessThan(ContinuousClock.now - start, SFTPLogin.longestClose, "no call waited for the time limit")
        XCTAssertEqual(first.connectionLimit.available, 6)
    }

    /// The connections that one place keeps are closed for the other place, one at a time.
    func testAPlaceGetsTheRoomOfAKeptConnectionOfTheOther() async throws {
        let first = box.destination(id: "hot"), second = box.destination(id: "cold")
        try await openSix(first)
        box.client.setDelays(close: .milliseconds(200))
        try await list(second)
        XCTAssertEqual(box.client.mostOpen, 6)
        XCTAssertEqual(first.pool.count, 5)
        XCTAssertEqual(second.pool.count, 1)
        try await list(first)
        XCTAssertEqual(box.log.logins, 7, "the others are still good")
    }
}
