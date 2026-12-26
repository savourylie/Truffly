import Foundation
import Testing
@testable import DigUpKit

@Suite struct ScoreWorkersTests {
    private static func normalizedVector(seed: UInt64) -> [Float] {
        var state = seed &+ 0x9E37_79B9_7F4A_7C15
        var values = [Float](repeating: 0, count: Vectors.dimension)
        var normSq: Float = 0
        for i in 0..<Vectors.dimension {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let u = Float(state >> 40) / Float(1 << 24)
            let v = u * 2 - 1
            values[i] = v
            normSq += v * v
        }
        let invNorm = 1 / normSq.squareRoot()
        for i in 0..<Vectors.dimension { values[i] *= invNorm }
        return values
    }

    private static func fill(storage: VectorStorage, rows: Int) {
        let rowBytes = Vectors.dimension * MemoryLayout<Float16>.stride
        for row in 0..<rows {
            let data = Vectors.half(normalizedVector(seed: UInt64(row + 1)))
            data.copyBytes(to: UnsafeMutableRawBufferPointer(start: storage.halves + row * Vectors.dimension,
                                                             count: rowBytes))
        }
    }

    @Test func resolvedWorkersClampsAcrossModesAndCoreCounts() {
        let threshold = VectorStorage.parallelThreshold
        let light = PerformanceMode.light.profile.maxScoreWorkers
        let balanced = PerformanceMode.balanced.profile.maxScoreWorkers
        let perf = PerformanceMode.performance.profile.maxScoreWorkers

        // Below threshold or portable (non-Accelerate) mode stays single-threaded.
        for rows in [0, 1, threshold - 1] {
            for maxWorkers in [-2, 0, 1, light, balanced, perf] {
                #expect(VectorStorage.resolvedWorkers(rows: rows, maxWorkers: maxWorkers, processorCount: 24,
                                                      parallelEnabled: true) == 1)
            }
        }
        #expect(VectorStorage.resolvedWorkers(rows: threshold, maxWorkers: perf, processorCount: 24,
                                              parallelEnabled: false) == 1)

        // Non-positive requested workers clamp to 1.
        #expect(VectorStorage.resolvedWorkers(rows: threshold, maxWorkers: -4, processorCount: 24,
                                              parallelEnabled: true) == 1)
        #expect(VectorStorage.resolvedWorkers(rows: threshold, maxWorkers: 0, processorCount: 24,
                                              parallelEnabled: true) == 1)

        // Single-core (or invalid 0-core) hosts never spawn more than 1 worker.
        for cores in [0, 1] {
            for maxWorkers in [1, light, balanced, perf] {
                #expect(VectorStorage.resolvedWorkers(rows: threshold, maxWorkers: maxWorkers, processorCount: cores,
                                                      parallelEnabled: true) == 1)
            }
        }

        // Small, medium, and high core counts obey min(maxWorkers, min(cores, max(2, cores / 2))).
        let expected: [(cores: Int, light: Int, balanced: Int, perf: Int)] = [
            (2, 2, 2, 2),
            (4, 2, 2, 2),
            (8, 2, 4, 4),
            (10, 2, 5, 5),
            (12, 2, 6, 6),
            (16, 2, 8, 8),
            (20, 2, 8, 10),
            (24, 2, 8, 12),
            (32, 2, 8, 12),
        ]
        for row in expected {
            #expect(VectorStorage.resolvedWorkers(rows: threshold, maxWorkers: light, processorCount: row.cores,
                                                  parallelEnabled: true) == row.light)
            #expect(VectorStorage.resolvedWorkers(rows: threshold, maxWorkers: balanced, processorCount: row.cores,
                                                  parallelEnabled: true) == row.balanced)
            #expect(VectorStorage.resolvedWorkers(rows: threshold, maxWorkers: perf, processorCount: row.cores,
                                                  parallelEnabled: true) == row.perf)
        }

        // Balanced mode matches legacy min(8, max(2, cores / 2)) identically for all hosts with >= 2 cores.
        for cores in 2...64 {
            let legacy = min(8, max(2, cores / 2))
            #expect(VectorStorage.resolvedWorkers(rows: threshold, maxWorkers: balanced, processorCount: cores,
                                                  parallelEnabled: true) == legacy)
        }
    }

    @Test func vectorStorageClampsScratchBlocks() throws {
        #expect(VectorStorage(rows: 0) == nil)
        #expect(VectorStorage(rows: -1) == nil)

        let threshold = VectorStorage.parallelThreshold
        let small = try #require(VectorStorage(rows: 16, maxWorkers: 12))
        #expect(small.workers == 1)

        let zero = try #require(VectorStorage(rows: threshold, maxWorkers: 0))
        #expect(zero.workers == 1)

        let one = try #require(VectorStorage(rows: threshold, maxWorkers: 1))
        #expect(one.workers == 1)

        let high = try #require(VectorStorage(rows: threshold, maxWorkers: 12))
        #expect(high.workers == VectorStorage.resolvedWorkers(rows: threshold, maxWorkers: 12))
    }

    @Test func scoreRowsMatchesExactlyAcrossWorkerCounts() throws {
        // 14 blocks (13 full + 37 tail rows) exercises all 12 workers concurrently with an uneven tail.
        let rows = VectorStorage.blockRows * 13 + 37
        let storage = try #require(VectorStorage(rows: rows, scratchWorkers: 12))
        Self.fill(storage: storage, rows: rows)
        let query = Self.normalizedVector(seed: 123_456)

        let baseline = Searcher.scoreRows(matrix: storage, rows: rows, query: query, workers: 1)
        #expect(baseline.count == rows)
        #expect(baseline.contains { abs($0) > 0.01 })

        for workers in [2, 8, 12] {
            let scores = Searcher.scoreRows(matrix: storage, rows: rows, query: query, workers: workers)
            #expect(scores == baseline)
        }

        // Also cover rows < workers so unused worker slices return cleanly.
        let tinyRows = 5
        let tinyBaseline = Searcher.scoreRows(matrix: storage, rows: tinyRows, query: query, workers: 1)
        for workers in [2, 8, 12] {
            #expect(Searcher.scoreRows(matrix: storage, rows: tinyRows, query: query, workers: workers) == tinyBaseline)
        }
    }

    @Test func searcherModeSwitchUpdatesWorkersAndPreservesRanking() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpScoreWorkers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = try IndexStore(directory: base)
        let rowCount = 120
        let query = Self.normalizedVector(seed: 999_999)
        try store.db.transaction {
            for i in 0..<rowCount {
                let id = try store.insert(Candidate(path: "/w/\(i).png", kind: .image, size: 1, mtime: 1,
                                                    inode: UInt64(i + 1), device: 1))
                let vec = (i == 42) ? query : Self.normalizedVector(seed: UInt64(i + 1))
                try store.addSegment(file: id, kind: .image, modality: .image, vector: vec)
            }
        }

        let searcher = try Searcher(store: store, loadVectors: false, maxScoreWorkers: 0)
        #expect(searcher.maxScoreWorkers == 1)
        #expect(searcher.activeScoreWorkers == 0)

        searcher.setMaxScoreWorkers(PerformanceMode.light.profile.maxScoreWorkers)
        let snapshot = try Searcher.loadSnapshot(directory: base,
                                                 maxWorkers: PerformanceMode.light.profile.maxScoreWorkers)
        searcher.setMaxScoreWorkers(PerformanceMode.performance.profile.maxScoreWorkers)
        searcher.apply(snapshot)
        // Applying a preloaded snapshot must preserve a mode change made while loading.
        #expect(searcher.maxScoreWorkers == PerformanceMode.performance.profile.maxScoreWorkers)
        #expect(searcher.activeScoreWorkers == 1)

        var referenceHits: [SearchHit]?
        for workers in [1, 2, 8, 12] {
            searcher.setMaxScoreWorkers(workers)
            #expect(searcher.maxScoreWorkers == workers)
            let hits = try searcher.search("", queryVector: query, limit: 10)
            #expect(hits.first?.path == "/w/42.png")
            if let referenceHits {
                #expect(hits.map(\.path) == referenceHits.map(\.path))
                #expect(hits.map(\.segmentID) == referenceHits.map(\.segmentID))
                #expect(hits.map(\.cosine) == referenceHits.map(\.cosine))
                #expect(hits.map(\.z) == referenceHits.map(\.z))
            } else {
                referenceHits = hits
            }
        }

        // Clamping guards against non-positive values and survives reload().
        searcher.setMaxScoreWorkers(-3)
        #expect(searcher.maxScoreWorkers == 1)
        searcher.setMaxScoreWorkers(PerformanceMode.balanced.profile.maxScoreWorkers)
        try searcher.reload()
        #expect(searcher.maxScoreWorkers == PerformanceMode.balanced.profile.maxScoreWorkers)
    }

    @Test func liveModeSwitchScalesWorkersWithoutReloadingAboveThreshold() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUpScoreWorkersLive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = try IndexStore(directory: base)
        let rows = VectorStorage.parallelThreshold
        let blob = Vectors.half(Self.normalizedVector(seed: 7))
        try store.db.transaction {
            let fileID = try store.insert(Candidate(path: "/live/a.png", kind: .image, size: 1, mtime: 1,
                                                    inode: 1, device: 1))
            for _ in 0..<rows {
                try store.db.run(
                    "INSERT INTO segments(file, kind, modality, vec) VALUES(?, 'image', 'image', ?)",
                    [.int(fileID), .blob(blob)]
                )
            }
        }

        let searcher = try Searcher(store: store, loadVectors: false,
                                    maxScoreWorkers: PerformanceMode.light.profile.maxScoreWorkers)
        let snapshot = try Searcher.loadSnapshot(directory: base,
                                                 maxWorkers: PerformanceMode.light.profile.maxScoreWorkers)
        searcher.apply(snapshot)

        for mode in [PerformanceMode.light, .balanced, .performance, .light] {
            let limit = mode.profile.maxScoreWorkers
            searcher.setMaxScoreWorkers(limit)
            #expect(searcher.activeScoreWorkers == VectorStorage.resolvedWorkers(rows: rows, maxWorkers: limit))
        }
    }
}
