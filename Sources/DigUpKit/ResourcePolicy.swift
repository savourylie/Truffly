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

/// User-selectable resource budget preset.
public enum PerformanceMode: String, CaseIterable, Codable, Sendable {
    case light
    case balanced
    case performance

    public var profile: PerformanceProfile {
        switch self {
        case .light:
            PerformanceProfile(
                vectorIdleSeconds: 45,
                encoderIdleSeconds: 180,
                thumbnailCacheCount: 150,
                thumbnailCacheBytes: 16 << 20,
                previewCacheBytes: 24 << 20,
                searchThrottleMs: 400,
                batteryThrottleMs: 300,
                fairThermalThrottleMs: 200,
                minReloadIntervalSeconds: 20,
                maxScoreWorkers: 2
            )
        case .balanced:
            PerformanceProfile(
                vectorIdleSeconds: 120,
                encoderIdleSeconds: 600,
                thumbnailCacheCount: 400,
                thumbnailCacheBytes: 32 << 20,
                previewCacheBytes: 48 << 20,
                searchThrottleMs: ResourcePolicy.searchThrottleMs,
                batteryThrottleMs: ResourcePolicy.batteryThrottleMs,
                fairThermalThrottleMs: ResourcePolicy.fairThermalThrottleMs,
                minReloadIntervalSeconds: 10,
                maxScoreWorkers: 8
            )
        case .performance:
            PerformanceProfile(
                vectorIdleSeconds: 300,
                encoderIdleSeconds: 900,
                thumbnailCacheCount: 800,
                thumbnailCacheBytes: 64 << 20,
                previewCacheBytes: 96 << 20,
                searchThrottleMs: 100,
                batteryThrottleMs: 50,
                fairThermalThrottleMs: 50,
                minReloadIntervalSeconds: 2,
                maxScoreWorkers: 12
            )
        }
    }
}

/// Concrete cache, retention, concurrency, and pacing limits derived from `PerformanceMode`.
public struct PerformanceProfile: Sendable, Equatable {
    public let vectorIdleSeconds: Double
    public let encoderIdleSeconds: Double
    public let thumbnailCacheCount: Int
    public let thumbnailCacheBytes: Int
    public let previewCacheBytes: Int
    public let searchThrottleMs: Int
    public let batteryThrottleMs: Int
    public let fairThermalThrottleMs: Int
    public let minReloadIntervalSeconds: Double
    public let maxScoreWorkers: Int

    public init(vectorIdleSeconds: Double, encoderIdleSeconds: Double, thumbnailCacheCount: Int,
                thumbnailCacheBytes: Int, previewCacheBytes: Int, searchThrottleMs: Int,
                batteryThrottleMs: Int, fairThermalThrottleMs: Int, minReloadIntervalSeconds: Double,
                maxScoreWorkers: Int) {
        self.vectorIdleSeconds = vectorIdleSeconds
        self.encoderIdleSeconds = encoderIdleSeconds
        self.thumbnailCacheCount = thumbnailCacheCount
        self.thumbnailCacheBytes = thumbnailCacheBytes
        self.previewCacheBytes = previewCacheBytes
        self.searchThrottleMs = searchThrottleMs
        self.batteryThrottleMs = batteryThrottleMs
        self.fairThermalThrottleMs = fairThermalThrottleMs
        self.minReloadIntervalSeconds = minReloadIntervalSeconds
        self.maxScoreWorkers = maxScoreWorkers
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
        evaluate(signals, mode: .balanced)
    }

    public static func evaluate(_ signals: ResourceSignals, mode: PerformanceMode) -> ResourceDecision {
        let profile = mode.profile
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
        if signals.searchActive { throttle = max(throttle, profile.searchThrottleMs) }
        if signals.thermal == .fair { throttle = max(throttle, profile.fairThermalThrottleMs) }
        if !signals.onACPower { throttle = max(throttle, profile.batteryThrottleMs) }
        if signals.memory != .normal { throttle = max(throttle, profile.searchThrottleMs) }

        return ResourceDecision(
            backfillBlocker: blocker,
            throttleMs: min(maxThrottleMs, throttle),
            stopHelper: signals.memory == .critical
        )
    }
}
