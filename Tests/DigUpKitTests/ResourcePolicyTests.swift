import Foundation
import Testing
@testable import DigUpKit

@Suite struct ResourcePolicyTests {
    @Test func evaluatesPowerThermalMemoryAndSearchSignals() {
        let calm = ResourcePolicy.evaluate(ResourceSignals())
        #expect(calm.backfillBlocker == nil)
        #expect(calm.throttleMs == 0)
        #expect(!calm.stopHelper)

        let searching = ResourcePolicy.evaluate(ResourceSignals(searchActive: true))
        #expect(searching.backfillBlocker == nil)
        #expect(searching.throttleMs == ResourcePolicy.searchThrottleMs)
        #expect(!searching.stopHelper)

        let fair = ResourcePolicy.evaluate(ResourceSignals(thermal: .fair))
        #expect(fair.backfillBlocker == nil)
        #expect(fair.throttleMs == ResourcePolicy.fairThermalThrottleMs)

        let serious = ResourcePolicy.evaluate(ResourceSignals(thermal: .serious))
        #expect(serious.backfillBlocker == "Mac is warm")
        #expect(!serious.stopHelper)

        let lowPower = ResourcePolicy.evaluate(ResourceSignals(isLowPowerMode: true))
        #expect(lowPower.backfillBlocker == "Low Power Mode")

        let batteryWait = ResourcePolicy.evaluate(ResourceSignals(onACPower: false, indexOnBattery: false))
        #expect(batteryWait.backfillBlocker == "on battery")
        #expect(batteryWait.throttleMs == ResourcePolicy.batteryThrottleMs)

        let batteryAllow = ResourcePolicy.evaluate(ResourceSignals(onACPower: false, indexOnBattery: true))
        #expect(batteryAllow.backfillBlocker == nil)
        #expect(batteryAllow.throttleMs == ResourcePolicy.batteryThrottleMs)

        let combined = ResourcePolicy.evaluate(ResourceSignals(onACPower: false, indexOnBattery: true, searchActive: true))
        #expect(combined.throttleMs == max(ResourcePolicy.batteryThrottleMs, ResourcePolicy.searchThrottleMs))

        let memWarn = ResourcePolicy.evaluate(ResourceSignals(memory: .warning))
        #expect(memWarn.backfillBlocker == "high memory pressure")
        #expect(!memWarn.stopHelper)

        let memCrit = ResourcePolicy.evaluate(ResourceSignals(memory: .critical))
        #expect(memCrit.backfillBlocker == "high memory pressure")
        #expect(memCrit.stopHelper)
    }

    @Test func indexerHonorsCooperativeBatchDelay() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpThrottle-\(UUID().uuidString)")
        let docs = base.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for i in 0..<3 {
            try Data("searchable throttle document \(i) words".utf8).write(to: docs.appendingPathComponent("d\(i).txt"))
        }
        let store = try IndexStore(directory: base.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions()) { FakeEmbedder() }
        _ = try indexer.sync([docs])

        let started = Date()
        let states = try indexer.run(batchDelayMs: { 60 })
        let elapsed = Date().timeIntervalSince(started)
        #expect(states["done"] == 3)
        #expect(elapsed >= 0.15)
    }

    @Test func performanceModesMaintainExpectedOrderingAndDefaults() throws {
        let light = PerformanceMode.light.profile
        let balanced = PerformanceMode.balanced.profile
        let perf = PerformanceMode.performance.profile

        // Balanced preserves Phase 3.2.2–3.2.4 defaults.
        #expect(balanced.vectorIdleSeconds == 120)
        #expect(balanced.encoderIdleSeconds == 600)
        #expect(balanced.thumbnailCacheCount == 400)
        #expect(balanced.thumbnailCacheBytes == 32 << 20)
        #expect(balanced.previewCacheBytes == 48 << 20)
        #expect(balanced.searchThrottleMs == ResourcePolicy.searchThrottleMs)
        #expect(balanced.batteryThrottleMs == ResourcePolicy.batteryThrottleMs)
        #expect(balanced.fairThermalThrottleMs == ResourcePolicy.fairThermalThrottleMs)
        #expect(balanced.minReloadIntervalSeconds == 10)
        #expect(balanced.maxScoreWorkers == 8)

        // Retention, cache caps, and parallelism scale up from light -> balanced -> performance.
        #expect(light.vectorIdleSeconds < balanced.vectorIdleSeconds && balanced.vectorIdleSeconds < perf.vectorIdleSeconds)
        #expect(light.encoderIdleSeconds < balanced.encoderIdleSeconds && balanced.encoderIdleSeconds < perf.encoderIdleSeconds)
        #expect(light.thumbnailCacheCount < balanced.thumbnailCacheCount && balanced.thumbnailCacheCount < perf.thumbnailCacheCount)
        #expect(light.thumbnailCacheBytes < balanced.thumbnailCacheBytes && balanced.thumbnailCacheBytes < perf.thumbnailCacheBytes)
        #expect(light.previewCacheBytes < balanced.previewCacheBytes && balanced.previewCacheBytes < perf.previewCacheBytes)
        #expect(light.maxScoreWorkers < balanced.maxScoreWorkers && balanced.maxScoreWorkers < perf.maxScoreWorkers)

        // Throttling and minimum reload intervals relax from light -> balanced -> performance.
        #expect(light.searchThrottleMs > balanced.searchThrottleMs && balanced.searchThrottleMs > perf.searchThrottleMs)
        #expect(light.batteryThrottleMs > balanced.batteryThrottleMs && balanced.batteryThrottleMs > perf.batteryThrottleMs)
        #expect(light.fairThermalThrottleMs >= balanced.fairThermalThrottleMs && balanced.fairThermalThrottleMs >= perf.fairThermalThrottleMs)
        #expect(light.minReloadIntervalSeconds > balanced.minReloadIntervalSeconds && balanced.minReloadIntervalSeconds > perf.minReloadIntervalSeconds)

        // Default overload matches .balanced identically, while light throttles harder and performance yields less.
        let searching = ResourceSignals(searchActive: true)
        #expect(ResourcePolicy.evaluate(searching) == ResourcePolicy.evaluate(searching, mode: .balanced))
        #expect(ResourcePolicy.evaluate(searching, mode: .light).throttleMs == light.searchThrottleMs)
        #expect(ResourcePolicy.evaluate(searching, mode: .performance).throttleMs == perf.searchThrottleMs)

        // Safety blockers remain invariant across modes.
        for mode in PerformanceMode.allCases {
            #expect(ResourcePolicy.evaluate(ResourceSignals(memory: .critical), mode: mode).stopHelper)
            #expect(ResourcePolicy.evaluate(ResourceSignals(isLowPowerMode: true), mode: mode).backfillBlocker == "Low Power Mode")
            #expect(ResourcePolicy.evaluate(ResourceSignals(thermal: .serious), mode: mode).backfillBlocker == "Mac is warm")
        }

        // Codable rawValue round-trip.
        for mode in PerformanceMode.allCases {
            let encoded = try JSONEncoder().encode(mode)
            let decoded = try JSONDecoder().decode(PerformanceMode.self, from: encoded)
            #expect(decoded == mode)
        }
    }
}
