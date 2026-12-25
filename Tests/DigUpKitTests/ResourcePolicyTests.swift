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
}
