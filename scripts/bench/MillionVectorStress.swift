import Darwin
import DigUpKit
import Foundation
import SQLite3

// Isolated 1,000,000-vector stress test (Phase 3.2.6).
// Exercises memory stability over repeated load/release cycles, concurrent read/write indexing,
// non-blocking background snapshot preload, cancellation latency, a 100-query soak, and full
// 545k-file pagination without touching real DigUp or Truffly indexes.

struct Config {
    var vectors = 1_000_000
    var cycles = 10
    var soak = 100
    var writerBatches = 20
    var writerBatchSize = 10
    var jsonOut: URL?
    var keep = false
}

func parseArgs() -> Config {
    var config = Config()
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--vectors" where i + 1 < args.count:
            config.vectors = max(10_000, Int(args[i + 1]) ?? 1_000_000); i += 2
        case "--cycles" where i + 1 < args.count:
            config.cycles = max(1, Int(args[i + 1]) ?? 10); i += 2
        case "--soak" where i + 1 < args.count:
            config.soak = max(10, Int(args[i + 1]) ?? 100); i += 2
        case "--out" where i + 1 < args.count:
            config.jsonOut = URL(fileURLWithPath: args[i + 1]); i += 2
        case "--keep":
            config.keep = true; i += 1
        default:
            fputs("Unknown argument: \(args[i])\n", stderr); exit(2)
        }
    }
    return config
}

let dim = 768
let vecBytes = dim * MemoryLayout<Float16>.stride

func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func ms(from start: UInt64, to end: UInt64) -> Double { Double(end - start) / 1_000_000.0 }

func physFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / (1024.0 * 1024.0) : 0
}

func relief() { malloc_zone_pressure_relief(nil, 0) }

func sysctlString(_ name: String) -> String {
    var size = 0
    sysctlbyname(name, nil, &size, nil, 0)
    guard size > 0 else { return "unknown" }
    var buf = [UInt8](repeating: 0, count: size)
    sysctlbyname(name, &buf, &size, nil, 0)
    if let nul = buf.firstIndex(of: 0) { return String(decoding: buf[..<nul], as: UTF8.self) }
    return String(decoding: buf, as: UTF8.self)
}

struct Stats: Codable {
    let minMs: Double
    let p50Ms: Double
    let p95Ms: Double
    let p99Ms: Double
    let maxMs: Double
    let meanMs: Double
    let samples: Int

    init(_ values: [Double]) {
        let sorted = values.sorted()
        let n = sorted.count
        samples = n
        guard n > 0 else { minMs = 0; p50Ms = 0; p95Ms = 0; p99Ms = 0; maxMs = 0; meanMs = 0; return }
        minMs = sorted[0]
        maxMs = sorted[n - 1]
        meanMs = sorted.reduce(0, +) / Double(n)
        func pct(_ p: Double) -> Double {
            sorted[min(n - 1, max(0, Int((Double(n - 1) * p).rounded())))]
        }
        p50Ms = pct(0.50); p95Ms = pct(0.95); p99Ms = pct(0.99)
    }
}

struct RNG {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        var x = state
        x &+= 0x9e3779b97f4a7c15
        x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
        state = x
        return x ^ (x >> 31)
    }
    mutating func nextFloatSigned() -> Float {
        Float(UInt32(truncatingIfNeeded: next() >> 40)) / Float(1 << 23) - 1.0
    }
}

func makeUnitVector(rng: inout RNG) -> [Float] {
    var v = [Float](repeating: 0, count: dim)
    var sumSq = 0.0
    for j in 0..<dim {
        let x = rng.nextFloatSigned()
        v[j] = x; sumSq += Double(x) * Double(x)
    }
    let inv = Float(1.0 / max(sumSq.squareRoot(), 1e-12))
    for j in 0..<dim { v[j] *= inv }
    return v
}

final class VectorBank {
    private let basis: [[Float]]
    private var rng = RNG(seed: 0x54727566666c79)

    init() {
        var r = RNG(seed: 0x1234_5678_9abc_def0)
        basis = (0..<128).map { _ in makeUnitVector(rng: &r) }
    }

    func fill(into out: UnsafeMutablePointer<Float16>, query: [Float]?, weight: Float) {
        let a = basis[Int(rng.next() % 128)]
        let b = basis[Int(rng.next() % 128)]
        let alpha = 0.3 + 0.4 * ((rng.nextFloatSigned() + 1) * 0.5)
        let beta = 1.0 - alpha
        var sumSq: Float = 0
        var tmp = [Float](repeating: 0, count: dim)
        if let q = query {
            let rem = 1.0 - weight
            for j in 0..<dim {
                let x = weight * q[j] + rem * (alpha * a[j] + beta * b[j])
                tmp[j] = x; sumSq += x * x
            }
        } else {
            for j in 0..<dim {
                let x = alpha * a[j] + beta * b[j]
                tmp[j] = x; sumSq += x * x
            }
        }
        let inv = 1.0 / max(sumSq.squareRoot(), 1e-12)
        for j in 0..<dim { out[j] = Float16(tmp[j] * inv) }
    }
}

let commonWords = [
    "report", "budget", "invoice", "meeting", "project", "quarterly", "summary", "review",
    "design", "client", "notes", "draft", "schedule", "receipt", "travel", "contract",
    "product", "release", "testing", "performance", "search", "cloud", "photo", "backup",
    "architecture", "security", "database", "storage", "memory", "latency", "update", "plan",
    "finance", "tax", "statement", "hardware", "store", "airport", "hotel", "ticket",
    "revenue", "forecast", "metrics", "roadmap", "milestone", "sprint", "feedback", "proposal",
]
let zhWords = ["季度", "報表", "預算", "發票", "會議", "記錄", "專案", "設計", "客戶", "合約", "旅行", "收據", "架構", "效能", "搜尋", "雲端"]

func makeParagraph(rng: inout RNG, words: Int, idToken: String? = nil, includeZh: Bool = false) -> String {
    var out = ""
    out.reserveCapacity(words * 9 + 32)
    for w in 0..<words {
        if w > 0 { out.append(" ") }
        if includeZh && w % 7 == 0 {
            out.append(zhWords[Int(rng.next() % UInt64(zhWords.count))])
        } else {
            out.append(commonWords[Int(rng.next() % UInt64(commonWords.count))])
        }
    }
    if let idToken { out.append(" "); out.append(idToken) }
    return out
}

func populate(dir: URL, vectors: Int, queryVec: [Float]) throws -> (dbPath: String, files: Int, segments: Int, dbMiB: Double, seconds: Double) {
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let start = nowNs()
    let dbPath: String
    do {
        let store = try IndexStore(directory: dir)
        try store.setMeta("vector_source", "synthetic-stress")
        try store.setMeta("fingerprint", "synthetic-stress | stress")
        dbPath = store.file.path
    }
    var db: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
        fatalError("open failed")
    }
    defer { sqlite3_close(db) }
    func exec(_ sql: String) {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            fatalError("SQLite error: \(msg)")
        }
    }
    func prep(_ sql: String) -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { fatalError("prepare failed") }
        return stmt
    }
    exec("PRAGMA synchronous = OFF; PRAGMA journal_mode = WAL; PRAGMA cache_size = -131072;")
    let insFile = prep("INSERT INTO files(id, path, kind, size, mtime, inode, device, state, info, indexed_at) VALUES(?,?,?,?,?,?,?,'done',?,?)")
    let insSeg = prep("INSERT INTO segments(id, file, kind, modality, loc, loc_end, excerpt, vec) VALUES(?,?,?,?,?,?,?,?)")
    let insFts = prep("INSERT INTO fts(rowid, name, body, original) VALUES(?,?,?,NULL)")
    defer { sqlite3_finalize(insFile); sqlite3_finalize(insSeg); sqlite3_finalize(insFts) }

    let bank = VectorBank()
    var rng = RNG(seed: UInt64(vectors) ^ 0xdead_beef_cafe_babe)
    let half = UnsafeMutablePointer<Float16>.allocate(capacity: dim)
    defer { half.deallocate() }

    var nextFileID: Int64 = 1, nextSegID: Int64 = 1, vecDone = 0
    var pdfFile: Int64 = 0, pdfLeft = 0, pdfPage = 0
    var docFile: Int64 = 0, docLeft = 0, docChunk = 0
    let planted = Set((0..<25).map { (vectors / 26) * ($0 + 1) })
    let rarePos = vectors / 2

    func insertFile(path: String, kind: String, size: Int64, info: String?, nameText: String, folder: String) -> Int64 {
        let fid = nextFileID; nextFileID += 1
        sqlite3_reset(insFile)
        sqlite3_bind_int64(insFile, 1, fid)
        sqlite3_bind_text(insFile, 2, path, -1, transient)
        sqlite3_bind_text(insFile, 3, kind, -1, transient)
        sqlite3_bind_int64(insFile, 4, size)
        sqlite3_bind_double(insFile, 5, 1_735_000_000.0 - Double(fid % 10_000_000))
        sqlite3_bind_int64(insFile, 6, fid + 1000)
        sqlite3_bind_int64(insFile, 7, 1)
        if let info { sqlite3_bind_text(insFile, 8, info, -1, transient) } else { sqlite3_bind_null(insFile, 8) }
        sqlite3_bind_double(insFile, 9, 1_735_100_000.0)
        guard sqlite3_step(insFile) == SQLITE_DONE else { fatalError("insFile") }

        let sid = nextSegID; nextSegID += 1
        sqlite3_reset(insSeg)
        sqlite3_bind_int64(insSeg, 1, sid); sqlite3_bind_int64(insSeg, 2, fid)
        sqlite3_bind_text(insSeg, 3, "name", -1, transient); sqlite3_bind_text(insSeg, 4, "none", -1, transient)
        sqlite3_bind_null(insSeg, 5); sqlite3_bind_null(insSeg, 6); sqlite3_bind_null(insSeg, 7); sqlite3_bind_null(insSeg, 8)
        guard sqlite3_step(insSeg) == SQLITE_DONE else { fatalError("insSeg name") }

        sqlite3_reset(insFts)
        sqlite3_bind_int64(insFts, 1, sid)
        sqlite3_bind_text(insFts, 2, nameText, -1, transient)
        sqlite3_bind_text(insFts, 3, folder, -1, transient)
        guard sqlite3_step(insFts) == SQLITE_DONE else { fatalError("insFts name") }
        return fid
    }

    func insertVec(file: Int64, kind: String, mod: String, loc: Double?, locEnd: Double?, excerpt: String?, body: String?, weight: Float?) {
        let sid = nextSegID; nextSegID += 1
        bank.fill(into: half, query: weight == nil ? nil : queryVec, weight: weight ?? 0)
        sqlite3_reset(insSeg)
        sqlite3_bind_int64(insSeg, 1, sid); sqlite3_bind_int64(insSeg, 2, file)
        sqlite3_bind_text(insSeg, 3, kind, -1, transient); sqlite3_bind_text(insSeg, 4, mod, -1, transient)
        if let loc { sqlite3_bind_double(insSeg, 5, loc) } else { sqlite3_bind_null(insSeg, 5) }
        if let locEnd { sqlite3_bind_double(insSeg, 6, locEnd) } else { sqlite3_bind_null(insSeg, 6) }
        if let excerpt { sqlite3_bind_text(insSeg, 7, excerpt, -1, transient) } else { sqlite3_bind_null(insSeg, 7) }
        sqlite3_bind_blob(insSeg, 8, half, Int32(vecBytes), transient)
        guard sqlite3_step(insSeg) == SQLITE_DONE else { fatalError("insSeg vec") }
        if let body {
            sqlite3_reset(insFts)
            sqlite3_bind_int64(insFts, 1, sid)
            sqlite3_bind_text(insFts, 2, "", -1, transient)
            sqlite3_bind_text(insFts, 3, body, -1, transient)
            guard sqlite3_step(insFts) == SQLITE_DONE else { fatalError("insFts body") }
        }
    }

    exec("BEGIN TRANSACTION")
    while vecDone < vectors {
        if vecDone > 0 && vecDone % 20_000 == 0 {
            exec("COMMIT"); exec("BEGIN TRANSACTION")
        }
        let slot = vecDone % 20
        let w: Float? = planted.contains(vecDone) ? (0.72 + Float(vecDone % 5) * 0.05) : nil
        let rare = vecDone == rarePos ? "TRX904218" : nil
        let zh = vecDone % 10 == 0
        if slot < 4 {
            let name = "Screenshot_\(vecDone).png"
            let fid = insertFile(path: "/stress/Screenshots/\(name)", kind: "screenshot", size: 420_000,
                                 info: "{\"width\":\"1440\",\"height\":\"900\"}", nameText: name, folder: "stress Screenshots")
            insertVec(file: fid, kind: "image", mod: "image", loc: nil, locEnd: nil, excerpt: nil, body: nil, weight: w)
            let ocrSid = nextSegID; nextSegID += 1
            let ocr = makeParagraph(rng: &rng, words: 35, idToken: rare, includeZh: zh)
            sqlite3_reset(insSeg)
            sqlite3_bind_int64(insSeg, 1, ocrSid); sqlite3_bind_int64(insSeg, 2, fid)
            sqlite3_bind_text(insSeg, 3, "ocr", -1, transient); sqlite3_bind_text(insSeg, 4, "none", -1, transient)
            sqlite3_bind_null(insSeg, 5); sqlite3_bind_null(insSeg, 6)
            sqlite3_bind_text(insSeg, 7, String(ocr.prefix(160)), -1, transient); sqlite3_bind_null(insSeg, 8)
            guard sqlite3_step(insSeg) == SQLITE_DONE else { fatalError("insSeg ocr") }
            sqlite3_reset(insFts)
            sqlite3_bind_int64(insFts, 1, ocrSid); sqlite3_bind_text(insFts, 2, "", -1, transient)
            sqlite3_bind_text(insFts, 3, ocr, -1, transient)
            guard sqlite3_step(insFts) == SQLITE_DONE else { fatalError("insFts ocr") }
        } else if slot < 8 {
            let name = "IMG_\(vecDone).heic"
            let fid = insertFile(path: "/stress/Photos/\(name)", kind: "image", size: 2_800_000,
                                 info: "{\"width\":\"4032\",\"height\":\"3024\"}", nameText: name, folder: "stress Photos")
            insertVec(file: fid, kind: "image", mod: "image", loc: nil, locEnd: nil, excerpt: nil, body: nil, weight: w)
        } else if slot < 15 {
            if pdfLeft == 0 {
                let long = nextFileID % 6 == 0
                let pages = long ? 60 : 7
                pdfLeft = pages; pdfPage = 1
                let name = long ? "Manual_\(nextFileID).pdf" : "Report_\(nextFileID).pdf"
                pdfFile = insertFile(path: "/stress/Documents/\(name)", kind: "pdf", size: Int64(pages * 85_000),
                                     info: "{\"pages\":\"\(pages)\"}", nameText: name, folder: "stress Documents")
            }
            let body = makeParagraph(rng: &rng, words: 75, idToken: rare, includeZh: zh)
            insertVec(file: pdfFile, kind: "page", mod: "text", loc: Double(pdfPage), locEnd: nil,
                      excerpt: String(body.prefix(160)), body: body, weight: w)
            pdfPage += 1; pdfLeft -= 1
        } else if slot < 18 {
            if docLeft == 0 {
                docLeft = 5; docChunk = 1
                let name = "Notes_\(nextFileID).md"
                docFile = insertFile(path: "/stress/Notes/\(name)", kind: "doc", size: 24_000,
                                     info: "{\"chunks\":\"5\"}", nameText: name, folder: "stress Notes")
            }
            let body = makeParagraph(rng: &rng, words: 75, idToken: rare, includeZh: zh)
            insertVec(file: docFile, kind: "chunk", mod: "text", loc: Double(docChunk), locEnd: nil,
                      excerpt: String(body.prefix(160)), body: body, weight: w)
            docChunk += 1; docLeft -= 1
        } else if slot == 18 {
            let name = "Clip_\(vecDone).mp4"
            let fid = insertFile(path: "/stress/Videos/\(name)", kind: "video", size: 42_000_000,
                                 info: "{\"duration\":\"18.0\"}", nameText: name, folder: "stress Videos")
            insertVec(file: fid, kind: "frame", mod: "image", loc: 3.0, locEnd: 6.0, excerpt: nil, body: nil, weight: w)
        } else {
            let name = "Memo_\(vecDone).m4a"
            let fid = insertFile(path: "/stress/Audio/\(name)", kind: "audio", size: 1_200_000,
                                 info: "{\"duration\":\"60.0\"}", nameText: name, folder: "stress Audio")
            insertVec(file: fid, kind: "audio", mod: "audio", loc: 0.0, locEnd: 30.0, excerpt: nil, body: nil, weight: w)
        }
        vecDone += 1
    }
    exec("COMMIT")
    exec("PRAGMA wal_checkpoint(TRUNCATE);")
    exec("PRAGMA optimize;")
    let dbMiB = Double(IndexStore.size(of: URL(fileURLWithPath: dbPath))) / (1024.0 * 1024.0)
    return (dbPath, Int(nextFileID - 1), Int(nextSegID - 1), dbMiB, ms(from: start, to: nowNs()) / 1000.0)
}

struct StressReport: Codable {
    let timestamp: String
    let cpu: String
    let cores: Int
    let ramGB: Double
    let osVersion: String
    let vectors: Int
    let files: Int
    let segments: Int
    let dbMiB: Double
    let populateSeconds: Double
    let cycleLoadedMB: [Double]
    let cycleReleasedMB: [Double]
    let cycleDriftMB: Double
    let cycleLoadMs: Stats
    let soakSemanticMs: Stats
    let soakRareMs: Stats
    let soakCommonMs: Stats
    let soakMultiMs: Stats
    let soakWindowFilteredMs: Stats
    let soakStartMB: Double
    let soakEndMB: Double
    let soakGrowthMB: Double
    let rareHitFound: Bool
    let countsConsistencyOK: Bool
    let cancelLatencyMs: Double
    let preloadWallMs: Double
    let keywordDuringPreloadMs: Stats
    let concurrentWriterErrors: Int
    let concurrentWriterInserted: Int
    let concurrentSearchMs: Stats
    let concurrentFinalVectors: Int
    let cloudScanTotalMs: Double
    let cloudScanRows: Int
    let cloudScanPages: Int
    let quickCheck: String
}

let config = parseArgs()
let root = FileManager.default.temporaryDirectory.appendingPathComponent("truffly-stress-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { if !config.keep { try? FileManager.default.removeItem(at: root) } }

let cpu = sysctlString("machdep.cpu.brand_string")
let cores = ProcessInfo.processInfo.activeProcessorCount
let ramGB = Double(ProcessInfo.processInfo.physicalMemory) / Double(1 << 30)
let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
print("Truffly 1M-Vector Stress Test (Phase 3.2.6)")
print("Host: \(cpu) · \(cores) cores · \(String(format: "%.0f", ramGB)) GB RAM · \(osVersion)")

var qRng = RNG(seed: 0xfeed_face_dead_beef)
let queryVec = makeUnitVector(rng: &qRng)

let pop = try populate(dir: root, vectors: config.vectors, queryVec: queryVec)
print(String(format: "[1/6] Populated %d vectors (%d files, %d segments, %.1f MiB) in %.1f s",
             config.vectors, pop.files, pop.segments, pop.dbMiB, pop.seconds))

// 1. Repeated loadSnapshot / apply / search / release cycles (memory leak check).
let store = try IndexStore(directory: root)
let searcher = try Searcher(store: store, loadVectors: false)
var loadedMB: [Double] = []
var releasedMB: [Double] = []
var loadTimes: [Double] = []

for c in 1...config.cycles {
    let t0 = nowNs()
    do {
        let snap = try Searcher.loadSnapshot(directory: root)
        searcher.apply(snap)
    }
    loadTimes.append(ms(from: t0, to: nowNs()))
    _ = try searcher.search("zzzznonexistentword", queryVector: queryVec, limit: 40)
    _ = try searcher.search("TRX904218", queryVector: queryVec, limit: 40)
    _ = try searcher.searchWithCounts("quarterly budget report", queryVector: queryVec, kinds: [.pdf, .doc], limit: 120)
    relief()
    loadedMB.append(physFootprintMB())
    searcher.releaseVectors()
    relief()
    releasedMB.append(physFootprintMB())
    if c == 1 || c == config.cycles / 2 || c == config.cycles {
        print(String(format: "[2/6] Cycle %d/%d: load %.0f ms · loaded %.1f MiB · released %.1f MiB",
                     c, config.cycles, loadTimes.last!, loadedMB.last!, releasedMB.last!))
    }
}
let driftMB = (releasedMB.last ?? 0) - (releasedMB.dropFirst().first ?? releasedMB.first ?? 0)
let releaseReclaimedMB = (loadedMB.last ?? 0) - (releasedMB.last ?? 0)

// 2. Non-blocking background preload while running keyword searches.
let kwDuringPreloadLock = NSLock()
var kwDuringPreload: [Double] = []
let preloadDone = DispatchSemaphore(value: 0)
let preloadStart = nowNs()
var preloadedSnap: Searcher.VectorSnapshot?
var preloadError: Error?
let snapBox = UnsafeMutablePointer<Searcher.VectorSnapshot?>.allocate(capacity: 1)
snapBox.initialize(to: nil)
let errBox = UnsafeMutablePointer<Error?>.allocate(capacity: 1)
errBox.initialize(to: nil)
let snapAddr = UInt(bitPattern: snapBox)
let errAddr = UInt(bitPattern: errBox)
let rootPath = root.path
DispatchQueue.global(qos: .utility).async {
    do {
        let s = try Searcher.loadSnapshot(directory: URL(fileURLWithPath: rootPath))
        UnsafeMutablePointer<Searcher.VectorSnapshot?>(bitPattern: snapAddr)!.pointee = s
    } catch {
        UnsafeMutablePointer<Error?>(bitPattern: errAddr)!.pointee = error
    }
    preloadDone.signal()
}
while preloadDone.wait(timeout: .now()) == .timedOut {
    let t0 = nowNs()
    _ = try searcher.search("TRX904218", queryVector: nil, limit: 40, prefixLast: true)
    kwDuringPreloadLock.withLock { kwDuringPreload.append(ms(from: t0, to: nowNs())) }
}
let preloadWallMs = ms(from: preloadStart, to: nowNs())
preloadedSnap = snapBox.pointee
preloadError = errBox.pointee
snapBox.deinitialize(count: 1); snapBox.deallocate()
errBox.deinitialize(count: 1); errBox.deallocate()
guard preloadError == nil else { fatalError("preload failed: \(String(describing: preloadError))") }
if let snap = preloadedSnap {
    searcher.apply(snap)
    preloadedSnap = nil
}
let kwPreloadStats = Stats(kwDuringPreload)
print(String(format: "[3/6] Preload overlap: wall %.0f ms · %d keyword queries during load (p50 %.2f ms, max %.2f ms)",
             preloadWallMs, kwPreloadStats.samples, kwPreloadStats.p50Ms, kwPreloadStats.maxMs))

// 3. Cancellation latency check + 100-query soak + consistency check.
let cancelStart = nowNs()
let cancelledHits = try searcher.search("quarterly budget report", queryVector: queryVec, limit: 40, isCancelled: { true })
let cancelMs = ms(from: cancelStart, to: nowNs())
precondition(cancelledHits.isEmpty)

let rareHits = try searcher.search("TRX904218", queryVector: queryVec, limit: 40)
let rareFound = rareHits.contains { $0.excerpt?.contains("TRX904218") == true }
let separateAll = try searcher.search("quarterly budget report", queryVector: queryVec, kinds: nil, limit: 120)
let separatePDF = try searcher.search("quarterly budget report", queryVector: queryVec, kinds: [.pdf], limit: 120)
let combinedPDF = try searcher.searchWithCounts("quarterly budget report", queryVector: queryVec, kinds: [.pdf], limit: 120)
var expectedCounts: [FileKind: Int] = [:]
for hit in separateAll.prefix(Searcher.strongCount(separateAll)) { expectedCounts[hit.kind, default: 0] += 1 }
let countsOK = (combinedPDF.hits.map(\.path) == separatePDF.map(\.path)) && (combinedPDF.counts == expectedCounts)

var semTimes: [Double] = [], rareTimes: [Double] = [], comTimes: [Double] = [], multiTimes: [Double] = [], winTimes: [Double] = []
var soakStartMB = 0.0
for i in 0..<config.soak {
    if i == 10 { relief(); soakStartMB = physFootprintMB() }
    let t0 = nowNs()
    switch i % 5 {
    case 0:
        _ = try searcher.search("zzzznonexistentword", queryVector: queryVec, limit: 40)
        semTimes.append(ms(from: t0, to: nowNs()))
    case 1:
        _ = try searcher.search("TRX904218", queryVector: queryVec, limit: 40)
        rareTimes.append(ms(from: t0, to: nowNs()))
    case 2:
        _ = try searcher.search("report", queryVector: queryVec, limit: 40)
        comTimes.append(ms(from: t0, to: nowNs()))
    case 3:
        _ = try searcher.search("quarterly budget report", queryVector: queryVec, limit: 40)
        multiTimes.append(ms(from: t0, to: nowNs()))
    default:
        _ = try searcher.searchWithCounts("quarterly budget report", queryVector: queryVec, kinds: [.pdf, .doc], limit: 120)
        winTimes.append(ms(from: t0, to: nowNs()))
    }
}
relief()
let soakEndMB = physFootprintMB()
print(String(format: "[4/6] Soak (%d queries): sem p50 %.1f / p99 %.1f | rare p50 %.1f | common p50 %.1f | multi p50 %.1f | win p50 %.1f ms | mem %.1f -> %.1f MiB (Δ%+.1f)",
             config.soak, Stats(semTimes).p50Ms, Stats(semTimes).p99Ms, Stats(rareTimes).p50Ms,
             Stats(comTimes).p50Ms, Stats(multiTimes).p50Ms, Stats(winTimes).p50Ms,
             soakStartMB, soakEndMB, soakEndMB - soakStartMB))
print("      Consistency: rareFound=\(rareFound) · searchWithCountsOK=\(countsOK) · cancelLatency=\(String(format: "%.3f", cancelMs)) ms")

// 4. Concurrent writer (simulating indexing commits) + active reader.
final class AtomicBox: @unchecked Sendable {
    let lock = NSLock()
    var done = false
    var errors = 0
    var inserted = 0
}
let writerState = AtomicBox()
let writerDone = DispatchSemaphore(value: 0)
let batches = config.writerBatches
let perBatch = config.writerBatchSize
DispatchQueue.global(qos: .utility).async {
    var wRng = RNG(seed: 0xabc123)
    do {
        let wStore = try IndexStore(directory: URL(fileURLWithPath: rootPath))
        for b in 0..<batches {
            try wStore.db.transaction {
                for j in 0..<perBatch {
                    let idx = b * perBatch + j
                    let fid = try wStore.insert(Candidate(path: "/stress/Live/live_\(idx).txt", kind: .doc,
                                                          size: 1024, mtime: 1_736_000_000 + Double(idx),
                                                          inode: UInt64(90_000_000 + idx), device: 1))
                    let vec = makeUnitVector(rng: &wRng)
                    let text = "live indexed document \(idx) quarterly budget report"
                    try wStore.addSegment(file: fid, kind: .chunk, modality: .text, loc: 1,
                                          excerpt: text, text: text, vector: vec)
                    try wStore.finish(fid, state: "done")
                }
            }
            writerState.lock.withLock { writerState.inserted += perBatch }
            Thread.sleep(forTimeInterval: 0.015)
        }
    } catch {
        fputs("writer error: \(error)\n", stderr)
        writerState.lock.withLock { writerState.errors += 1 }
    }
    writerState.lock.withLock { writerState.done = true }
    writerDone.signal()
}

var concSearchTimes: [Double] = []
var reloads = 0
while true {
    let isDone = writerState.lock.withLock { writerState.done }
    let t0 = nowNs()
    _ = try searcher.search("TRX904218", queryVector: queryVec, limit: 40)
    concSearchTimes.append(ms(from: t0, to: nowNs()))
    if concSearchTimes.count % 5 == 0, try searcher.reloadIfChanged() { reloads += 1 }
    if isDone { break }
}
writerDone.wait()
_ = try searcher.reloadIfChanged()
let finalVectors = searcher.vectorCount
let (wErrors, wInserted) = writerState.lock.withLock { (writerState.errors, writerState.inserted) }
print(String(format: "[5/6] Concurrent R/W: writer inserted %d (errors %d) · %d searches (p50 %.1f / p95 %.1f / max %.1f ms) · reloads %d · finalVectors %d",
             wInserted, wErrors, concSearchTimes.count,
             Stats(concSearchTimes).p50Ms, Stats(concSearchTimes).p95Ms, Stats(concSearchTimes).maxMs,
             reloads, finalVectors))

// 5. Full CloudThumbnails.scan() pagination benchmark (metadata-only, no downloads) + PRAGMA quick_check.
let scanStart = nowNs()
var lastID: Int64 = 0, scanRows = 0, scanPages = 0
while true {
    var batchCount = 0
    try store.db.query("""
        SELECT id, path, kind, size, mtime, inode, device, state, detail FROM files WHERE id>? AND +state='done'
        AND +kind IN ('image','screenshot','video','pdf') AND size<=? ORDER BY id LIMIT 256
        """, [.int(lastID), .int(IndexOptions().maxCloudBytes)]) { row in
        lastID = row.int(0)
        batchCount += 1
    }
    if batchCount == 0 { break }
    scanRows += batchCount
    scanPages += 1
}
let scanMs = ms(from: scanStart, to: nowNs())
var quickCheck = "unknown"
try store.db.query("PRAGMA quick_check") { quickCheck = $0.text(0) ?? "unknown" }
print(String(format: "[6/6] Full CloudThumbnails.scan() pagination: %d rows across %d pages in %.1f ms · quick_check: %@",
             scanRows, scanPages, scanMs, quickCheck))

let report = StressReport(
    timestamp: ISO8601DateFormatter().string(from: Date()),
    cpu: cpu, cores: cores, ramGB: ramGB, osVersion: osVersion,
    vectors: config.vectors, files: pop.files, segments: pop.segments, dbMiB: pop.dbMiB, populateSeconds: pop.seconds,
    cycleLoadedMB: loadedMB, cycleReleasedMB: releasedMB, cycleDriftMB: driftMB, cycleLoadMs: Stats(loadTimes),
    soakSemanticMs: Stats(semTimes), soakRareMs: Stats(rareTimes), soakCommonMs: Stats(comTimes),
    soakMultiMs: Stats(multiTimes), soakWindowFilteredMs: Stats(winTimes),
    soakStartMB: soakStartMB, soakEndMB: soakEndMB, soakGrowthMB: soakEndMB - soakStartMB,
    rareHitFound: rareFound, countsConsistencyOK: countsOK, cancelLatencyMs: cancelMs,
    preloadWallMs: preloadWallMs, keywordDuringPreloadMs: kwPreloadStats,
    concurrentWriterErrors: wErrors, concurrentWriterInserted: wInserted,
    concurrentSearchMs: Stats(concSearchTimes), concurrentFinalVectors: finalVectors,
    cloudScanTotalMs: scanMs, cloudScanRows: scanRows, cloudScanPages: scanPages,
    quickCheck: quickCheck
)

if let out = config.jsonOut {
    try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(report).write(to: out)
    print("Wrote JSON report: \(out.path)")
}

guard rareFound, countsOK, wErrors == 0, finalVectors == config.vectors + wInserted,
      releaseReclaimedMB >= 1000.0 || config.vectors < 800_000, quickCheck == "ok" else {
    fputs("STRESS TEST ASSERTION FAILED\n", stderr)
    exit(1)
}
print("ALL 1M-VECTOR STRESS CHECKS PASSED!")
