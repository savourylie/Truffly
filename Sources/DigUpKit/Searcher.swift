import Foundation

public struct SearchHit: Sendable {
    public let path: String
    public let kind: FileKind
    public let score: Double          // fused rank score, for ordering only
    public let z: Double?             // how far the best segment stands out for this query (`Searcher.meaning`)
    public let cosine: Double?
    public let keywordRank: Int?      // 1-based rank among keyword matches
    public let segment: SegmentKind
    /// The segment the hit points at (its text is `Searcher.text(ofSegment:)`).
    public let segmentID: Int64
    public let loc: Double?           // PDF page, or seconds into audio/video
    public let locEnd: Double?
    public let excerpt: String?
    /// The file's modification date (seconds since 1970), and what indexing learned about it: "width", "height",
    /// "taken", "pages", "duration"… (see `Indexer`).
    public let modified: Double
    public let size: Int64
    public let info: [String: String]
    /// Code: the line to open at, in the stretch (`loc`…`locEnd`): where the name looked up is defined, or the first
    /// line with the query's words. Nil: the stretch's first line.
    public var focus: Double? = nil
}

/// Hybrid search: meaning (EmbeddingGemma's vectors) + words (FTS5).
///
/// Meaning is the model's cosine similarity, put on one scale per query (`meaning`): every vector is scored anyway, so
/// the distribution comes for free, and only segments that stand out (`zGate`) count as meaning matches. That also
/// gives an honest "nothing found". Words rescue what a vector can't hold exactly: codes, IDs and names.
public final class Searcher {
    public static let defaultMaxScoreWorkers = PerformanceMode.balanced.profile.maxScoreWorkers
    static let maxPreallocatedScoreWorkers = PerformanceMode.allCases.map(\.profile.maxScoreWorkers).max()
        ?? defaultMaxScoreWorkers

    let store: IndexStore
    private var matrix: VectorStorage?   // rows × 768 float16, row-major
    private var rowFile: [Int64] = []
    private var rowSegment: [Int64] = []
    private var rowModality: [Modality] = []
    /// False for the vectors the later pass adds (`Indexer.finishLongFiles`): scored, but they don't set the scale.
    private var rowSetsScale: [Bool] = []
    private var fileKind: [Int64: FileKind] = [:]
    private var fileKindLoaded = false
    private var loadedDataVersion: Int64?
    private var loadedTotalChanges: Int64?
    public private(set) var maxScoreWorkers: Int
    public private(set) var vectorSource: String?
    /// False after `releaseVectors()` (or `loadVectors: false`): keyword search still works, and the next search with
    /// a query vector loads them again.
    public private(set) var vectorsLoaded = false

    public var vectorCount: Int { rowFile.count }

    /// Effective parallel worker count for the currently loaded vector matrix (`0` when vectors are unloaded).
    var activeScoreWorkers: Int {
        guard let matrix else { return 0 }
        return min(max(1, maxScoreWorkers), matrix.workers)
    }

    /// This is the code index's searcher (`IndexStore.codeFile`): names are looked up as names (`CodeLookup`).
    public var isCode: Bool { store.file.lastPathComponent == IndexStore.codeFile }

    /// With `loadVectors: false` only keyword search is ready; vectors load on the first meaning search. The app
    /// uses that to stay small while idle: 20k vectors are ~30 MB, and 1M vectors are ~1.5 GB.
    public init(store: IndexStore, loadVectors: Bool = true,
                maxScoreWorkers: Int = Searcher.defaultMaxScoreWorkers) throws {
        self.store = store
        self.maxScoreWorkers = max(1, maxScoreWorkers)
        if loadVectors {
            try reload()
        } else {
            vectorSource = try store.meta("vector_source")
        }
    }

    /// Updates the ceiling on parallel vector-scoring workers (clamped to `>= 1` and the loaded buffer capacity).
    /// Call on the searcher's owning queue so it never races an in-flight `search()`.
    public func setMaxScoreWorkers(_ maxWorkers: Int) {
        maxScoreWorkers = max(1, maxWorkers)
    }

    /// Reloads vectors only if the database changed since the last load (checked via `PRAGMA data_version` and
    /// `sqlite3_total_changes64`). Returns `true` if a reload ran.
    @discardableResult
    public func reloadIfChanged() throws -> Bool {
        if vectorsLoaded,
           loadedDataVersion == store.db.dataVersion,
           loadedTotalChanges == store.db.totalChanges {
            return false
        }
        try reload()
        return true
    }

    /// A loaded copy of the index's vectors and metadata that can be prepared on a background queue and swapped in on
    /// `searchQueue` so `prewarm()` never blocks keystroke keyword search.
    public final class VectorSnapshot: @unchecked Sendable {
        let matrix: VectorStorage?
        let rowFile: [Int64]
        let rowSegment: [Int64]
        let rowModality: [Modality]
        let rowSetsScale: [Bool]
        let fileKind: [Int64: FileKind]
        let vectorSource: String?
        let dataVersion: Int64
        let totalChanges: Int64

        init(matrix: VectorStorage?, rowFile: [Int64], rowSegment: [Int64], rowModality: [Modality],
             rowSetsScale: [Bool], fileKind: [Int64: FileKind], vectorSource: String?,
             dataVersion: Int64, totalChanges: Int64) {
            self.matrix = matrix
            self.rowFile = rowFile
            self.rowSegment = rowSegment
            self.rowModality = rowModality
            self.rowSetsScale = rowSetsScale
            self.fileKind = fileKind
            self.vectorSource = vectorSource
            self.dataVersion = dataVersion
            self.totalChanges = totalChanges
        }
    }

    /// Loads vectors from an independent database connection (safe to call off the searcher's queue).
    public static func loadSnapshot(directory: URL, file: String = IndexStore.mainFile,
                                    maxWorkers: Int = Searcher.defaultMaxScoreWorkers) throws -> VectorSnapshot {
        let store = try IndexStore(directory: directory, file: file)
        return try buildSnapshot(from: store, maxWorkers: maxWorkers)
    }

    /// Swaps a preloaded snapshot into this searcher.
    public func apply(_ snapshot: VectorSnapshot) {
        matrix = snapshot.matrix
        rowFile = snapshot.rowFile
        rowSegment = snapshot.rowSegment
        rowModality = snapshot.rowModality
        rowSetsScale = snapshot.rowSetsScale
        fileKind = snapshot.fileKind
        fileKindLoaded = true
        vectorSource = snapshot.vectorSource
        loadedDataVersion = snapshot.dataVersion
        loadedTotalChanges = snapshot.totalChanges
        vectorsLoaded = true
    }

    /// Reads the files and all vectors again (after indexing added some).
    public func reload() throws {
        releaseVectors()
        let snapshot = try Self.buildSnapshot(from: store, maxWorkers: maxScoreWorkers)
        apply(snapshot)
    }

    private static func buildSnapshot(from store: IndexStore, maxWorkers: Int) throws -> VectorSnapshot {
        let dataVersion = store.db.dataVersion
        let totalChanges = store.db.totalChanges
        var fileKind: [Int64: FileKind] = [:]
        try store.db.query("SELECT id, kind FROM files") { row in
            fileKind[row.int(0)] = FileKind(rawValue: row.text(1) ?? "")
        }
        let vectorSource = try store.meta("vector_source")
        var rows = 0
        try store.db.query("SELECT COUNT(*) FROM segments WHERE vec IS NOT NULL") { rows = Int($0.int(0)) }
        // Reserve up to the highest PerformanceMode ceiling (clamped to hardware capacity) so switching modes
        // live scales worker count up or down immediately without reallocating the mmap region.
        let scratchWorkers = max(max(1, maxWorkers), Self.maxPreallocatedScoreWorkers)
        guard let matrix = VectorStorage(rows: rows, maxWorkers: scratchWorkers) else {
            return VectorSnapshot(matrix: nil, rowFile: [], rowSegment: [], rowModality: [], rowSetsScale: [],
                                  fileKind: fileKind, vectorSource: vectorSource,
                                  dataVersion: dataVersion, totalChanges: totalChanges)
        }
        var rowSegment: [Int64] = []
        var rowFile: [Int64] = []
        var rowModality: [Modality] = []
        var rowSetsScale: [Bool] = []
        rowSegment.reserveCapacity(rows)
        rowFile.reserveCapacity(rows)
        rowModality.reserveCapacity(rows)
        rowSetsScale.reserveCapacity(rows)
        let rowBytes = Vectors.dimension * MemoryLayout<Float16>.stride
        let steps = IndexOptions()
        try store.db.query("""
            SELECT s.id, s.file,
                CASE s.modality WHEN 'text' THEN 1 WHEN 'image' THEN 2 WHEN 'audio' THEN 3 ELSE 0 END,
                s.vec,
                CASE WHEN f.kind = 'pdf'
                     THEN (s.kind != 'chunk' AND COALESCE(CAST(json_extract(f.info, '$.pages') AS INTEGER), 0) > \(steps.bigPDFPages)
                           AND CAST(COALESCE(s.loc, 0) AS INTEGER) > \(steps.pdfStep))
                     ELSE (s.kind = 'chunk' AND CAST(COALESCE(s.loc, 0) AS INTEGER) > \(steps.docStep))
                END
            FROM segments s JOIN files f ON f.id = s.file WHERE s.vec IS NOT NULL ORDER BY s.id
            """) { row in
            guard rowFile.count < rows,
                  row.copyBlob(3, to: matrix.halves + rowFile.count * Vectors.dimension, bytes: rowBytes)
            else { return }
            rowSegment.append(row.int(0))
            rowFile.append(row.int(1))
            let mod: Modality
            switch row.int(2) {
            case 1: mod = .text
            case 2: mod = .image
            case 3: mod = .audio
            default: mod = .none
            }
            rowModality.append(mod)
            rowSetsScale.append(row.int(4) == 0)
        }
        return VectorSnapshot(matrix: matrix, rowFile: rowFile, rowSegment: rowSegment, rowModality: rowModality,
                              rowSetsScale: rowSetsScale, fileKind: fileKind, vectorSource: vectorSource,
                              dataVersion: dataVersion, totalChanges: totalChanges)
    }

    /// Frees the vectors' memory and the file-kind map; keyword search keeps working (looking up kinds on demand).
    public func releaseVectors() {
        matrix = nil
        rowFile = []
        rowSegment = []
        rowModality = []
        rowSetsScale = []
        fileKind.removeAll(keepingCapacity: false)
        fileKindLoaded = false
        loadedDataVersion = nil
        loadedTotalChanges = nil
        vectorsLoaded = false
    }

    private func reloadFiles() throws {
        fileKind.removeAll(keepingCapacity: true)
        try store.db.query("SELECT id, kind FROM files") { row in
            fileKind[row.int(0)] = FileKind(rawValue: row.text(1) ?? "")
        }
        fileKindLoaded = true
        vectorSource = try store.meta("vector_source")
    }

    /// How much finding the query's words counts against meaning (`search`). Code's words count for less: they're
    /// everywhere in code ("app", "running", "location"), and a stretch that shares a few of them beat the one that
    /// does what the query says (2026-10-09, the real-code eval of 27 queries over DigUp, Sparkle and llama.cpp: 18 → 20
    /// found first, the top 5 unchanged; the synthetic code eval 40 → 41 of 41; 1.5 changed nothing, 0.5 lost the top 5).
    public static let wordWeight = 2.0
    public static let codeWordWeight = 1.0

    public func search(_ text: String, queryVector: [Float]?, kinds: Set<FileKind>? = nil, limit: Int = 20,
                       zGate: Double = 2.0, wordWeight: Double? = nil, prefixLast: Bool = false,
                       isCancelled: (() -> Bool)? = nil) throws -> [SearchHit] {
        try searchCore(text, queryVector: queryVector, kinds: kinds, limit: limit, zGate: zGate,
                       wordWeight: wordWeight, prefixLast: prefixLast, wantCounts: false,
                       isCancelled: isCancelled).hits
    }

    /// Searches once and returns both the filtered top `limit` hits and the strong-match counts per `FileKind`
    /// across all kinds (avoiding `SearchWindow`'s double vector + FTS scan when a kind filter is active).
    public func searchWithCounts(_ text: String, queryVector: [Float]?, kinds: Set<FileKind>? = nil, limit: Int = 120,
                                 zGate: Double = 2.0, wordWeight: Double? = nil, prefixLast: Bool = false,
                                 isCancelled: (() -> Bool)? = nil) throws -> (hits: [SearchHit], counts: [FileKind: Int]) {
        try searchCore(text, queryVector: queryVector, kinds: kinds, limit: limit, zGate: zGate,
                       wordWeight: wordWeight, prefixLast: prefixLast, wantCounts: true,
                       isCancelled: isCancelled)
    }

    // Exclude the whole file even when a different segment matched the positive query.
    private func matchingFiles(_ filter: SearchFilter) throws -> Set<Int64> {
        #if os(macOS)
        var filter = filter
        filter.pathPrefixes = FolderSelection.indexPaths(filter.pathPrefixes)
        filter.excludedPathPrefixes = FolderSelection.indexPaths(filter.excludedPathPrefixes)
        #endif
        var files = Set<Int64>()
        try store.db.query("SELECT id, path, kind, mtime, size FROM files") { row in
            guard let kind = FileKind(rawValue: row.text(2) ?? ""),
                  filter.matches(path: row.text(1) ?? "", kind: kind, modified: row.double(3), size: row.int(4))
            else { return }
            files.insert(row.int(0))
        }
        if !filter.excludedTerms.isEmpty {
            let pattern = filter.excludedTerms.map { term in
                "\"" + SearchText.keywordTokens(term).replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }.joined(separator: " OR ")
            try store.db.query("""
                SELECT s.file FROM fts JOIN segments s ON s.id = fts.rowid WHERE fts MATCH ?
                """, [.text(pattern)]) { files.remove($0.int(0)) }
        }
        return files
    }

    private func searchCore(_ raw: String, queryVector: [Float]?, kinds: Set<FileKind>?, limit: Int,
                            zGate: Double, wordWeight: Double?, prefixLast: Bool, wantCounts: Bool,
                            isCancelled: (() -> Bool)?) throws -> (hits: [SearchHit], counts: [FileKind: Int]) {
        if isCancelled?() == true { return ([], [:]) }
        let (text, filter) = SearchFilter.parse(raw)
        let eligible = try filter.isEmpty ? nil : matchingFiles(filter)
        if eligible?.isEmpty == true { return ([], [:]) }
        let browse = text.isEmpty && eligible != nil
        let queryVector = browse ? nil : queryVector
        let wordWeight = wordWeight ?? (isCode ? Self.codeWordWeight : Self.wordWeight)
        if queryVector != nil, !vectorsLoaded { try reload() }
        if isCancelled?() == true { return ([], [:]) }
        let fileKindLoaded = self.fileKindLoaded
        let fileKind = self.fileKind
        var lazyKinds: [Int64: FileKind?] = [:]
        func kind(of file: Int64) -> FileKind? {
            if fileKindLoaded { return fileKind[file] }
            if let cached = lazyKinds[file] { return cached }
            var found: FileKind?
            try? store.db.query("SELECT kind FROM files WHERE id = ?", [.int(file)]) {
                found = FileKind(rawValue: $0.text(0) ?? "")
            }
            lazyKinds[file] = .some(found)
            return found
        }
        let allowed = { (file: Int64) -> Bool in
            guard let kinds else { return true }
            return (fileKindLoaded ? fileKind[file] : kind(of: file)).map { kinds.contains($0) } ?? false
        }

        // Meaning: score every vector in parallel, compute the query's scale in one zero-allocation pass, and only
        // hash rows that pass `zGate` into `best` (skipping >99.9% of Dictionary insertions at 1M vectors).
        var best: [Int64: (z: Double, cosine: Double, segmentID: Int64)] = [:]
        var scale: MeaningScale?
        if let query = queryVector, query.count == Vectors.dimension, !rowFile.isEmpty {
            let scores = score(query)
            if isCancelled?() == true { return ([], [:]) }
            let computed = Self.meaningScale(scores, rowModality, setsScale: rowSetsScale)
            scale = computed
            let thresholds = (
                computed.threshold(for: .none, zGate: zGate),
                computed.threshold(for: .text, zGate: zGate),
                computed.threshold(for: .image, zGate: zGate),
                computed.threshold(for: .audio, zGate: zGate)
            )
            scores.withUnsafeBufferPointer { sc in
                rowFile.withUnsafeBufferPointer { rf in
                    rowSegment.withUnsafeBufferPointer { rs in
                        rowModality.withUnsafeBufferPointer { rm in
                            for row in 0..<sc.count {
                                let mod = rm[row]
                                let threshold: Float
                                switch mod {
                                case .text: threshold = thresholds.1
                                case .image: threshold = thresholds.2
                                case .audio: threshold = thresholds.3
                                case .none: threshold = thresholds.0
                                }
                                let cos = sc[row]
                                guard cos >= threshold else { continue }
                                let file = rf[row]
                                if eligible?.contains(file) == false { continue }
                                if !wantCounts, kinds != nil, !allowed(file) { continue }
                                let z = computed.z(cos, modality: mod)
                                guard z >= zGate else { continue }
                                if z > (best[file]?.z ?? -.infinity) {
                                    best[file] = (z, Double(cos), rs[row])
                                }
                            }
                        }
                    }
                }
            }
        }

        if isCancelled?() == true { return ([], [:]) }

        // Words: FTS5 with Porter stemming over file names, folder names, OCR, page and document text. A name from code
        // ("quantize_row_q8_0_ref") is matched as one phrase, as it's written.
        let terms = Self.terms(text)
        let identifier = isCode ? CodeLookup.identifier(text) : nil
        typealias WordMatch = (file: Int64, segment: Int64, snippet: String?)
        var wordsAll: [WordMatch] = []
        var wordsFiltered: [WordMatch] = []
        var coverage: [Int64: Double] = [:]   // share of the query's words found anywhere in the file
        var patterns = identifier.map { [CodeLookup.phrase($0)] } ?? Self.patterns(terms, prefixLast: prefixLast)
        // A word that's in no file as typed matches as the start of longer words, as the last word does while it's
        // being typed: "grok" finds "Grok4" and "Grokipedia" (stemming only covers endings, as in "grokking").
        if identifier == nil {
            for index in terms.indices where terms[index].count >= 3 && !patterns[index].hasSuffix("*") {
                if try !isIndexed(patterns[index]) { patterns[index] += "*" }
            }
        }
        let splitWords = wantCounts && kinds != nil
        if !patterns.isEmpty {
            var seenAll = Set<Int64>()
            var seenFiltered = Set<Int64>()
            // Only database-generated integer IDs enter SQL. Restrict postings before the cap.
            let constraint = eligible.map {
                " AND rowid IN (SELECT id FROM segments WHERE file IN (\($0.map(String.init).joined(separator: ","))))"
            } ?? ""
            // Rank and snippet inside the FTS5 subquery before joining the large `segments` table (which carries
            // 1.5 KiB vector BLOBs): avoids random B-tree lookups on hundreds of thousands of non-top postings.
            try store.db.query("""
                SELECT s.file, s.id, t.snip, t.orig
                FROM (
                    SELECT rowid, bm25(fts, 3.0, 1.0) AS r,
                           snippet(fts, 1, '«', '»', '…', 12) AS snip,
                           original AS orig
                    FROM fts WHERE fts MATCH ?\(constraint) ORDER BY r LIMIT 1000
                ) t
                JOIN segments s ON s.id = t.rowid
                ORDER BY t.r
                """, [.text(patterns.joined(separator: " OR "))]) { row in
                let file = row.int(0)
                let needAll = splitWords && wordsAll.count < 100 && !seenAll.contains(file)
                let needFiltered = wordsFiltered.count < 100 && !seenFiltered.contains(file) && allowed(file)
                guard needAll || needFiltered else { return }
                let snippet = row.text(3).flatMap { SearchText.snippet($0, terms: terms) } ?? row.text(2)
                let match: WordMatch = (file, row.int(1), snippet)
                if needAll {
                    seenAll.insert(file)
                    wordsAll.append(match)
                }
                if needFiltered {
                    seenFiltered.insert(file)
                    wordsFiltered.append(match)
                }
            }
            let coveredMatches = splitWords ? (wordsAll + wordsFiltered) : wordsFiltered
            if !coveredMatches.isEmpty {
                let uniqueFiles = Array(Set(coveredMatches.map(\.file)))
                if patterns.count == 1 {
                    // Every file returned by a single-pattern FTS query already matches that pattern.
                    for file in uniqueFiles { coverage[file] = 1.0 }
                } else {
                    try computeCoverage(files: uniqueFiles, patterns: patterns, into: &coverage)
                }
                // Fill exact `best` entries for keyword-matched files whose best segment sat below `zGate`
                // (since `max(z, 0)` still enters the fusion score when `0 < z < zGate`).
                if let query = queryVector, query.count == Vectors.dimension, let scale {
                    let missing = uniqueFiles.filter { best[$0] == nil }
                    if !missing.isEmpty {
                        try fillBest(for: missing, query: query, scale: scale, into: &best)
                    }
                }
            }
        }

        if isCancelled?() == true { return ([], [:]) }

        // A file qualifies by standing out in meaning, or by containing at least half of the query's words.
        let lookup = Self.isLookup(terms) || identifier != nil
        let (meaningWeight, wordsWeight) = lookup ? (0.5, wordWeight * 2) : (1, wordWeight)
        let hinted = Self.kindHints(text)
        var candidates = Set(best.filter { $0.value.z >= zGate }.keys)
        for (file, share) in coverage where share >= 0.5 { candidates.insert(file) }
        var scored: [Int64: Double] = [:]
        scored.reserveCapacity(candidates.count)
        for file in candidates {
            if !wantCounts, kinds != nil, !allowed(file) { continue }
            var score = meaningWeight * max(best[file]?.z ?? 0, 0) + wordsWeight * pow(coverage[file] ?? 0, 1.5)
            if !hinted.isEmpty, let kind = kind(of: file), hinted.contains(kind) { score += 1 }
            scored[file] = score
        }

        // Filter-only hits are equally strong. Show newest files first, with stable ties.
        var firstSegment: [Int64: Int64] = [:]
        var modified: [Int64: Double] = [:]
        if browse, let eligible {
            try store.db.query("""
                SELECT f.id, f.mtime, (SELECT min(id) FROM segments WHERE file = f.id) FROM files f
                """) { row in
                let file = row.int(0)
                guard eligible.contains(file), row.int(2) > 0 else { return }
                firstSegment[file] = row.int(2)
                modified[file] = row.double(1)
                scored[file] = 1
            }
        }
        let sortedAll = scored.sorted {
            let lhs = modified[$0.key] ?? $0.value
            let rhs = modified[$1.key] ?? $1.value
            return lhs > rhs || (lhs == rhs && $0.key < $1.key)
        }
        var kindCounts: [FileKind: Int] = [:]
        if wantCounts {
            let topAll = sortedAll.prefix(limit)
            if let topScore = topAll.first?.value, topScore > 0 {
                for (file, score) in topAll where score >= topScore * 0.5 {
                    if let k = kind(of: file) { kindCounts[k, default: 0] += 1 }
                }
            }
        }

        let wordRank = Dictionary(wordsFiltered.enumerated().map { ($0.element.file, ($0.offset + 1, $0.element)) },
                                  uniquingKeysWith: { first, _ in first })
        let topEntries = (kinds == nil ? sortedAll : sortedAll.filter { allowed($0.key) }).prefix(limit)

        var planned: [(file: Int64, score: Double, semantic: (z: Double, cosine: Double, segmentID: Int64)?,
                       keyword: (Int, WordMatch)?, segmentID: Int64, focus: Double?)] = []
        planned.reserveCapacity(topEntries.count)
        for (file, score) in topEntries {
            let rank = planned.count
            let semantic = best[file]
            let keyword = wordRank[file]
            let useMeaning = semantic.map { $0.z >= zGate || keyword == nil } ?? false
            guard var segmentID = useMeaning ? semantic?.segmentID : keyword?.1.segment ?? firstSegment[file] else { continue }
            var focus: Double?
            if isCode && !browse {
                (segmentID, focus) = try codePlace(file: file, segment: segmentID,
                                                   identifier: rank < 10 ? identifier : nil, query: text, terms: terms,
                                                   wordsHere: keyword?.1.segment == segmentID || identifier != nil)
            }
            planned.append((file, score, semantic, keyword, segmentID, focus))
        }
        guard !planned.isEmpty else { return ([], kindCounts) }

        // Batch-load file and segment metadata in 2 queries instead of 2 × limit separate prepares.
        var fileMeta: [Int64: (path: String, kind: FileKind, modified: Double, size: Int64, info: [String: String])] = [:]
        var segmentMeta: [Int64: (kind: SegmentKind, loc: Double?, locEnd: Double?, excerpt: String?)] = [:]
        let fileIDList = Set(planned.map(\.file)).map(String.init).joined(separator: ",")
        try store.db.query("SELECT id, path, kind, mtime, size, info FROM files WHERE id IN (\(fileIDList))") { row in
            var info: [String: String] = [:]
            if let json = row.text(5)?.data(using: .utf8) {
                info = (try? JSONSerialization.jsonObject(with: json) as? [String: String]) ?? [:]
            }
            fileMeta[row.int(0)] = (
                path: row.text(1) ?? "",
                kind: FileKind(rawValue: row.text(2) ?? "") ?? .doc,
                modified: row.double(3),
                size: row.int(4),
                info: info
            )
        }
        let segIDs = Set(planned.map(\.segmentID)).union(planned.compactMap { $0.keyword?.1.segment })
        let segIDList = segIDs.map(String.init).joined(separator: ",")
        try store.db.query("SELECT id, kind, loc, loc_end, excerpt FROM segments WHERE id IN (\(segIDList))") { row in
            segmentMeta[row.int(0)] = (
                kind: SegmentKind(rawValue: row.text(1) ?? "") ?? .name,
                loc: row.isNull(2) ? nil : row.double(2),
                locEnd: row.isNull(3) ? nil : row.double(3),
                excerpt: row.text(4)
            )
        }

        var hits: [SearchHit] = []
        hits.reserveCapacity(planned.count)
        for item in planned {
            guard let fm = fileMeta[item.file], let sm = segmentMeta[item.segmentID] else { continue }
            var storedExcerpt = sm.excerpt
            var snippet = item.keyword.flatMap { $0.1.segment == item.segmentID ? $0.1.snippet : nil }
                .flatMap { $0.contains("«") ? excerpt($0, limit: 400) : nil }
            if snippet == nil, storedExcerpt == nil, sm.loc == nil, let match = item.keyword?.1,
               let text = match.snippet, text.contains("«"),
               segmentMeta[match.segment]?.kind != .name {
                snippet = excerpt(text, limit: 400)
            }
            if fm.kind == .doc && sm.kind == .name && snippet == nil && FileSystem.info(of: fm.path)?.dataless == true {
                try store.db.query("""
                    SELECT excerpt FROM segments WHERE file=? AND kind='chunk' AND excerpt IS NOT NULL
                    ORDER BY id LIMIT 1
                    """, [.int(item.file)]) { storedExcerpt = $0.text(0) }
            }
            hits.append(SearchHit(path: fm.path, kind: fm.kind, score: item.score,
                                  z: item.semantic?.z, cosine: item.semantic?.cosine,
                                  keywordRank: item.keyword?.0, segment: sm.kind, segmentID: item.segmentID,
                                  loc: sm.loc, locEnd: sm.locEnd, excerpt: snippet ?? storedExcerpt,
                                  modified: fm.modified, size: fm.size, info: fm.info, focus: item.focus))
        }
        return (hits, kindCounts)
    }

    /// Computes exact per-file query-word coverage for up to ~200 candidate files without re-scanning the entire FTS5
    /// posting list for each term. Loads those files' text into an in-memory FTS5 table using the identical tokenizer
    /// (falling back to a segments-driven `CROSS JOIN` only if the candidate files hold more than 4,000 segments).
    private func computeCoverage(files: [Int64], patterns: [String], into coverage: inout [Int64: Double]) throws {
        let fileList = files.map(String.init).joined(separator: ",")
        let limitRows = 4_001
        var rows: [(file: Int64, name: String, body: String)] = []
        rows.reserveCapacity(min(files.count * 8, limitRows))
        try store.db.query("""
            SELECT s.file, fts.name, fts.body FROM segments s
            JOIN fts ON fts.rowid = s.id
            WHERE s.file IN (\(fileList)) LIMIT \(limitRows)
            """) { row in
            rows.append((row.int(0), row.text(1) ?? "", row.text(2) ?? ""))
        }
        let step = 1.0 / Double(patterns.count)
        if rows.count < limitRows {
            let mem = try Database(path: ":memory:")
            try mem.execute("CREATE VIRTUAL TABLE fts USING fts5(file UNINDEXED, name, body, tokenize = \"\(IndexStore.tokenizer)\")")
            try mem.transaction {
                for entry in rows {
                    try mem.run("INSERT INTO fts(file, name, body) VALUES(?, ?, ?)",
                                [.int(entry.file), .text(entry.name), .text(entry.body)])
                }
            }
            for pattern in patterns {
                try mem.query("SELECT DISTINCT file FROM fts WHERE fts MATCH ?", [.text(pattern)]) {
                    coverage[$0.int(0), default: 0] += step
                }
            }
            return
        }
        for pattern in patterns {
            try store.db.query("""
                SELECT DISTINCT s.file FROM segments s
                CROSS JOIN fts ON fts.rowid = s.id
                WHERE s.file IN (\(fileList)) AND fts MATCH ?
                """, [.text(pattern)]) { coverage[$0.int(0), default: 0] += step }
        }
    }

    /// Computes exact `(z, cosine, segmentID)` for keyword-matched files whose segments fell below `zGate`.
    private func fillBest(for files: [Int64], query: [Float], scale: MeaningScale,
                          into best: inout [Int64: (z: Double, cosine: Double, segmentID: Int64)]) throws {
        let fileList = files.map(String.init).joined(separator: ",")
        let rowBytes = Vectors.dimension * MemoryLayout<Float16>.stride
        let halves = UnsafeMutablePointer<Float16>.allocate(capacity: Vectors.dimension)
        let floats = UnsafeMutablePointer<Float>.allocate(capacity: Vectors.dimension)
        defer {
            halves.deallocate()
            floats.deallocate()
        }
        try store.db.query("""
            SELECT file, id, CASE modality WHEN 'text' THEN 1 WHEN 'image' THEN 2 WHEN 'audio' THEN 3 ELSE 0 END, vec
            FROM segments WHERE file IN (\(fileList)) AND vec IS NOT NULL
            """) { row in
            guard row.copyBlob(3, to: halves, bytes: rowBytes) else { return }
            Vectors.floats(fromHalf: halves, count: Vectors.dimension, to: floats)
            var dot: Float = 0
            query.withUnsafeBufferPointer { q in
                Vectors.scores(of: floats, count: 1, query: q.baseAddress!, into: &dot)
            }
            let mod: Modality
            switch row.int(2) {
            case 1: mod = .text
            case 2: mod = .image
            case 3: mod = .audio
            default: mod = .none
            }
            let z = scale.z(dot, modality: mod)
            let file = row.int(0)
            if z > (best[file]?.z ?? -.infinity) {
                best[file] = (z, Double(dot), row.int(1))
            }
        }
    }

    /// Code: the stretch to point at, and the line in it to open at. A name looked up points at the stretch that
    /// defines it, when one does (not the ones that call it). Otherwise the line is the first with the query's words,
    /// when they matched in this stretch; a match by meaning alone opens at the stretch's first line.
    private func codePlace(file: Int64, segment: Int64, identifier: [String]?, query: String, terms: [String],
                           wordsHere: Bool) throws -> (Int64, Double?) {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "()", with: "")
        if let identifier {
            var best: (segment: Int64, line: Int, strength: Int)?
            try store.db.query("""
                SELECT s.id, s.loc, coalesce(fts.original, fts.body) FROM fts JOIN segments s ON s.id = fts.rowid
                WHERE fts MATCH ? AND s.file = ? ORDER BY s.loc LIMIT 300
                """, [.text(CodeLookup.phrase(identifier)), .int(file)]) { row in
                guard best?.strength ?? 0 < 2, let text = row.text(2),
                      let found = CodeLookup.definition(of: name, in: text, first: Int(row.double(1))) else { return }
                if found.strength > (best?.strength ?? 0) { best = (row.int(0), found.line, found.strength) }
            }
            if let best { return (best.segment, Double(best.line)) }
        }
        guard wordsHere || identifier != nil, let text = try text(ofSegment: segment) else { return (segment, nil) }
        var first = 1
        try store.db.query("SELECT loc FROM segments WHERE id = ?", [.int(segment)]) { first = Int($0.double(0)) }
        let words = identifier == nil ? terms : [name.lowercased()]
        return (segment, CodeLookup.firstLine(with: words, in: text, first: first).map(Double.init))
    }

    /// Codes and IDs ("K7Q2LM", "TRX50") and long numbers ("4815162342": an order, a phone number) mean nothing to an
    /// embedding but everything to keyword search: a query made of them weighs words double and meaning half. Numbers
    /// count since 2026-10-09, when text of digits lost its vectors (`SearchText.hasWords`): a number in a data dump fell
    /// below unrelated meaning matches.
    static func isLookup(_ terms: [String]) -> Bool {
        !terms.isEmpty && terms.allSatisfy {
            $0.contains(where: \.isNumber) && ($0.contains(where: \.isLetter) || $0.count >= 4)
        }
    }

    /// How many of `hits` (best first) are strong: scoring at least `ratio` × the top hit. The rest pass the gates but
    /// trail far behind, and the app folds them under "weaker matches". On both evals (2026-10-07), 0.5 cut the list
    /// from 26.2 to 5.7 results per query and never folded an expected answer.
    public static func strongCount(_ hits: [SearchHit], ratio: Double = 0.5) -> Int {
        guard let top = hits.first?.score, top > 0 else { return hits.count }
        return hits.prefix { $0.score >= top * ratio }.count
    }

    /// Cosine similarity of `query` with every stored vector (all are L2-normalized): a matrix-vector product, done a
    /// block of rows at a time, each block turned into float32 first. Uses up to `maxWorkers` (defaulting to
    /// `maxScoreWorkers`) clamped to `1...matrix.workers`.
    func score(_ query: [Float], maxWorkers: Int? = nil) -> [Float] {
        guard let matrix else { return [Float](repeating: 0, count: rowFile.count) }
        let workers = min(max(1, maxWorkers ?? maxScoreWorkers), matrix.workers)
        return Self.scoreRows(matrix: matrix, rows: rowFile.count, query: query, workers: workers)
    }

    static func scoreRows(matrix: VectorStorage, rows: Int, query: [Float], workers requestedWorkers: Int) -> [Float] {
        var scores = [Float](repeating: 0, count: rows)
        guard rows > 0, query.count == Vectors.dimension else { return scores }
        let blockRows = VectorStorage.blockRows
        let totalBlocks = (rows + blockRows - 1) / blockRows
        let workers = min(max(1, requestedWorkers), matrix.workers, totalBlocks)
        let dim = Vectors.dimension
        let halvesAddr = UInt(bitPattern: matrix.halves)
        let blocksAddr = UInt(bitPattern: matrix.block)
        query.withUnsafeBufferPointer { query in
            let qAddr = UInt(bitPattern: query.baseAddress!)
            scores.withUnsafeMutableBufferPointer { scores in
                let scAddr = UInt(bitPattern: scores.baseAddress!)
                if workers == 1 {
                    var row = 0
                    while row < rows {
                        let count = min(blockRows, rows - row)
                        Vectors.floats(fromHalf: matrix.halves + row * dim, count: count * dim, to: matrix.block)
                        Vectors.scores(of: matrix.block, count: count, query: query.baseAddress!,
                                       into: scores.baseAddress! + row)
                        row += count
                    }
                    return
                }
                // Partition on whole `blockRows` boundaries so every `vDSP_mmul` call receives the exact same
                // batch size regardless of worker count (bit-for-bit identical scores and balanced worker slices).
                let baseBlocks = totalBlocks / workers
                let extraBlocks = totalBlocks % workers
                DispatchQueue.concurrentPerform(iterations: workers) { worker in
                    let firstBlock = worker * baseBlocks + min(worker, extraBlocks)
                    let blockCount = baseBlocks + (worker < extraBlocks ? 1 : 0)
                    let start = firstBlock * blockRows
                    let end = min(rows, start + blockCount * blockRows)
                    guard start < end else { return }
                    let baseHalves = UnsafePointer<Float16>(bitPattern: halvesAddr)!
                    let localBlock = UnsafeMutablePointer<Float>(bitPattern: blocksAddr)! + worker * blockRows * dim
                    let qPtr = UnsafePointer<Float>(bitPattern: qAddr)!
                    let scPtr = UnsafeMutablePointer<Float>(bitPattern: scAddr)!
                    var row = start
                    while row < end {
                        let count = min(blockRows, end - row)
                        Vectors.floats(fromHalf: baseHalves + row * dim, count: count * dim, to: localBlock)
                        Vectors.scores(of: localBlock, count: count, query: qPtr, into: scPtr + row)
                        row += count
                    }
                }
            }
        }
        return scores
    }

    /// Scale parameters for turning raw cosine similarities into query-relative `z` scores without allocating arrays.
    private struct MeaningScale {
        let means: (Double, Double, Double, Double) // none, text, image, audio
        let grandMean: Double
        let deviation: Double

        func mean(for modality: Modality) -> Double {
            switch modality {
            case .none: means.0
            case .text: means.1
            case .image: means.2
            case .audio: means.3
            }
        }

        func z(_ cosine: Float, modality: Modality) -> Double {
            (Double(cosine) - mean(for: modality) - grandMean) / deviation
        }

        func threshold(for modality: Modality, zGate: Double) -> Float {
            // Slight safety margin so Float rounding never drops a borderline Float32→Double hit.
            Float(mean(for: modality) + grandMean + zGate * deviation - 1e-5)
        }
    }

    /// Single-pass Welford computation of per-modality means and overall deviation, zero heap allocations.
    private static func meaningScale(_ scores: [Float], _ modality: [Modality], setsScale: [Bool]?) -> MeaningScale {
        var n0 = 0, n1 = 0, n2 = 0, n3 = 0
        var m0 = 0.0, m1 = 0.0, m2 = 0.0, m3 = 0.0
        var s0 = 0.0, s1 = 0.0, s2 = 0.0, s3 = 0.0
        scores.withUnsafeBufferPointer { sc in
            modality.withUnsafeBufferPointer { md in
                if let setsScale {
                    setsScale.withUnsafeBufferPointer { ss in
                        for row in 0..<sc.count where ss[row] {
                            let x = Double(sc[row])
                            switch md[row] {
                            case .none:
                                n0 += 1; let d = x - m0; m0 += d / Double(n0); s0 += d * (x - m0)
                            case .text:
                                n1 += 1; let d = x - m1; m1 += d / Double(n1); s1 += d * (x - m1)
                            case .image:
                                n2 += 1; let d = x - m2; m2 += d / Double(n2); s2 += d * (x - m2)
                            case .audio:
                                n3 += 1; let d = x - m3; m3 += d / Double(n3); s3 += d * (x - m3)
                            }
                        }
                    }
                } else {
                    for row in 0..<sc.count {
                        let x = Double(sc[row])
                        switch md[row] {
                        case .none:
                            n0 += 1; let d = x - m0; m0 += d / Double(n0); s0 += d * (x - m0)
                        case .text:
                            n1 += 1; let d = x - m1; m1 += d / Double(n1); s1 += d * (x - m1)
                        case .image:
                            n2 += 1; let d = x - m2; m2 += d / Double(n2); s2 += d * (x - m2)
                        case .audio:
                            n3 += 1; let d = x - m3; m3 += d / Double(n3); s3 += d * (x - m3)
                        }
                    }
                }
            }
        }
        let total = n0 + n1 + n2 + n3
        let allSum = Double(n0) * m0 + Double(n1) * m1 + Double(n2) * m2 + Double(n3) * m3
        let all = allSum / Double(max(total, 1))
        let shift0 = n0 >= 20 ? m0 : all
        let shift1 = n1 >= 20 ? m1 : all
        let shift2 = n2 >= 20 ? m2 : all
        let shift3 = n3 >= 20 ? m3 : all
        func centeredSum(_ n: Int, _ m: Double, _ shift: Double) -> Double { Double(n) * (m - shift) }
        func centeredSS(_ n: Int, _ m: Double, _ s: Double, _ shift: Double) -> Double {
            let d = m - shift
            return s + Double(n) * d * d
        }
        let cSum = centeredSum(n0, m0, shift0) + centeredSum(n1, m1, shift1)
            + centeredSum(n2, m2, shift2) + centeredSum(n3, m3, shift3)
        let grandMean = cSum / Double(max(total, 1))
        let cSS = centeredSS(n0, m0, s0, shift0) + centeredSS(n1, m1, s1, shift1)
            + centeredSS(n2, m2, s2, shift2) + centeredSS(n3, m3, s3, shift3)
        let variance = max(0.0, cSS / Double(max(total, 1)) - grandMean * grandMean)
        return MeaningScale(means: (shift0, shift1, shift2, shift3), grandMean: grandMean,
                            deviation: max(variance.squareRoot(), 0.02))
    }

    /// This query's meaning scores: each vector's cosine similarity minus the average of its modality (text, image and
    /// audio vectors can sit at slightly different levels for the same query), in standard deviations of all of them
    /// together. Within a modality that's the model's own order. Scaling each modality by its own deviation instead
    /// inflated the narrow ones and buried PDF pages under pictures (2026-10-08, on the three evals: 91 → 94 of 105
    /// queries with the right answer first).
    ///
    /// The scale (the averages and the deviation) comes from the vectors in `setsScale` (all by default): `search` leaves
    /// out the later pages of long files, which are scored on it but don't move it. A book's hundreds of pages pulled the
    /// text average down for every query, and documents rose over screenshots everywhere (2026-10-09, the testbed's long
    /// files finished: real eval 24 → 22 of 26 first; 24 with the scale kept).
    static func meaning(_ scores: [Float], _ modality: [Modality], setsScale: [Bool]? = nil) -> [Double] {
        let means = modalityMeans(scores, modality, setsScale: setsScale)
        let centered = zip(scores, modality).map { Double($0) - means[$1, default: 0] }
        var count = 0.0, sum = 0.0
        for row in centered.indices where setsScale?[row] ?? true {
            count += 1
            sum += centered[row]
        }
        let mean = sum / max(count, 1)
        var squares = 0.0
        for row in centered.indices where setsScale?[row] ?? true {
            squares += (centered[row] - mean) * (centered[row] - mean)
        }
        let deviation = max((squares / max(count, 1)).squareRoot(), 0.02)
        return centered.map { ($0 - mean) / deviation }
    }

    /// The average score of each modality for this query. Small groups (< 20 vectors) take the average of all.
    static func modalityMeans(_ scores: [Float], _ modality: [Modality], setsScale: [Bool]? = nil) -> [Modality: Double] {
        var sum: [Modality: Double] = [:], count: [Modality: Int] = [:]
        for row in scores.indices where setsScale?[row] ?? true {
            sum[modality[row], default: 0] += Double(scores[row])
            count[modality[row], default: 0] += 1
        }
        let all = sum.values.reduce(0, +) / Double(max(count.values.reduce(0, +), 1))
        var out: [Modality: Double] = [:]
        for modality in Modality.allCases {
            if let n = count[modality], n >= 20 {
                out[modality] = sum[modality]! / Double(n)
            } else {
                out[modality] = all
            }
        }
        return out
    }

    /// The text of a page, a document's passage or a screenshot's OCR, as it's written: the preview shows the part of a
    /// document that matched.
    public func text(ofSegment id: Int64) throws -> String? {
        var text: String?
        try store.db.query("SELECT coalesce(original, body) FROM fts WHERE rowid = ?", [.int(id)]) { text = $0.text(0) }
        return text
    }

    /// (The Windows and Linux app's previews keep the same list in shell/ui/results.js.)
    static let stopwords: Set<String> = [
        "a", "an", "the", "of", "in", "on", "at", "to", "for", "with", "and", "or", "my", "me", "that", "this",
        "these", "those", "from", "about", "where", "what", "which", "who", "when", "is", "was", "are", "were", "be",
        "it", "its", "some", "any", "find", "show", "file", "files", "photo", "photos", "picture", "image", "images",
        "screenshot", "screenshots", "video", "videos", "pdf", "document", "documents", "recording",
        // Bengali and Arabic (normalized, as `terms` sees them)
        "এবং", "ও", "এই", "সেই", "একটি", "আমার", "থেকে", "জন্য", "সাথে", "মধ্যে", "কোথায়", "কোন", "কী", "কি", "যে",
        "ছবি", "স্ক্রিনশট", "ভিডিও", "ফাইল", "পিডিএফ",
        "في", "من", "على", "الى", "عن", "مع", "هذا", "هذه", "ذلك", "التي", "الذي", "اين", "ما",
        "صورة", "صور", "لقطة", "شاشة", "فيديو", "ملف", "مستند",
    ]

    /// The content words of a query, normalized as keyword search keeps its text (`SearchText`). Kind words
    /// ("screenshot", "video") and stopwords are dropped: they describe what to look for, not what's in it. Words of
    /// two letters or more and single CJK characters count; a Bengali letter with its vowel sign ("মা") is two.
    public static func terms(_ text: String) -> [String] {
        var seen = Set<String>()
        return SearchText.normalized(text).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { word in
                guard let first = word.unicodeScalars.first else { return false }
                return (Script.isCJK(first.value) || word.unicodeScalars.count >= 2)
                    && !stopwords.contains(word) && seen.insert(word).inserted
            }
    }

    /// FTS5 patterns for the query's words: quoted, and as prefixes for the last word while it's being typed and for
    /// words of languages that attach endings (`SearchText.inflects`). `search` makes a word that's in no file a
    /// prefix too.
    static func patterns(_ terms: [String], prefixLast: Bool) -> [String] {
        terms.enumerated().map { index, term in
            let prefix = (prefixLast && index == terms.count - 1) || SearchText.inflects(term)
            let suffix = prefix ? "*" : ""
            let legacy = "\"\(term)\"" + suffix
            guard term.unicodeScalars.contains(where: { Script.isCJK($0.value) }) else { return legacy }
            // One coverage vote per phrase. Keep the original token for pre-existing indexes.
            let phrase = SearchText.keywordTokens(term)
            return phrase == term ? legacy : "\"\(phrase)\"" + suffix + " OR " + legacy
        }
    }

    /// Whether keyword search finds `pattern` in any file.
    private func isIndexed(_ pattern: String) throws -> Bool {
        var found = false
        try store.db.query("SELECT 1 FROM fts WHERE fts MATCH ? LIMIT 1", [.text(pattern)]) { _ in found = true }
        return found
    }

    /// The query's words as an FTS5 OR-query.
    public static func ftsQuery(_ text: String, prefixLast: Bool = false) -> String? {
        let words = terms(text)
        guard !words.isEmpty else { return nil }
        return patterns(words, prefixLast: prefixLast).joined(separator: " OR ")
    }

    static let kindWords: [String: FileKind] = [
        "screenshot": .screenshot, "screenshots": .screenshot, "photo": .image, "photos": .image, "picture": .image,
        "pictures": .image, "image": .image, "images": .image, "pdf": .pdf, "pdfs": .pdf, "paper": .pdf,
        "papers": .pdf, "document": .doc, "documents": .doc, "note": .doc, "notes": .doc, "video": .video,
        "videos": .video, "clip": .video, "movie": .video, "audio": .audio, "song": .audio, "podcast": .audio,
        "voice": .audio, "sound": .audio,
        "স্ক্রিনশট": .screenshot, "ছবি": .image, "পিডিএফ": .pdf, "নোট": .doc, "ভিডিও": .video, "অডিও": .audio,
        "গান": .audio, "রেকর্ডিং": .audio,
        "لقطة": .screenshot, "صورة": .image, "صور": .image, "مستند": .doc, "ملاحظات": .doc, "فيديو": .video,
        "مقطع": .video, "صوت": .audio, "تسجيل": .audio, "اغنية": .audio,
    ]

    /// Kinds the query asks for ("…in a video", "screenshot of…", "ভিডিওতে"): a soft boost, not a filter. Bengali
    /// attaches case endings, so a Bengali kind word also counts at the start of a longer word.
    static func kindHints(_ text: String) -> Set<FileKind> {
        Set(SearchText.normalized(text).lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .compactMap { word in
                kindWords[word] ?? kindWords.first { key, _ in
                    SearchText.inflects(key) && key.unicodeScalars.count >= 3 && word.hasPrefix(key)
                }?.value
            })
    }
}
