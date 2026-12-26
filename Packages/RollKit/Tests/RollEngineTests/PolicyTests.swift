import Foundation
@testable import RollEngine
import Synchronization
import XCTest

final class PolicyTests: XCTestCase {
    private final class Probes: Sendable {
        let keys = Mutex(false)
        let network = Mutex(NetworkState.unsatisfied)
        let battery = Mutex(BatteryState(onBattery: true, level: 0.1))
    }

    func testPauseReasonPriority() {
        let probes = Probes()
        let policy = PowerNetworkPolicy(
            keysPresent: { probes.keys.withLock { $0 } },
            network: { probes.network.withLock { $0 } },
            battery: { probes.battery.withLock { $0 } })

        XCTAssertEqual(policy.pauseReason(), .missingKeys)
        probes.keys.withLock { $0 = true }
        XCTAssertEqual(policy.pauseReason(), .noNetwork)
        probes.network.withLock { $0 = .satisfied(expensive: true, constrained: false) }
        XCTAssertEqual(policy.pauseReason(), .expensiveNetwork)
        probes.network.withLock { $0 = .satisfied(expensive: false, constrained: true) }
        XCTAssertEqual(policy.pauseReason(), .expensiveNetwork)
        probes.network.withLock { $0 = .satisfied(expensive: false, constrained: false) }
        XCTAssertEqual(policy.pauseReason(), .lowBattery)
        probes.battery.withLock { $0 = BatteryState(onBattery: true, level: 0.2) }
        XCTAssertNil(policy.pauseReason())
        probes.battery.withLock { $0 = BatteryState(onBattery: false, level: 0.05) }
        XCTAssertNil(policy.pauseReason())
        probes.battery.withLock { $0 = BatteryState(onBattery: true, level: nil) }
        XCTAssertNil(policy.pauseReason())

        // A local folder destination does not need the network, but still waits for keys and battery.
        probes.network.withLock { $0 = .unsatisfied }
        probes.battery.withLock { $0 = BatteryState(onBattery: true, level: 0.1) }
        XCTAssertEqual(policy.pauseReason(needsNetwork: false), .lowBattery)
        probes.keys.withLock { $0 = false }
        XCTAssertEqual(policy.pauseReason(needsNetwork: false), .missingKeys)
    }

    func testLivePolicyAnswers() {
        // The live probes read NWPathMonitor and IOKit; this only checks that they run.
        let policy = PowerNetworkPolicy.live(keysPresent: { true })
        _ = policy.pauseReason()
        let token = policy.beginActivity("test")
        policy.endActivity(token)
    }
}
