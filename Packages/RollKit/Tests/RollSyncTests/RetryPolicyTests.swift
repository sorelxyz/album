import XCTest
@testable import RollSync

final class RetryPolicyTests: XCTestCase {
    func testDelayDoublesFromFiveSeconds() {
        XCTAssertEqual(RetryPolicy.delay(attempt: 0, jitter: 0), 5)
        XCTAssertEqual(RetryPolicy.delay(attempt: 1, jitter: 0), 10)
        XCTAssertEqual(RetryPolicy.delay(attempt: 4, jitter: 0), 80)
    }

    func testDelayCapsAtOneHour() {
        XCTAssertEqual(RetryPolicy.delay(attempt: 10, jitter: 0), 3600)
        XCTAssertEqual(RetryPolicy.delay(attempt: 10_000, jitter: 0), 3600)
    }

    func testJitterScalesDelay() {
        XCTAssertEqual(RetryPolicy.delay(attempt: 1, jitter: 0.2), 12, accuracy: 1e-9)
        XCTAssertEqual(RetryPolicy.delay(attempt: 1, jitter: -0.2), 8, accuracy: 1e-9)
        for _ in 0..<100 {
            let delay = RetryPolicy.delay(attempt: 2)
            XCTAssertGreaterThanOrEqual(delay, 16)
            XCTAssertLessThanOrEqual(delay, 24)
        }
    }
}
