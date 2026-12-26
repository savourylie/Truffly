import Foundation
#if os(Windows)
import WinSDK
#endif

/// Vectors are stored as 768 × float16 (1.5 KB each), kept that way in memory too, and scored as float32.
enum Vectors {
    static let dimension = 768

    static func half(_ vector: [Float]) -> Data {
        let halves = vector.map { Float16($0) }
        return halves.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// The vectors search scores, as stored (float16), plus room to turn `blockRows` of them into float32 at a time.
/// Half the memory of keeping float32 (70,000 vectors: 108 MB instead of 215) for ~2 ms more a query (2026-10-09).
///
/// It's mmap'd so that releasing it really frees it. Malloc keeps freed large blocks in its cache: a freed 60 MB matrix
/// (20k vectors) stayed in the app's footprint even after `malloc_zone_pressure_relief` (measured 2026-10-07), while
/// `munmap` returns it at once. (VirtualAlloc and VirtualFree on Windows.)
final class VectorStorage: @unchecked Sendable {
    static let blockRows = 1024
    static let parallelThreshold = 32_768
    #if canImport(Accelerate)
    static let defaultParallelEnabled = true
    #else
    static let defaultParallelEnabled = false
    #endif
    let rows: Int
    let workers: Int
    let halves: UnsafeMutablePointer<Float16>   // rows × dimension
    let block: UnsafeMutablePointer<Float>      // workers × blockRows × dimension
    private let raw: UnsafeMutableRawPointer
    private let bytes: Int

    /// Resolves the worker count for scoring `rows` vectors under a ceiling of `maxWorkers`.
    ///
    /// Returns `1` below `parallelThreshold` or when `parallelEnabled` is false (portable builds without Accelerate).
    /// Otherwise clamps `maxWorkers` to `>= 1` and caps it at `min(cores, max(2, cores / 2))` (where
    /// `cores = max(1, processorCount)`): keeping half the logical cores busy (at least 2 on multi-core machines)
    /// avoids oversubscribing E-cores and avoids spawning extra threads on 1-core machines. With `.balanced`
    /// (`maxWorkers = 8`) this matches `min(8, max(2, activeProcessorCount / 2))` on all machines with `>= 2` cores.
    static func resolvedWorkers(rows: Int,
                                maxWorkers: Int,
                                processorCount: Int = ProcessInfo.processInfo.activeProcessorCount,
                                parallelEnabled: Bool = defaultParallelEnabled) -> Int {
        guard parallelEnabled, rows >= Self.parallelThreshold else { return 1 }
        let requested = max(1, maxWorkers)
        let cores = max(1, processorCount)
        let hardwareCap = min(cores, max(2, cores / 2))
        return min(requested, hardwareCap)
    }

    /// Allocates `rows` float16 vectors plus up to `resolvedWorkers(rows:maxWorkers:)` float32 scratch blocks.
    convenience init?(rows: Int, maxWorkers: Int = PerformanceMode.balanced.profile.maxScoreWorkers) {
        self.init(rows: rows, scratchWorkers: Self.resolvedWorkers(rows: rows, maxWorkers: maxWorkers))
    }

    /// Allocates `rows` float16 vectors plus `scratchWorkers` (clamped to `>= 1`) float32 scratch blocks.
    /// Untouched scratch blocks remain unallocated physical pages on anonymous `mmap` until a query writes to them.
    init?(rows: Int, scratchWorkers: Int) {
        guard rows > 0 else { return nil }
        let workers = max(1, scratchWorkers)
        let halfBytes = rows * Vectors.dimension * MemoryLayout<Float16>.stride
        let blockBytes = workers * Self.blockRows * Vectors.dimension * MemoryLayout<Float>.stride
        bytes = halfBytes + blockBytes
        #if os(Windows)
        guard let raw = VirtualAlloc(nil, SIZE_T(bytes), DWORD(MEM_COMMIT | MEM_RESERVE), DWORD(PAGE_READWRITE))
        else { return nil }
        #else
        guard let raw = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), raw != MAP_FAILED
        else { return nil }
        #endif
        self.raw = raw
        self.rows = rows
        self.workers = workers
        halves = raw.bindMemory(to: Float16.self, capacity: rows * Vectors.dimension)
        block = (raw + halfBytes).bindMemory(to: Float.self, capacity: workers * Self.blockRows * Vectors.dimension)
    }

    func workerBlock(_ index: Int) -> UnsafeMutablePointer<Float> {
        block + index * Self.blockRows * Vectors.dimension
    }

    deinit {
        #if os(Windows)
        VirtualFree(raw, 0, DWORD(MEM_RELEASE))
        #else
        munmap(raw, bytes)
        #endif
    }
}
