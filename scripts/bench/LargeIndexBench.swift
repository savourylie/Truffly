import Accelerate
import Darwin
import DigUpKit
import Foundation
import SQLite3

// Isolated, reproducible benchmark harness for Truffly's large-library performance (Phase 3.2.1).
// Never touches ~/Library/Application Support/DigUp or ~/Library/Application Support/Truffly.

struct Config {
    var scales: [Int] = [10_000, 100_000, 500_000, 1_000_000]
    var iters = 15
    var warmup = 3
    var keep = false
    var rootDir: URL?
    var jsonOut: URL?
    var skipMicro = false
}

func parseArgs() -> Config {
    var config = Config()
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--scales" where i + 1 < args.count:
            config.scales = args[i + 1].split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            i += 2
        case "--iters" where i + 1 < args.count:
            config.iters = max(1, Int(args[i + 1]) ?? 15)
            i += 2
        case "--warmup" where i + 1 < args.count:
            config.warmup = max(0, Int(args[i + 1]) ?? 3)
            i += 2
        case "--out" where i + 1 < args.count:
            config.jsonOut = URL(fileURLWithPath: args[i + 1])
            i += 2
        case "--dir" where i + 1 < args.count:
            config.rootDir = URL(fileURLWithPath: args[i + 1])
            i += 2
        case "--keep":
            config.keep = true
            i += 1
        case "--skip-micro":
            config.skipMicro = true
            i += 1
        default:
            fputs("Unknown argument: \(args[i])\n", stderr)
            exit(2)
        }
    }
    return config
}

// MARK: - Timing & Memory Helpers

func nowNs() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}

func ms(from start: UInt64, to end: UInt64) -> Double {
    Double(end - start) / 1_000_000.0
}

struct Stats: Codable {
    let minMs: Double
    let p50Ms: Double
    let p95Ms: Double
    let maxMs: Double
    let meanMs: Double
    let samples: Int

    init(_ values: [Double]) {
        let sorted = values.sorted()
        let n = sorted.count
        samples = n
        guard n > 0 else {
            minMs = 0; p50Ms = 0; p95Ms = 0; maxMs = 0; meanMs = 0
            return
        }
        minMs = sorted[0]
        maxMs = sorted[n - 1]
        meanMs = sorted.reduce(0, +) / Double(n)
        func pct(_ p: Double) -> Double {
            let idx = min(n - 1, max(0, Int((Double(n - 1) * p).rounded())))
            return sorted[idx]
        }
        p50Ms = pct(0.50)
        p95Ms = pct(0.95)
    }
}

func measure(warmup: Int, iters: Int, _ body: () throws -> Void) rethrows -> Stats {
    for _ in 0..<warmup { try body() }
    var times: [Double] = []
    times.reserveCapacity(iters)
    for _ in 0..<iters {
        let s = nowNs()
        try body()
        times.append(ms(from: s, to: nowNs()))
    }
    return Stats(times)
}

func physFootprintBytes() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

func residentBytes() -> UInt64 {
    var info = mach_task_basic_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.resident_size : 0
}

func mb(_ bytes: UInt64) -> Double {
    Double(bytes) / (1024.0 * 1024.0)
}

func mb(_ bytes: Int64) -> Double {
    Double(bytes) / (1024.0 * 1024.0)
}

func relief() {
    malloc_zone_pressure_relief(nil, 0)
}

// MARK: - Deterministic Synthetic Data

struct RNG {
    var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        var x = state
        x &+= 0x9e3779b97f4a7c15
        x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
        state = x
        return x ^ (x >> 31)
    }
    mutating func nextFloatSigned() -> Float {
        let bits = UInt32(truncatingIfNeeded: next() >> 40)
        return Float(bits) / Float(1 << 23) - 1.0
    }
}

let dim = 768
let vecBytes = dim * MemoryLayout<Float16>.stride

func makeUnitFloatVector(rng: inout RNG) -> [Float] {
    var v = [Float](repeating: 0, count: dim)
    var sumSq: Double = 0
    for j in 0..<dim {
        let x = rng.nextFloatSigned()
        v[j] = x
        sumSq += Double(x) * Double(x)
    }
    let inv = Float(1.0 / max(sumSq.squareRoot(), 1e-12))
    for j in 0..<dim { v[j] *= inv }
    return v
}

/// Generates a pool of distinct normalized Float16 vectors and builds rows by combining two basis vectors + jitter
/// or direct normalization so every vector is a valid, distinct unit Float16 vector at high generation speed.
final class VectorBank {
    private let basisCount = 128
    private var basis: [[Float]]
    private var rng = RNG(seed: 0x54727566666c79) // "Truffly"

    init() {
        var r = RNG(seed: 0x1234_5678_9abc_def0)
        basis = (0..<128).map { _ in makeUnitFloatVector(rng: &r) }
    }

    /// Writes a normalized Float16 vector into `out` (length `dim`).
    /// When `plantSignal` is true, mixes strongly toward `query` so hybrid search triggers real semantic hits.
    func fill(into out: UnsafeMutablePointer<Float16>, query: [Float]?, weight: Float) {
        let a = basis[Int(rng.next() % UInt64(basisCount))]
        let b = basis[Int(rng.next() % UInt64(basisCount))]
        let alpha = 0.3 + 0.4 * ((rng.nextFloatSigned() + 1) * 0.5)
        let beta = 1.0 - alpha
        var sumSq: Float = 0
        var tmp = [Float](repeating: 0, count: dim)
        if let q = query {
            let rem = 1.0 - weight
            for j in 0..<dim {
                let x = weight * q[j] + rem * (alpha * a[j] + beta * b[j])
                tmp[j] = x
                sumSq += x * x
            }
        } else {
            for j in 0..<dim {
                let x = alpha * a[j] + beta * b[j]
                tmp[j] = x
                sumSq += x * x
            }
        }
        let inv = 1.0 / max(sumSq.squareRoot(), 1e-12)
        for j in 0..<dim {
            out[j] = Float16(tmp[j] * inv)
        }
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

let zhWords = [
    "季度", "報表", "預算", "發票", "會議", "記錄", "專案", "設計",
    "客戶", "合約", "旅行", "收據", "架構", "效能", "搜尋", "雲端",
]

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
    if let idToken {
        out.append(" ")
        out.append(idToken)
    }
    return out
}

func populateSyntheticIndex(directory: URL, vectors: Int, queryVec: [Float]) throws -> (files: Int, segments: Int, populateMs: Double, dbBytes: Int64) {
    let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let start = nowNs()
    // Create schema via IndexStore so schema matches production exactly (version 5), then close it before bulk loading
    // so WAL checkpointing can truncate cleanly.
    let dbPath: String
    do {
        let store = try IndexStore(directory: directory)
        try store.setMeta("vector_source", "synthetic-bench")
        try store.setMeta("fingerprint", "synthetic-bench | bench")
        dbPath = store.file.path
    }

    var db: OpaquePointer?
    guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
        fatalError("Failed to open synthetic db for bulk load")
    }
    defer { sqlite3_close(db) }

    func exec(_ sql: String) {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            fatalError("SQLite error: \(msg) in \(sql)")
        }
    }

    // Fast bulk-load pragmas (only for synthetic fixture generation; search runs with production IndexStore pragmas).
    exec("PRAGMA synchronous = OFF; PRAGMA journal_mode = WAL; PRAGMA cache_size = -131072;")

    func prepare(_ sql: String) -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            fatalError("Prepare failed: \(String(cString: sqlite3_errmsg(db)))")
        }
        return stmt
    }

    let insFile = prepare("INSERT INTO files(id, path, kind, size, mtime, inode, device, state, info, indexed_at) VALUES(?,?,?,?,?,?,?,'done',?,?)")
    let insSeg = prepare("INSERT INTO segments(id, file, kind, modality, loc, loc_end, excerpt, vec) VALUES(?,?,?,?,?,?,?,?)")
    let insFts = prepare("INSERT INTO fts(rowid, name, body, original) VALUES(?,?,?,NULL)")
    defer {
        sqlite3_finalize(insFile)
        sqlite3_finalize(insSeg)
        sqlite3_finalize(insFts)
    }

    let bank = VectorBank()
    var rng = RNG(seed: UInt64(vectors) ^ 0xdead_beef_cafe_babe)
    let halfBuf = UnsafeMutablePointer<Float16>.allocate(capacity: dim)
    defer { halfBuf.deallocate() }

    // Realistic distribution per 20-vector cycle:
    // - 4 screenshots (1 image vec + 1 name + 1 ocr FTS row)
    // - 4 photos (1 image vec + 1 name)
    // - 7 PDF pages (grouped ~7 pages/file, ~1 in 6 PDFs is "long" with 120 pages so rowSetsScale triggers)
    // - 3 doc chunks (grouped ~3 chunks/file)
    // - 1 video frame (image modality)
    // - 1 audio segment (audio modality)
    var nextFileID: Int64 = 1
    var nextSegID: Int64 = 1
    var vecDone = 0
    var currentPDFFileID: Int64 = 0
    var currentPDFPagesLeft = 0
    var currentPDFPageNum = 0
    var currentDocFileID: Int64 = 0
    var currentDocChunksLeft = 0
    var currentDocChunkNum = 0

    let batchSize = 20_000
    var inTxn = false
    func beginTxn() { if !inTxn { exec("BEGIN TRANSACTION"); inTxn = true } }
    func commitTxn() { if inTxn { exec("COMMIT"); inTxn = false } }

    func insertFile(path: String, kind: String, size: Int64, info: String?, nameText: String, folderText: String) -> Int64 {
        let fid = nextFileID
        nextFileID += 1
        sqlite3_reset(insFile)
        sqlite3_bind_int64(insFile, 1, fid)
        sqlite3_bind_text(insFile, 2, path, -1, transientDestructor)
        sqlite3_bind_text(insFile, 3, kind, -1, transientDestructor)
        sqlite3_bind_int64(insFile, 4, size)
        sqlite3_bind_double(insFile, 5, 1_735_000_000.0 - Double(fid % 10_000_000))
        sqlite3_bind_int64(insFile, 6, fid + 1000)
        sqlite3_bind_int64(insFile, 7, 1)
        if let info { sqlite3_bind_text(insFile, 8, info, -1, transientDestructor) } else { sqlite3_bind_null(insFile, 8) }
        sqlite3_bind_double(insFile, 9, 1_735_100_000.0)
        guard sqlite3_step(insFile) == SQLITE_DONE else { fatalError("insFile failed") }

        let sid = nextSegID
        nextSegID += 1
        sqlite3_reset(insSeg)
        sqlite3_bind_int64(insSeg, 1, sid)
        sqlite3_bind_int64(insSeg, 2, fid)
        sqlite3_bind_text(insSeg, 3, "name", -1, transientDestructor)
        sqlite3_bind_text(insSeg, 4, "none", -1, transientDestructor)
        sqlite3_bind_null(insSeg, 5)
        sqlite3_bind_null(insSeg, 6)
        sqlite3_bind_null(insSeg, 7)
        sqlite3_bind_null(insSeg, 8)
        guard sqlite3_step(insSeg) == SQLITE_DONE else { fatalError("insSeg(name) failed") }

        sqlite3_reset(insFts)
        sqlite3_bind_int64(insFts, 1, sid)
        sqlite3_bind_text(insFts, 2, nameText, -1, transientDestructor)
        sqlite3_bind_text(insFts, 3, folderText, -1, transientDestructor)
        guard sqlite3_step(insFts) == SQLITE_DONE else { fatalError("insFts(name) failed") }
        return fid
    }

    func insertVecSeg(file: Int64, kind: String, modality: String, loc: Double?, locEnd: Double?, excerpt: String?, ftsBody: String?, plantedWeight: Float?) {
        let sid = nextSegID
        nextSegID += 1
        if let w = plantedWeight {
            bank.fill(into: halfBuf, query: queryVec, weight: w)
        } else {
            bank.fill(into: halfBuf, query: nil, weight: 0)
        }
        sqlite3_reset(insSeg)
        sqlite3_bind_int64(insSeg, 1, sid)
        sqlite3_bind_int64(insSeg, 2, file)
        sqlite3_bind_text(insSeg, 3, kind, -1, transientDestructor)
        sqlite3_bind_text(insSeg, 4, modality, -1, transientDestructor)
        if let loc { sqlite3_bind_double(insSeg, 5, loc) } else { sqlite3_bind_null(insSeg, 5) }
        if let locEnd { sqlite3_bind_double(insSeg, 6, locEnd) } else { sqlite3_bind_null(insSeg, 6) }
        if let excerpt { sqlite3_bind_text(insSeg, 7, excerpt, -1, transientDestructor) } else { sqlite3_bind_null(insSeg, 7) }
        sqlite3_bind_blob(insSeg, 8, halfBuf, Int32(vecBytes), transientDestructor)
        guard sqlite3_step(insSeg) == SQLITE_DONE else { fatalError("insSeg(vec) failed") }

        if let body = ftsBody {
            sqlite3_reset(insFts)
            sqlite3_bind_int64(insFts, 1, sid)
            sqlite3_bind_text(insFts, 2, "", -1, transientDestructor)
            sqlite3_bind_text(insFts, 3, body, -1, transientDestructor)
            guard sqlite3_step(insFts) == SQLITE_DONE else { fatalError("insFts(body) failed") }
        }
    }

    let plantedPositions: Set<Int> = Set((0..<25).map { (vectors / 26) * ($0 + 1) })
    let rareIDPos = vectors / 2

    beginTxn()
    while vecDone < vectors {
        if vecDone > 0 && vecDone % batchSize == 0 {
            commitTxn()
            beginTxn()
        }
        let slot = vecDone % 20
        let planted: Float? = plantedPositions.contains(vecDone) ? (0.72 + Float(vecDone % 5) * 0.05) : nil
        let rareTok = (vecDone == rareIDPos) ? "TRX904218" : nil
        let includeZh = (vecDone % 10 == 0)

        if slot < 4 {
            let name = "Screenshot_\(vecDone).png"
            let fid = insertFile(path: "/synth/Screenshots/\(name)", kind: "screenshot", size: 420_000,
                                 info: "{\"width\":\"1440\",\"height\":\"900\"}", nameText: name, folderText: "synth Screenshots")
            insertVecSeg(file: fid, kind: "image", modality: "image", loc: nil, locEnd: nil, excerpt: nil, ftsBody: nil, plantedWeight: planted)
            // OCR row (no vector, text only — matches schema v3+)
            let ocrSid = nextSegID; nextSegID += 1
            let ocrText = makeParagraph(rng: &rng, words: 35, idToken: rareTok, includeZh: includeZh)
            sqlite3_reset(insSeg)
            sqlite3_bind_int64(insSeg, 1, ocrSid)
            sqlite3_bind_int64(insSeg, 2, fid)
            sqlite3_bind_text(insSeg, 3, "ocr", -1, transientDestructor)
            sqlite3_bind_text(insSeg, 4, "none", -1, transientDestructor)
            sqlite3_bind_null(insSeg, 5); sqlite3_bind_null(insSeg, 6)
            sqlite3_bind_text(insSeg, 7, String(ocrText.prefix(160)), -1, transientDestructor)
            sqlite3_bind_null(insSeg, 8)
            guard sqlite3_step(insSeg) == SQLITE_DONE else { fatalError("insSeg(ocr) failed") }
            sqlite3_reset(insFts)
            sqlite3_bind_int64(insFts, 1, ocrSid)
            sqlite3_bind_text(insFts, 2, "", -1, transientDestructor)
            sqlite3_bind_text(insFts, 3, ocrText, -1, transientDestructor)
            guard sqlite3_step(insFts) == SQLITE_DONE else { fatalError("insFts(ocr) failed") }
        } else if slot < 8 {
            let name = "IMG_\(vecDone).heic"
            let fid = insertFile(path: "/synth/Photos/\(name)", kind: "image", size: 2_800_000,
                                 info: "{\"width\":\"4032\",\"height\":\"3024\"}", nameText: name, folderText: "synth Photos")
            insertVecSeg(file: fid, kind: "image", modality: "image", loc: nil, locEnd: nil, excerpt: nil, ftsBody: nil, plantedWeight: planted)
        } else if slot < 15 {
            if currentPDFPagesLeft == 0 {
                let isLong = (nextFileID % 6 == 0)
                let pages = isLong ? 60 : 7
                currentPDFPagesLeft = pages
                currentPDFPageNum = 1
                let name = isLong ? "Manual_\(nextFileID).pdf" : "Report_\(nextFileID).pdf"
                currentPDFFileID = insertFile(path: "/synth/Documents/\(name)", kind: "pdf", size: Int64(pages * 85_000),
                                              info: "{\"pages\":\"\(pages)\"}", nameText: name, folderText: "synth Documents")
            }
            let body = makeParagraph(rng: &rng, words: 75, idToken: rareTok, includeZh: includeZh)
            insertVecSeg(file: currentPDFFileID, kind: "page", modality: "text", loc: Double(currentPDFPageNum), locEnd: nil,
                         excerpt: String(body.prefix(160)), ftsBody: body, plantedWeight: planted)
            currentPDFPageNum += 1
            currentPDFPagesLeft -= 1
        } else if slot < 18 {
            if currentDocChunksLeft == 0 {
                currentDocChunksLeft = 5
                currentDocChunkNum = 1
                let name = "Notes_\(nextFileID).md"
                currentDocFileID = insertFile(path: "/synth/Notes/\(name)", kind: "doc", size: 24_000,
                                              info: "{\"chunks\":\"5\"}", nameText: name, folderText: "synth Notes")
            }
            let body = makeParagraph(rng: &rng, words: 75, idToken: rareTok, includeZh: includeZh)
            insertVecSeg(file: currentDocFileID, kind: "chunk", modality: "text", loc: Double(currentDocChunkNum), locEnd: nil,
                         excerpt: String(body.prefix(160)), ftsBody: body, plantedWeight: planted)
            currentDocChunkNum += 1
            currentDocChunksLeft -= 1
        } else if slot == 18 {
            let name = "Clip_\(vecDone).mp4"
            let fid = insertFile(path: "/synth/Videos/\(name)", kind: "video", size: 42_000_000,
                                 info: "{\"duration\":\"18.0\"}", nameText: name, folderText: "synth Videos")
            insertVecSeg(file: fid, kind: "frame", modality: "image", loc: 3.0, locEnd: 6.0, excerpt: nil, ftsBody: nil, plantedWeight: planted)
        } else {
            let name = "Memo_\(vecDone).m4a"
            let fid = insertFile(path: "/synth/Audio/\(name)", kind: "audio", size: 1_200_000,
                                 info: "{\"duration\":\"60.0\"}", nameText: name, folderText: "synth Audio")
            insertVecSeg(file: fid, kind: "audio", modality: "audio", loc: 0.0, locEnd: 30.0, excerpt: nil, ftsBody: nil, plantedWeight: planted)
        }
        vecDone += 1
    }
    commitTxn()

    exec("PRAGMA wal_checkpoint(TRUNCATE);")
    exec("PRAGMA optimize;")
    let dbBytes = IndexStore.size(of: URL(fileURLWithPath: dbPath))
    let populateMs = ms(from: start, to: nowNs())
    return (Int(nextFileID - 1), Int(nextSegID - 1), populateMs, dbBytes)
}

// MARK: - Micro-benchmarks (isolated copies of hot paths)

struct MicroResult: Codable {
    let rows: Int
    let convertOnlyMs: Double
    let mmulOnlyMs: Double
    let scoreSingleBlock1024Ms: Double
    let bandwidthGBs: Double
    let scoreBlock256Ms: Double
    let scoreBlock512Ms: Double
    let scoreBlock4096Ms: Double
    let scoreParallel4Ms: Double
    let scoreParallel8Ms: Double
    let scoreParallel12Ms: Double
    let meaningCurrentMs: Double
    let meaningSinglePassNoAllocMs: Double
    let bestDictAllRowsMs: Double
    let bestTopOnlyMs: Double
}

func runVectorMicro(rows: Int, iters: Int) -> MicroResult {
    let halfBytes = rows * dim * MemoryLayout<Float16>.stride
    let maxBlock = 4096
    let blockBytes = maxBlock * dim * MemoryLayout<Float>.stride
    let raw = mmap(nil, halfBytes + blockBytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)!
    precondition(raw != MAP_FAILED)
    defer { munmap(raw, halfBytes + blockBytes) }

    let halves = raw.bindMemory(to: Float16.self, capacity: rows * dim)
    let block = (raw + halfBytes).bindMemory(to: Float.self, capacity: maxBlock * dim)

    // Initialize matrix with deterministic normal Float16 values (touch all pages once so we measure compute/BW, not zero-fill faults).
    var rng = RNG(seed: 0xcafe)
    let pattern = (0..<dim).map { _ in Float16(rng.nextFloatSigned() * 0.05) }
    for r in 0..<rows {
        pattern.withUnsafeBufferPointer { buf in
            (halves + r * dim).update(from: buf.baseAddress!, count: dim)
        }
    }
    let query = makeUnitFloatVector(rng: &rng)
    var scores = [Float](repeating: 0, count: rows)
    var rowFile = [Int64](repeating: 0, count: rows)
    var rowModality = [Int](repeating: 0, count: rows) // 0=text, 1=image, 2=audio
    for r in 0..<rows {
        rowFile[r] = Int64(r / 2)
        rowModality[r] = r % 20 < 8 || r % 20 == 18 ? 1 : (r % 20 == 19 ? 2 : 0)
    }

    func convertAndMmul(blockRows: Int, doConvert: Bool, doMmul: Bool) -> Double {
        let s = measure(warmup: 2, iters: iters) {
            query.withUnsafeBufferPointer { q in
                scores.withUnsafeMutableBufferPointer { sc in
                    var r = 0
                    while r < rows {
                        let count = min(blockRows, rows - r)
                        if doConvert {
                            var from = vImage_Buffer(data: UnsafeMutableRawPointer(halves + r * dim), height: 1,
                                                     width: vImagePixelCount(count * dim), rowBytes: count * dim * 2)
                            var to = vImage_Buffer(data: block, height: 1,
                                                   width: vImagePixelCount(count * dim), rowBytes: count * dim * 4)
                            vImageConvert_Planar16FtoPlanarF(&from, &to, vImage_Flags(kvImageNoFlags))
                        }
                        if doMmul {
                            vDSP_mmul(block, 1, q.baseAddress!, 1, sc.baseAddress! + r, 1,
                                      vDSP_Length(count), 1, vDSP_Length(dim))
                        }
                        r += count
                    }
                }
            }
        }
        return s.p50Ms
    }

    func parallelScore(threads: Int, blockRows: Int = 1024) -> Double {
        let threadBlocks = UnsafeMutablePointer<Float>.allocate(capacity: threads * blockRows * dim)
        defer { threadBlocks.deallocate() }
        let chunk = (rows + threads - 1) / threads
        let halvesAddr = UInt(bitPattern: halves)
        let blocksAddr = UInt(bitPattern: threadBlocks)
        let s = measure(warmup: 2, iters: iters) {
            query.withUnsafeBufferPointer { q in
                let qAddr = UInt(bitPattern: q.baseAddress!)
                scores.withUnsafeMutableBufferPointer { sc in
                    let scAddr = UInt(bitPattern: sc.baseAddress!)
                    DispatchQueue.concurrentPerform(iterations: threads) { t in
                        let start = t * chunk
                        let end = min(rows, start + chunk)
                        guard start < end else { return }
                        let baseHalves = UnsafeMutablePointer<Float16>(bitPattern: halvesAddr)!
                        let localBlock = UnsafeMutablePointer<Float>(bitPattern: blocksAddr)! + t * blockRows * dim
                        let qPtr = UnsafePointer<Float>(bitPattern: qAddr)!
                        let scPtr = UnsafeMutablePointer<Float>(bitPattern: scAddr)!
                        var r = start
                        while r < end {
                            let count = min(blockRows, end - r)
                            var from = vImage_Buffer(data: UnsafeMutableRawPointer(baseHalves + r * dim), height: 1,
                                                     width: vImagePixelCount(count * dim), rowBytes: count * dim * 2)
                            var to = vImage_Buffer(data: localBlock, height: 1,
                                                   width: vImagePixelCount(count * dim), rowBytes: count * dim * 4)
                            vImageConvert_Planar16FtoPlanarF(&from, &to, vImage_Flags(kvImageNoFlags))
                            vDSP_mmul(localBlock, 1, qPtr, 1, scPtr + r, 1,
                                      vDSP_Length(count), 1, vDSP_Length(dim))
                            r += count
                        }
                    }
                }
            }
        }
        return s.p50Ms
    }

    let convertMs = convertAndMmul(blockRows: 1024, doConvert: true, doMmul: false)
    let mmulMs = convertAndMmul(blockRows: 1024, doConvert: false, doMmul: true)
    let b256 = convertAndMmul(blockRows: 256, doConvert: true, doMmul: true)
    let b512 = convertAndMmul(blockRows: 512, doConvert: true, doMmul: true)
    let b1024 = convertAndMmul(blockRows: 1024, doConvert: true, doMmul: true)
    let b4096 = convertAndMmul(blockRows: 4096, doConvert: true, doMmul: true)
    let p4 = parallelScore(threads: 4)
    let p8 = parallelScore(threads: 8)
    let p12 = parallelScore(threads: 12)
    let bw = (Double(halfBytes) / (1e9)) / (b1024 / 1000.0)

    // Fill scores with realistic spread
    for r in 0..<rows { scores[r] = Float(Double(r % 1000) / 10000.0) }

    // Current Searcher.meaning() pattern: allocates two [Double] arrays of length `rows`.
    var sink = 0.0
    let meaningCur = measure(warmup: 2, iters: iters) {
        var sum = [Double](repeating: 0, count: 3)
        var cnt = [Int](repeating: 0, count: 3)
        for r in 0..<rows { sum[rowModality[r]] += Double(scores[r]); cnt[rowModality[r]] += 1 }
        let all = (sum[0] + sum[1] + sum[2]) / Double(rows)
        let means = (0..<3).map { cnt[$0] >= 20 ? sum[$0] / Double(cnt[$0]) : all }
        let centered = zip(scores, rowModality).map { Double($0) - means[$1] }
        let mean = centered.reduce(0, +) / Double(rows)
        var sq = 0.0
        for c in centered { sq += (c - mean) * (c - mean) }
        let dev = max((sq / Double(rows)).squareRoot(), 0.02)
        let z = centered.map { ($0 - mean) / dev }
        sink += z[rows / 2]
    }.p50Ms

    // Single-pass stats + zero-allocation threshold scan (for comparison in Phase 3.2.3).
    let meaningFast = measure(warmup: 2, iters: iters) {
        var sum = (0.0, 0.0, 0.0)
        var sumSq = (0.0, 0.0, 0.0)
        var cnt = (0, 0, 0)
        scores.withUnsafeBufferPointer { sc in
            rowModality.withUnsafeBufferPointer { md in
                for r in 0..<rows {
                    let v = Double(sc[r])
                    switch md[r] {
                    case 0: sum.0 += v; sumSq.0 += v * v; cnt.0 += 1
                    case 1: sum.1 += v; sumSq.1 += v * v; cnt.1 += 1
                    default: sum.2 += v; sumSq.2 += v * v; cnt.2 += 1
                    }
                }
            }
        }
        let all = (sum.0 + sum.1 + sum.2) / Double(rows)
        let m0 = cnt.0 >= 20 ? sum.0 / Double(cnt.0) : all
        let m1 = cnt.1 >= 20 ? sum.1 / Double(cnt.1) : all
        let m2 = cnt.2 >= 20 ? sum.2 / Double(cnt.2) : all
        let centeredSum = (sum.0 - Double(cnt.0) * m0) + (sum.1 - Double(cnt.1) * m1) + (sum.2 - Double(cnt.2) * m2)
        let mean = centeredSum / Double(rows)
        let varSum = (sumSq.0 - 2 * m0 * sum.0 + Double(cnt.0) * m0 * m0)
            + (sumSq.1 - 2 * m1 * sum.1 + Double(cnt.1) * m1 * m1)
            + (sumSq.2 - 2 * m2 * sum.2 + Double(cnt.2) * m2 * m2)
        let dev = max((max(0, varSum / Double(rows) - mean * mean)).squareRoot(), 0.02)
        let t0 = Float(m0 + mean + 2.0 * dev)
        let t1 = Float(m1 + mean + 2.0 * dev)
        let t2 = Float(m2 + mean + 2.0 * dev)
        var hits = 0
        scores.withUnsafeBufferPointer { sc in
            rowModality.withUnsafeBufferPointer { md in
                for r in 0..<rows {
                    let t = md[r] == 0 ? t0 : (md[r] == 1 ? t1 : t2)
                    if sc[r] >= t { hits += 1 }
                }
            }
        }
        sink += Double(hits)
    }.p50Ms

    // Compare best-per-file Dictionary insertion over ALL rows vs only rows >= zGate (2.0).
    let bestAll = measure(warmup: 1, iters: max(3, iters / 2)) {
        var best: [Int64: (z: Double, row: Int)] = [:]
        for r in 0..<rows {
            let z = Double(scores[r])
            let f = rowFile[r]
            if z > (best[f]?.z ?? -.infinity) { best[f] = (z, r) }
        }
        sink += best[0]?.z ?? 0
    }.p50Ms

    // Simulate ~1% passing zGate = 2.0 (in reality usually < 0.1% pass).
    let bestTop = measure(warmup: 1, iters: max(3, iters / 2)) {
        var best: [Int64: (z: Double, row: Int)] = [:]
        let thresh: Float = 0.099
        scores.withUnsafeBufferPointer { sc in
            rowFile.withUnsafeBufferPointer { rf in
                for r in 0..<rows where sc[r] >= thresh {
                    let f = rf[r]
                    let z = Double(sc[r])
                    if z > (best[f]?.z ?? -.infinity) { best[f] = (z, r) }
                }
            }
        }
        sink += best.values.first?.z ?? 0
    }.p50Ms

    if sink == 123456789.123 { print(sink) }

    return MicroResult(rows: rows, convertOnlyMs: convertMs, mmulOnlyMs: mmulMs,
                       scoreSingleBlock1024Ms: b1024, bandwidthGBs: bw,
                       scoreBlock256Ms: b256, scoreBlock512Ms: b512, scoreBlock4096Ms: b4096,
                       scoreParallel4Ms: p4, scoreParallel8Ms: p8, scoreParallel12Ms: p12,
                       meaningCurrentMs: meaningCur, meaningSinglePassNoAllocMs: meaningFast,
                       bestDictAllRowsMs: bestAll, bestTopOnlyMs: bestTop)
}

// MARK: - SQLite / FTS5 Diagnostics

struct FTSDiag: Codable {
    let queryPlanReload: [String]
    let queryPlanCountVec: [String]
    let queryPlanFTS: [String]
    let queryPlanCloudScan: [String]
    let ftsLimit1000WithSnippetMs: Double
    let ftsLimit1000NoSnippetMs: Double
    let ftsDefaultMmap1GBMs: Double
    let ftsLargerMmap4GBMs: Double
    let reloadSelectCountOnlyMs: Double
    let reloadSelectFilesOnlyMs: Double
}

func explain(_ db: OpaquePointer, _ sql: String) -> [String] {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, "EXPLAIN QUERY PLAN " + sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
        return ["ERR: \(String(cString: sqlite3_errmsg(db)))"]
    }
    defer { sqlite3_finalize(stmt) }
    var lines: [String] = []
    while sqlite3_step(stmt) == SQLITE_ROW {
        if let txt = sqlite3_column_text(stmt, 3) {
            lines.append(String(cString: txt))
        }
    }
    return lines
}

func runFTSDiag(dbPath: String, iters: Int) -> FTSDiag {
    func openWith(mmapSize: Int64) -> OpaquePointer {
        var db: OpaquePointer?
        precondition(sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        sqlite3_exec(db, "PRAGMA mmap_size = \(mmapSize);", nil, nil, nil)
        return db!
    }

    let db1 = openWith(mmapSize: 1_073_741_824)
    defer { sqlite3_close(db1) }

    let qpReload = explain(db1, "SELECT s.id, s.file, s.modality, s.vec, s.kind, s.loc, f.kind, CAST(json_extract(f.info, '$.pages') AS INTEGER) FROM segments s JOIN files f ON f.id = s.file WHERE s.vec IS NOT NULL ORDER BY s.id")
    let qpCount = explain(db1, "SELECT COUNT(*) FROM segments WHERE vec IS NOT NULL")
    let qpFTS = explain(db1, "SELECT s.file, s.id, snippet(fts, 1, '«', '»', '…', 12), fts.original FROM fts JOIN segments s ON s.id = fts.rowid WHERE fts MATCH '\"report\"' ORDER BY bm25(fts, 3.0, 1.0) LIMIT 1000")
    let qpCloud = explain(db1, "SELECT id, path, kind, size, mtime, inode, device, state, detail FROM files WHERE id>0 AND +state='done' AND +kind IN ('image','screenshot','video','pdf') AND size<=2147483648 ORDER BY id LIMIT 256")

    func benchQuery(_ db: OpaquePointer, _ sql: String, consumeText: Bool = false) -> Double {
        return measure(warmup: 2, iters: iters) {
            var stmt: OpaquePointer?
            precondition(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
            while sqlite3_step(stmt) == SQLITE_ROW {
                if consumeText { _ = sqlite3_column_text(stmt, 2) }
            }
            sqlite3_finalize(stmt)
        }.p50Ms
    }

    let sqlSnippet = "SELECT s.file, s.id, snippet(fts, 1, '«', '»', '…', 12), fts.original FROM fts JOIN segments s ON s.id = fts.rowid WHERE fts MATCH '\"report\" OR \"budget\"' ORDER BY bm25(fts, 3.0, 1.0) LIMIT 1000"
    let sqlNoSnippet = "SELECT s.file, s.id FROM fts JOIN segments s ON s.id = fts.rowid WHERE fts MATCH '\"report\" OR \"budget\"' ORDER BY bm25(fts, 3.0, 1.0) LIMIT 1000"
    let withSnip = benchQuery(db1, sqlSnippet, consumeText: true)
    let noSnip = benchQuery(db1, sqlNoSnippet)
    let mmap1 = benchQuery(db1, sqlSnippet, consumeText: true)

    let db4 = openWith(mmapSize: 4_294_967_296)
    defer { sqlite3_close(db4) }
    let mmap4 = benchQuery(db4, sqlSnippet, consumeText: true)

    let countOnly = benchQuery(db1, "SELECT COUNT(*) FROM segments WHERE vec IS NOT NULL")
    let filesOnly = benchQuery(db1, "SELECT id, kind FROM files")

    return FTSDiag(queryPlanReload: qpReload, queryPlanCountVec: qpCount, queryPlanFTS: qpFTS, queryPlanCloudScan: qpCloud,
                   ftsLimit1000WithSnippetMs: withSnip, ftsLimit1000NoSnippetMs: noSnip,
                   ftsDefaultMmap1GBMs: mmap1, ftsLargerMmap4GBMs: mmap4,
                   reloadSelectCountOnlyMs: countOnly, reloadSelectFilesOnlyMs: filesOnly)
}

// MARK: - Scale Benchmark Record

struct ScaleResult: Codable {
    let targetVectors: Int
    let files: Int
    let segments: Int
    let dbBytes: Int64
    let exceeds1GiBMmap: Bool
    let populateMs: Double
    let footprintBaselineMB: Double
    let footprintKeywordIdleMB: Double
    let footprintVectorsLoadedMB: Double
    let rssVectorsLoadedMB: Double
    let footprintAfterReleaseMB: Double
    let footprintAfterSearcherDropMB: Double
    let reloadMs: Stats
    let kwRareIDMs: Stats
    let kwCommonMs: Stats
    let kwMultiWordMs: Stats
    let kwPrefixMs: Stats
    let kwChineseMs: Stats
    let hybridCommonLimit40Ms: Stats
    let hybridCommonLimit120Ms: Stats
    let hybridRareIDMs: Stats
    let hybridFilteredPdfDocMs: Stats
    let windowFilteredDoubleScanMs: Stats
    let semanticOnlyNoFTSMs: Stats
    let hybridCommonHitCount: Int
    let ftsDiag: FTSDiag
    let micro: MicroResult?
}

struct Report: Codable {
    let timestamp: String
    let cpu: String
    let cores: Int
    let ramGB: Double
    let osVersion: String
    let results: [ScaleResult]
}

func sysctlString(_ name: String) -> String {
    var size = 0
    sysctlbyname(name, nil, &size, nil, 0)
    guard size > 0 else { return "unknown" }
    var buf = [UInt8](repeating: 0, count: size)
    sysctlbyname(name, &buf, &size, nil, 0)
    if let nul = buf.firstIndex(of: 0) { return String(decoding: buf[..<nul], as: UTF8.self) }
    return String(decoding: buf, as: UTF8.self)
}

// MARK: - Main

func runScale(_ vectors: Int, root: URL, config: Config, queryVec: [Float]) throws -> ScaleResult {
    let dir = root.appendingPathComponent("idx-\(vectors)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer {
        if !config.keep { try? FileManager.default.removeItem(at: dir) }
    }

    print("=== Scale: \(vectors.formatted()) vectors ===")
    let pop = try populateSyntheticIndex(directory: dir, vectors: vectors, queryVec: queryVec)
    print(String(format: "  Populated: %d files, %d segments, DB %.1f MiB (%.1f s)%@",
                 pop.files, pop.segments, mb(pop.dbBytes), pop.populateMs / 1000.0,
                 pop.dbBytes > 1_073_741_824 ? "  [EXCEEDS 1 GiB PRAGMA mmap_size!]" : ""))

    relief()
    let fpBaseline = physFootprintBytes()

    var fpKeywordIdle: UInt64 = 0
    var fpLoaded: UInt64 = 0
    var rssLoaded: UInt64 = 0
    var fpAfterRelease: UInt64 = 0
    var reloadStats = Stats([])
    var kwRare = Stats([]), kwCommon = Stats([]), kwMulti = Stats([]), kwPrefix = Stats([]), kwZh = Stats([])
    var hyb40 = Stats([]), hyb120 = Stats([]), hybRare = Stats([]), hybFilter = Stats([]), hybDouble = Stats([]), semOnly = Stats([])
    var hybCount = 0

    let scaledIters = vectors >= 1_000_000 ? min(config.iters, 10) : config.iters

    try autoreleasepool {
        let store = try IndexStore(directory: dir)
        let searcher = try Searcher(store: store, loadVectors: false)
        relief()
        fpKeywordIdle = physFootprintBytes()

        // Reload benchmark (cold first, then warm repeats).
        let firstReloadStart = nowNs()
        try searcher.reload()
        let firstReloadMs = ms(from: firstReloadStart, to: nowNs())
        relief()
        fpLoaded = physFootprintBytes()
        rssLoaded = residentBytes()

        let reloadRepeats = vectors >= 500_000 ? 3 : 5
        var reloadTimes = [firstReloadMs]
        for _ in 1..<reloadRepeats {
            let s = nowNs()
            try searcher.reload()
            reloadTimes.append(ms(from: s, to: nowNs()))
        }
        reloadStats = Stats(reloadTimes)

        // Keyword-only searches (what runs on every keystroke).
        kwRare = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("TRX904218", queryVector: nil, limit: 40, prefixLast: true)
        }
        kwCommon = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("report", queryVector: nil, limit: 40, prefixLast: true)
        }
        kwMulti = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("quarterly budget report", queryVector: nil, limit: 40, prefixLast: true)
        }
        kwPrefix = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("quart", queryVector: nil, limit: 40, prefixLast: true)
        }
        kwZh = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("報表", queryVector: nil, limit: 40, prefixLast: true)
        }

        // Hybrid searches.
        hyb40 = try measure(warmup: config.warmup, iters: scaledIters) {
            let hits = try searcher.search("quarterly budget report", queryVector: queryVec, limit: 40, prefixLast: false)
            hybCount = hits.count
        }
        hyb120 = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("quarterly budget report", queryVector: queryVec, limit: 120, prefixLast: false)
        }
        hybRare = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("TRX904218", queryVector: queryVec, limit: 40, prefixLast: false)
        }
        hybFilter = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("quarterly budget report", queryVector: queryVec, kinds: [.pdf, .doc], limit: 120, prefixLast: false)
        }
        hybDouble = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("quarterly budget report", queryVector: queryVec, kinds: nil, limit: 120, prefixLast: false)
            _ = try searcher.search("quarterly budget report", queryVector: queryVec, kinds: [.pdf, .doc], limit: 120, prefixLast: false)
        }
        semOnly = try measure(warmup: config.warmup, iters: scaledIters) {
            _ = try searcher.search("zzzznonexistentword", queryVector: queryVec, limit: 40, prefixLast: false)
        }

        searcher.releaseVectors()
        relief()
        fpAfterRelease = physFootprintBytes()
    }
    relief()
    let fpAfterDrop = physFootprintBytes()

    let diag = runFTSDiag(dbPath: dir.appendingPathComponent(IndexStore.mainFile).path, iters: scaledIters)
    let micro: MicroResult? = (!config.skipMicro && vectors >= 100_000) ? runVectorMicro(rows: vectors, iters: scaledIters) : nil

    print(String(format: "  Memory (phys_footprint): base %.1f → kw-idle %.1f (+%.1f) → loaded %.1f (+%.1f) → released %.1f → dropped %.1f MiB",
                 mb(fpBaseline), mb(fpKeywordIdle), mb(fpKeywordIdle) - mb(fpBaseline),
                 mb(fpLoaded), mb(fpLoaded) - mb(fpBaseline),
                 mb(fpAfterRelease), mb(fpAfterDrop)))
    print(String(format: "  Reload: p50 %.1f ms (max %.1f ms) | countVec %.1f ms | filesOnly %.1f ms",
                 reloadStats.p50Ms, reloadStats.maxMs, diag.reloadSelectCountOnlyMs, diag.reloadSelectFilesOnlyMs))
    print(String(format: "  Keyword p50/p95 ms: rare %.1f/%.1f | common %.1f/%.1f | multi %.1f/%.1f | prefix %.1f/%.1f | zh %.1f/%.1f",
                 kwRare.p50Ms, kwRare.p95Ms, kwCommon.p50Ms, kwCommon.p95Ms,
                 kwMulti.p50Ms, kwMulti.p95Ms, kwPrefix.p50Ms, kwPrefix.p95Ms,
                 kwZh.p50Ms, kwZh.p95Ms))
    print(String(format: "  Hybrid  p50/p95 ms: lim40 %.1f/%.1f (%d hits) | lim120 %.1f/%.1f | rare %.1f/%.1f | filter %.1f/%.1f | 2xWin %.1f/%.1f | semOnly %.1f/%.1f",
                 hyb40.p50Ms, hyb40.p95Ms, hybCount, hyb120.p50Ms, hyb120.p95Ms,
                 hybRare.p50Ms, hybRare.p95Ms, hybFilter.p50Ms, hybFilter.p95Ms,
                 hybDouble.p50Ms, hybDouble.p95Ms, semOnly.p50Ms, semOnly.p95Ms))
    print(String(format: "  FTS diag p50 ms: snippet %.1f vs no-snippet %.1f | mmap 1GiB %.1f vs 4GiB %.1f",
                 diag.ftsLimit1000WithSnippetMs, diag.ftsLimit1000NoSnippetMs,
                 diag.ftsDefaultMmap1GBMs, diag.ftsLargerMmap4GBMs))
    if let m = micro {
        print(String(format: "  Vector micro p50 ms: conv %.1f + mmul %.1f | b256 %.1f | b512 %.1f | b1024 %.1f (%.1f GB/s) | b4096 %.1f | par4 %.1f | par8 %.1f | par12 %.1f",
                     m.convertOnlyMs, m.mmulOnlyMs, m.scoreBlock256Ms, m.scoreBlock512Ms,
                     m.scoreSingleBlock1024Ms, m.bandwidthGBs, m.scoreBlock4096Ms,
                     m.scoreParallel4Ms, m.scoreParallel8Ms, m.scoreParallel12Ms))
        print(String(format: "  Meaning/Best p50 ms: meaningCur %.1f vs fast1Pass %.1f | bestAll %.1f vs bestTopOnly %.1f",
                     m.meaningCurrentMs, m.meaningSinglePassNoAllocMs, m.bestDictAllRowsMs, m.bestTopOnlyMs))
    }

    return ScaleResult(
        targetVectors: vectors, files: pop.files, segments: pop.segments, dbBytes: pop.dbBytes,
        exceeds1GiBMmap: pop.dbBytes > 1_073_741_824, populateMs: pop.populateMs,
        footprintBaselineMB: mb(fpBaseline),
        footprintKeywordIdleMB: mb(fpKeywordIdle),
        footprintVectorsLoadedMB: mb(fpLoaded),
        rssVectorsLoadedMB: mb(rssLoaded),
        footprintAfterReleaseMB: mb(fpAfterRelease),
        footprintAfterSearcherDropMB: mb(fpAfterDrop),
        reloadMs: reloadStats,
        kwRareIDMs: kwRare, kwCommonMs: kwCommon, kwMultiWordMs: kwMulti, kwPrefixMs: kwPrefix, kwChineseMs: kwZh,
        hybridCommonLimit40Ms: hyb40, hybridCommonLimit120Ms: hyb120, hybridRareIDMs: hybRare,
        hybridFilteredPdfDocMs: hybFilter, windowFilteredDoubleScanMs: hybDouble, semanticOnlyNoFTSMs: semOnly,
        hybridCommonHitCount: hybCount, ftsDiag: diag, micro: micro
    )
}

let config = parseArgs()
let tempRoot = config.rootDir ?? FileManager.default.temporaryDirectory
    .appendingPathComponent("truffly-bench-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
defer {
    if !config.keep && config.rootDir == nil {
        try? FileManager.default.removeItem(at: tempRoot)
    }
}

var qRng = RNG(seed: 0xfeed_face_dead_beef)
let queryVec = makeUnitFloatVector(rng: &qRng)

let cpu = sysctlString("machdep.cpu.brand_string")
let cores = ProcessInfo.processInfo.activeProcessorCount
let ramGB = Double(ProcessInfo.processInfo.physicalMemory) / Double(1 << 30)
let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
print("Truffly Large-Index Benchmark (Phase 3.2.1)")
print("Host: \(cpu) · \(cores) cores · \(String(format: "%.0f", ramGB)) GB RAM · \(osVersion)")
print("Temp root: \(tempRoot.path)")
print("")

var results: [ScaleResult] = []
for scale in config.scales {
    results.append(try runScale(scale, root: tempRoot, config: config, queryVec: queryVec))
    print("")
}

let report = Report(
    timestamp: ISO8601DateFormatter().string(from: Date()),
    cpu: cpu, cores: cores, ramGB: ramGB, osVersion: osVersion, results: results
)

if let out = config.jsonOut {
    try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    try enc.encode(report).write(to: out)
    print("Wrote JSON report: \(out.path)")
}
