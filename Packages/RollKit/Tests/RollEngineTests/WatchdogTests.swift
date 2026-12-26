import Foundation
@testable import RollEngine
import XCTest

final class WatchdogTests: XCTestCase {
    private let fast = WatchdogTimings(
        firstByte: .milliseconds(200), stall: .milliseconds(200), tick: .milliseconds(20), minimumBytesPerSecond: 1000)

    func testStallBudgetGrowsWithTheProgressStep() {
        // S3 reports after each 64 MiB part, four in parallel: 256 MiB at 256 KiB/s is 1024 s more.
        XCTAssertEqual(WatchdogTimings.standard.stall(forStep: 4 * (64 << 20)), .seconds(120 + 1024))
        XCTAssertEqual(WatchdogTimings.standard.stall(forStep: 0), .seconds(120))
    }

    func testSilentOperationIsCancelled() async {
        let (result, finished) = await Watchdog.run(fast, progressBased: true) { _ in
            try await Task.sleep(for: .seconds(30))
        }
        guard case .failure(let error) = result else { return XCTFail("expected a timeout") }
        XCTAssertEqual(error as? WatchdogError, .noFirstByte(.milliseconds(200)))
        await finished.value
    }

    func testOperationThatKeepsReportingIsNotCancelled() async throws {
        let value = try await Watchdog.value(fast, progressBased: true) { mark in
            for _ in 0..<10 {
                mark.touch()
                try await Task.sleep(for: .milliseconds(80))
            }
            return 42
        }
        XCTAssertEqual(value, 42)
    }

    func testLongerStepBudgetKeepsASlowStepAlive() async throws {
        // Progress every 400 ms: too slow for a 200 ms stall, fine with a 1000-byte step at 1000 B/s.
        let value = try await Watchdog.value(fast, progressBased: true, stall: fast.stall(forStep: 1000)) { mark in
            for _ in 0..<3 {
                mark.touch()
                try await Task.sleep(for: .milliseconds(400))
            }
            return 7
        }
        XCTAssertEqual(value, 7)
    }

    func testOverallLimitForCallsWithoutProgress() async {
        do {
            _ = try await Watchdog.value(fast, progressBased: false, limit: .milliseconds(150)) { _ in
                try await Task.sleep(for: .seconds(30))
            }
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? WatchdogError, .timedOut(.milliseconds(150)))
        }
    }
}
