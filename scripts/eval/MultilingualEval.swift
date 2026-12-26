import DigUpKit
import Foundation

// Deterministic synthetic multilingual / CJK + English keyword/FTS5 and SearchText evaluation runner.
// Uses an isolated temporary SQLite index; never touches real DigUp/Truffly data or downloads models.

struct Corpus: Decodable {
    struct Doc: Decodable {
        let id: String
        let path: String
        let kind: String
        let segment: String
        let loc: Double?
        let text: String?
    }
    struct Query: Decodable {
        let q: String
        let expect: [String]
        let tag: String
    }
    struct HighlightCase: Decodable {
        let id: String
        let text: String
        let term: String
        let expectMatches: [String]
        let expectSnippetContains: String?
        let category: String
    }
    struct ProseCase: Decodable {
        let text: String
        let expectHasWords: Bool
        let expectHasProse: Bool
        let category: String
    }
    struct SnippetLengthCase: Decodable {
        let id: String
        let text: String
        let terms: [String]
        let maxChars: Int
    }
    struct LandmarkCase: Decodable {
        let id: String
        let page: Int
        let texts: [String]
        let words: [String]
        let expect: String?
    }

    let version: Int
    let description: String
    let documents: [Doc]
    let queries: [Query]
    let highlightCases: [HighlightCase]
    let proseCases: [ProseCase]
    let snippetLengthCases: [SnippetLengthCase]
    let landmarkCases: [LandmarkCase]
}

struct TagMetrics: Encodable {
    let tag: String
    let n: Int
    let rAt1: Double
    let rAt5: Double
    let rAt10: Double
    let mrr: Double
}

struct EvalReport: Encodable {
    struct QueryResult: Encodable {
        let tag: String
        let query: String
        let rank: Int?
        let topPath: String?
        let topExcerpt: String?
        let ftsQuery: String?
    }
    struct CheckResult: Encodable {
        let id: String
        let category: String
        let passed: Bool
        let actual: String
        let expected: String
    }
    let corpusVersion: Int
    let documentCount: Int
    let queryCount: Int
    let byTag: [TagMetrics]
    let overall: TagMetrics
    let queries: [QueryResult]
    let highlightPassed: Int
    let highlightTotal: Int
    let highlights: [CheckResult]
    let prosePassed: Int
    let proseTotal: Int
    let proseChecks: [CheckResult]
    let snippetLengthPassed: Int
    let snippetLengthTotal: Int
    let snippetLengthChecks: [CheckResult]
    let landmarkPassed: Int
    let landmarkTotal: Int
    let landmarkChecks: [CheckResult]
}

func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
}

func lpad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
}

func runEval() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    var corpusPath = "scripts/eval/multilingual_corpus.json"
    var jsonOutPath: String?
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--corpus" where i + 1 < args.count:
            corpusPath = args[i + 1]
            i += 2
        case "--out" where i + 1 < args.count:
            jsonOutPath = args[i + 1]
            i += 2
        default:
            fputs("Usage: multilingual-eval [--corpus path.json] [--out report.json]\n", stderr)
            exit(2)
        }
    }

    let corpusURL = URL(fileURLWithPath: corpusPath)
    let corpus = try JSONDecoder().decode(Corpus.self, from: Data(contentsOf: corpusURL))

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("TrufflyMultilingualEval-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = try IndexStore(directory: tempDir)
    var pathByID: [String: String] = [:]
    for (idx, doc) in corpus.documents.enumerated() {
        guard let kind = FileKind(rawValue: doc.kind),
              let segKind = SegmentKind(rawValue: doc.segment) else {
            fputs("Invalid kind or segment for doc \(doc.id)\n", stderr)
            exit(1)
        }
        let candidate = Candidate(
            path: doc.path,
            kind: kind,
            size: Int64(max(1, doc.text?.utf8.count ?? 1)),
            mtime: 1_700_000_000 + Double(idx),
            inode: UInt64(idx + 1),
            device: 1
        )
        let fileID = try store.insert(candidate)
        pathByID[doc.id] = doc.path
        if segKind != .name, let text = doc.text {
            try store.addSegment(
                file: fileID,
                kind: segKind,
                modality: .text,
                loc: doc.loc,
                text: text
            )
        }
        try store.finish(fileID, state: "done")
    }

    let searcher = try Searcher(store: store, loadVectors: false)

    // 1. Keyword / FTS5 retrieval metrics
    typealias Tally = (n: Int, at1: Int, at5: Int, at10: Int, mrr: Double)
    var tallies: [String: Tally] = [:]
    var totalTally: Tally = (0, 0, 0, 0, 0)
    var queryResults: [EvalReport.QueryResult] = []

    print("=== Keyword / FTS5 Retrieval Eval (no model, user_version = 5) ===")
    var searchSeconds = 0.0
    for query in corpus.queries {
        let start = ProcessInfo.processInfo.systemUptime
        let hits = try searcher.search(query.q, queryVector: nil, limit: 10)
        searchSeconds += ProcessInfo.processInfo.systemUptime - start
        let expectedPaths = Set(query.expect.compactMap { pathByID[$0] })
        let rank = hits.firstIndex { expectedPaths.contains($0.path) }.map { $0 + 1 }

        var t = tallies[query.tag] ?? (0, 0, 0, 0, 0)
        t.n += 1
        totalTally.n += 1
        if let rank {
            if rank <= 1 { t.at1 += 1; totalTally.at1 += 1 }
            if rank <= 5 { t.at5 += 1; totalTally.at5 += 1 }
            if rank <= 10 { t.at10 += 1; totalTally.at10 += 1 }
            let rr = 1.0 / Double(rank)
            t.mrr += rr
            totalTally.mrr += rr
        }
        tallies[query.tag] = t

        let top = hits.first
        queryResults.append(.init(
            tag: query.tag,
            query: query.q,
            rank: rank,
            topPath: top?.path,
            topExcerpt: top?.excerpt,
            ftsQuery: Searcher.ftsQuery(query.q)
        ))
        let rankLabel = rank.map { lpad("#\($0)", 4) } ?? "miss"
        let topName = top.map { ($0.path as NSString).lastPathComponent } ?? "-"
        print("\(rankLabel)  \(pad(query.tag, 14))  \(query.q)  ->  \(topName)")
    }

    func metrics(_ tag: String, _ t: Tally) -> TagMetrics {
        let d = Double(max(1, t.n))
        return TagMetrics(
            tag: tag,
            n: t.n,
            rAt1: Double(t.at1) / d,
            rAt5: Double(t.at5) / d,
            rAt10: Double(t.at10) / d,
            mrr: t.mrr / d
        )
    }

    let tagRows = tallies.keys.sorted().map { metrics($0, tallies[$0]!) }
    let overall = metrics("ALL", totalTally)

    print("")
    print("\(pad("tag", 15)) \(lpad("n", 3))  \(lpad("R@1", 5))  \(lpad("R@5", 5))  \(lpad("R@10", 5))  \(lpad("MRR", 5))")
    for row in tagRows + [overall] {
        print(String(format: "%@ %@  %5.2f  %5.2f  %5.2f  %5.2f",
                     pad(row.tag, 15), lpad("\(row.n)", 3), row.rAt1, row.rAt5, row.rAt10, row.mrr))
    }

    // 2. SearchText.matches + SearchText.snippet highlight checks
    print(String(format: "Search time for %d queries (ms) %.3f", corpus.queries.count, searchSeconds * 1000))
    print("\n=== SearchText Highlight & Snippet Checks ===")
    var highlightChecks: [EvalReport.CheckResult] = []
    for c in corpus.highlightCases {
        let matches = SearchText.matches(of: c.term, in: c.text).map { String(c.text[$0]) }
        let snippet = SearchText.snippet(c.text, terms: [c.term])
        let matchesOK = matches == c.expectMatches
        let snippetOK: Bool
        if let expectedSub = c.expectSnippetContains {
            snippetOK = snippet?.contains(expectedSub) == true
        } else {
            snippetOK = snippet == nil
        }
        let passed = matchesOK && snippetOK
        highlightChecks.append(.init(
            id: c.id,
            category: c.category,
            passed: passed,
            actual: "matches=\(matches) snippet=\(snippet ?? "nil")",
            expected: "matches=\(c.expectMatches) snippetContains=\(c.expectSnippetContains ?? "nil")"
        ))
        print("\(passed ? "PASS" : "FAIL")  \(pad(c.id, 28))  matches=\(matches)  snippet=\(snippet ?? "nil")")
    }

    // 3. SearchText.hasWords / hasProse checks
    print("\n=== SearchText hasWords / hasProse Checks ===")
    var proseChecks: [EvalReport.CheckResult] = []
    for (idx, c) in corpus.proseCases.enumerated() {
        let w = SearchText.hasWords(c.text)
        let p = SearchText.hasProse(c.text)
        let passed = (w == c.expectHasWords) && (p == c.expectHasProse)
        proseChecks.append(.init(
            id: "prose-\(idx + 1)",
            category: c.category,
            passed: passed,
            actual: "hasWords=\(w) hasProse=\(p)",
            expected: "hasWords=\(c.expectHasWords) hasProse=\(c.expectHasProse)"
        ))
        print("\(passed ? "PASS" : "FAIL")  \(pad(c.category, 14))  hasWords=\(w) hasProse=\(p)  \(c.text)")
    }

    // 4. Snippet bounding check for long continuous CJK text
    print("\n=== SearchText Snippet Bounding Checks ===")
    var snippetLenChecks: [EvalReport.CheckResult] = []
    for c in corpus.snippetLengthCases {
        let snippet = SearchText.snippet(c.text, terms: c.terms)
        let len = snippet?.count ?? -1
        let passed = snippet != nil && snippet!.contains("«") && len <= c.maxChars
        snippetLenChecks.append(.init(
            id: c.id,
            category: "snippet-length",
            passed: passed,
            actual: "len=\(len) snippet=\(snippet ?? "nil")",
            expected: "len<=\(c.maxChars) with «» highlight"
        ))
        print("\(passed ? "PASS" : "FAIL")  \(c.id)  len=\(len)/\(c.maxChars)  snippet=\(snippet ?? "nil")")
    }

    // 5. Landmark.find checks
    print("\n=== Landmark.find CJK Checks ===")
    var landmarkChecks: [EvalReport.CheckResult] = []
    for c in corpus.landmarkCases {
        let actual = Landmark.find(page: c.page, texts: c.texts, words: c.words)
        let passed = actual == c.expect
        landmarkChecks.append(.init(
            id: c.id,
            category: "landmark",
            passed: passed,
            actual: actual ?? "nil",
            expected: c.expect ?? "nil"
        ))
        print("\(passed ? "PASS" : "FAIL")  \(pad(c.id, 30))  actual=\(actual ?? "nil")  expect=\(c.expect ?? "nil")")
    }

    let report = EvalReport(
        corpusVersion: corpus.version,
        documentCount: corpus.documents.count,
        queryCount: corpus.queries.count,
        byTag: tagRows,
        overall: overall,
        queries: queryResults,
        highlightPassed: highlightChecks.filter(\.passed).count,
        highlightTotal: highlightChecks.count,
        highlights: highlightChecks,
        prosePassed: proseChecks.filter(\.passed).count,
        proseTotal: proseChecks.count,
        proseChecks: proseChecks,
        snippetLengthPassed: snippetLenChecks.filter(\.passed).count,
        snippetLengthTotal: snippetLenChecks.count,
        snippetLengthChecks: snippetLenChecks,
        landmarkPassed: landmarkChecks.filter(\.passed).count,
        landmarkTotal: landmarkChecks.count,
        landmarkChecks: landmarkChecks
    )

    print("\nSummary:")
    print(String(format: "  Keyword FTS5: R@1=%.2f R@5=%.2f R@10=%.2f MRR=%.2f (%d queries)",
                 overall.rAt1, overall.rAt5, overall.rAt10, overall.mrr, overall.n))
    print("  Highlights:   \(report.highlightPassed)/\(report.highlightTotal)")
    print("  hasProse:     \(report.prosePassed)/\(report.proseTotal)")
    print("  SnippetLen:   \(report.snippetLengthPassed)/\(report.snippetLengthTotal)")
    print("  Landmark:     \(report.landmarkPassed)/\(report.landmarkTotal)")

    if let jsonOutPath {
        let outURL = URL(fileURLWithPath: jsonOutPath)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: outURL)
        print("  JSON report:  \(jsonOutPath)")
    }
}

do {
    try runEval()
} catch {
    fputs("error: \(error)\n", stderr)
    exit(1)
}
