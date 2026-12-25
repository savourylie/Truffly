import Foundation

/// Cross-platform thermal state mirror so `ResourcePolicy` stays portable and unit-testable.
public enum ThermalLevel: Int, Sendable, Equatable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3
}

/// System memory pressure state reported by the OS.
public enum MemoryLevel: Int, Sendable, Equatable {
    case normal = 0
    case warning = 1
    case critical = 2
}

/// Native OS and app signals that govern background indexing pacing.
public struct ResourceSignals: Sendable, Equatable {
    public var isLowPowerMode: Bool
    public var thermal: ThermalLevel
    public var onACPower: Bool
    public var indexOnBattery: Bool
    public var memory: MemoryLevel
    public var searchActive: Bool

    public init(isLowPowerMode: Bool = false, thermal: ThermalLevel = .nominal, onACPower: Bool = true,
                indexOnBattery: Bool = true, memory: MemoryLevel = .normal, searchActive: Bool = false) {
        self.isLowPowerMode = isLowPowerMode
        self.thermal = thermal
        self.onACPower = onACPower
        self.indexOnBattery = indexOnBattery
        self.memory = memory
        self.searchActive = searchActive
    }
}

/// Resulting background indexing policy derived from `ResourceSignals`.
public struct ResourceDecision: Sendable, Equatable {
    /// Non-nil when backfill indexing (and cloud thumbnail backfill) should wait.
    public var backfillBlocker: String?
    /// Cooperative inter-batch delay (in milliseconds) sent to the indexing helper.
    public var throttleMs: Int
    /// True when the helper process should exit immediately to return memory to the OS.
    public var stopHelper: Bool

    public init(backfillBlocker: String?, throttleMs: Int, stopHelper: Bool) {
        self.backfillBlocker = backfillBlocker
        self.throttleMs = throttleMs
        self.stopHelper = stopHelper
    }
}

/// Pure, event-driven policy mapping native macOS power, thermal, memory, and search activity signals to
/// indexing pacing without monitoring other applications.
public enum ResourcePolicy {
    public static let searchThrottleMs = 250
    public static let batteryThrottleMs = 150
    public static let fairThermalThrottleMs = 100
    public static let maxThrottleMs = 2_000

    public static func evaluate(_ signals: ResourceSignals) -> ResourceDecision {
        var blocker: String?
        if signals.isLowPowerMode {
            blocker = "Low Power Mode"
        } else if signals.thermal == .serious || signals.thermal == .critical {
            blocker = "Mac is warm"
        } else if signals.memory != .normal {
            blocker = "high memory pressure"
        } else if !signals.indexOnBattery && !signals.onACPower {
            blocker = "on battery"
        }

        var throttle = 0
        if signals.searchActive { throttle = max(throttle, searchThrottleMs) }
        if signals.thermal == .fair { throttle = max(throttle, fairThermalThrottleMs) }
        if !signals.onACPower { throttle = max(throttle, batteryThrottleMs) }
        if signals.memory != .normal { throttle = max(throttle, searchThrottleMs) }

        return ResourceDecision(
            backfillBlocker: blocker,
            throttleMs: min(maxThrottleMs, throttle),
            stopHelper: signals.memory == .critical
        )
    }
}
