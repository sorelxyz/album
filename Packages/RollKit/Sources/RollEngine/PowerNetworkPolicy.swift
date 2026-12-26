import Foundation
import IOKit.ps
import Network
import Synchronization

public enum NetworkState: Sendable, Hashable {
    case satisfied(expensive: Bool, constrained: Bool)
    case unsatisfied
}

public struct BatteryState: Sendable, Hashable {
    public var onBattery: Bool
    /// Charge from 0 to 1, or nil when unknown (no battery).
    public var level: Double?

    public init(onBattery: Bool, level: Double?) {
        self.onBattery = onBattery
        self.level = level
    }
}

/// Decides when uploads wait. Order: the user's pause, then missing keys, then the network, then the battery.
public final class PowerNetworkPolicy: Sendable {
    public static let lowBatteryLevel = 0.2
    /// "Pause uploads" (`EngineConfig.uploadsPaused`), set by the engine.
    private let userPaused = Mutex(false)

    private let keysPresent: @Sendable () -> Bool
    private let network: @Sendable () -> NetworkState
    private let battery: @Sendable () -> BatteryState
    /// Keeps the live path monitor alive for as long as the policy.
    private let monitor: PathMonitorBox?

    public convenience init(
        keysPresent: @escaping @Sendable () -> Bool,
        network: @escaping @Sendable () -> NetworkState,
        battery: @escaping @Sendable () -> BatteryState
    ) {
        self.init(keysPresent: keysPresent, network: network, battery: battery, monitor: nil)
    }

    private init(
        keysPresent: @escaping @Sendable () -> Bool, network: @escaping @Sendable () -> NetworkState,
        battery: @escaping @Sendable () -> BatteryState, monitor: PathMonitorBox?
    ) {
        self.keysPresent = keysPresent
        self.network = network
        self.battery = battery
        self.monitor = monitor
    }

    /// Probes from `NWPathMonitor` and `IOPSCopyPowerSourcesInfo`.
    public static func live(keysPresent: @escaping @Sendable () -> Bool) -> PowerNetworkPolicy {
        let monitor = PathMonitorBox()
        return PowerNetworkPolicy(
            keysPresent: keysPresent, network: { monitor.state }, battery: { Self.readBattery() }, monitor: monitor)
    }

    /// The reason uploads wait, or nil. Destinations in a local folder pass `needsNetwork: false`.
    public func pauseReason(needsNetwork: Bool = true) -> PauseReason? {
        if userPaused.withLock({ $0 }) { return .userPaused }
        if !keysPresent() { return .missingKeys }
        if needsNetwork {
            switch network() {
            case .unsatisfied: return .noNetwork
            case .satisfied(let expensive, let constrained) where expensive || constrained: return .expensiveNetwork
            case .satisfied: break
            }
        }
        return isBatteryLow ? .lowBattery : nil
    }

    /// The Mac runs on battery, and there is less in it than uploads need.
    public var isBatteryLow: Bool {
        let power = battery()
        return power.onBattery && power.level.map { $0 < Self.lowBatteryLevel } ?? false
    }

    /// True when there is a network of any kind.
    public var hasNetwork: Bool { network() != .unsatisfied }

    /// Sets the user's pause; it wins over every other reason.
    public func setUserPaused(_ paused: Bool) {
        userPaused.withLock { $0 = paused }
    }

    // MARK: - Sleep

    /// Keeps the Mac from idle sleep while importing or uploading. Pass the token to `endActivity`.
    public func beginActivity(_ reason: String) -> NSObjectProtocol {
        ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: reason)
    }

    public func endActivity(_ token: NSObjectProtocol) {
        ProcessInfo.processInfo.endActivity(token)
    }

    // MARK: - Live probes

    static func readBattery() -> BatteryState {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return BatteryState(onBattery: false, level: nil) }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
            else { continue }
            let onBattery = description[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue
            let current = description[kIOPSCurrentCapacityKey] as? Int
            let maximum = description[kIOPSMaxCapacityKey] as? Int
            let level = current.flatMap { c in maximum.flatMap { $0 > 0 ? Double(c) / Double($0) : nil } }
            return BatteryState(onBattery: onBattery, level: level)
        }
        return BatteryState(onBattery: false, level: nil)
    }
}

/// The latest `NWPath`, read without waiting. Until the first update the network counts as satisfied.
private final class PathMonitorBox: Sendable {
    private let monitor = NWPathMonitor()
    private let latest = Mutex(NetworkState.satisfied(expensive: false, constrained: false))

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let state: NetworkState = path.status == .satisfied
                ? .satisfied(expensive: path.isExpensive, constrained: path.isConstrained)
                : .unsatisfied
            self?.latest.withLock { $0 = state }
        }
        monitor.start(queue: DispatchQueue(label: "app.roll.engine.network"))
    }

    deinit { monitor.cancel() }

    var state: NetworkState { latest.withLock { $0 } }
}
