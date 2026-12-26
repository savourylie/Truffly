#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing
@testable import DigUpKit
#if os(Windows)
import WinSDK
#endif

@Suite struct IndexStoreTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func file(_ path: String, inode: UInt64) -> Candidate {
        Candidate(path: path, kind: .image, size: 10, mtime: 1, inode: inode, device: 1)
    }

    @Test func anInnerTransactionsFailureLeavesTheOuterOne() throws {
        struct Oops: Error {}
        let store = try IndexStore(directory: folder)
        try store.db.transaction {
            try store.insert(file(folder.appendingPathComponent("a.txt").path, inode: 1))
            #expect(throws: Oops.self) {
                try store.db.transaction {
                    try store.insert(file(folder.appendingPathComponent("b.txt").path, inode: 2))
                    throw Oops()
                }
            }
            try store.insert(file(folder.appendingPathComponent("c.txt").path, inode: 3))
        }
        let names = try store.files(under: [folder.path]).map { ($0.path as NSString).lastPathComponent }.sorted()
        #expect(names == ["a.txt", "c.txt"])
    }

    @Test func pruneKeepsOnlyChosenFolders() throws {
        let store = try IndexStore(directory: folder)
        try store.insert(file("/a/x.png", inode: 1))
        try store.insert(file("/a/sub/y.png", inode: 2))
        try store.insert(file("/ab/z.png", inode: 3))   // a sibling whose name starts like "/a", not inside it
        try store.insert(file("/b/w.png", inode: 4))
        #expect(try store.prune(keepingUnder: ["/a"]) == 2)
        #expect(try store.files(under: ["/a"]).count == 2)
        #expect(try store.files(under: ["/ab", "/b"]).isEmpty)
        var keywordRows = 0
        try store.db.query("SELECT COUNT(*) FROM fts") { keywordRows = Int($0.int(0)) }
        #expect(keywordRows == 2)   // the pruned files' names left keyword search too
        #expect(try store.prune(keepingUnder: []) == 2)
    }

    @Test func scopeLimitsWhatIsWaiting() throws {
        let store = try IndexStore(directory: folder)
        try store.insert(file("/a/x.png", inode: 1))
        try store.insert(file("/drive/y.png", inode: 2))   // on a drive that's unplugged
        store.scope = ["/a"]
        #expect(try store.pendingCount() == 1)
        #expect(try store.pending(limit: nil).map(\.path) == ["/a/x.png"])
        #expect(try store.counts().byKindAndState["image"]?["pending"] == 1)
        store.scope = []
        #expect(try store.pendingCount() == 0)
        store.scope = nil
        #expect(try store.pendingCount() == 2)
    }

    @Test func aFileTheHelperStoppedOnIsNotReadAgain() throws {
        let store = try IndexStore(directory: folder)
        try store.insert(file("/a/stuck.pdf", inode: 1))
        let book = try store.insert(file("/a/book.pdf", inode: 2))
        try store.finish(book, state: "partial", info: ["read_to": "30", "read_end": "463"])
        #expect(try store.markStopped("/a/stuck.pdf", why: "took more than 15 minutes to read"))
        #expect(try store.markStopped("/a/book.pdf", why: "took more than 15 minutes to read"))
        #expect(try !store.markStopped("/a/gone.pdf", why: "took more than 15 minutes to read"))
        #expect(try store.pendingCount() == 0)
        #expect(try store.unfinishedCount().files == 0)   // the book keeps its first pages and isn't finished again
        let states = Dictionary(uniqueKeysWithValues: try store.files(under: ["/a"]).map { ($0.path, $0.state) })
        #expect(states == ["/a/stuck.pdf": "failed", "/a/book.pdf": "done"])
    }

    #if canImport(AppKit)
    @Test func picturesThatCouldntBeReadAreReadOnceMore() throws {
        // An SVG skipped by an older DigUp as "small image 0×0" (ImageIO couldn't open it): AppKit draws it now.
        let store = try IndexStore(directory: folder)
        let svg = try store.insert(file("/a/chart.svg", inode: 1))
        try store.finish(svg, state: "skipped", detail: "small image 0×0")
        let icon = try store.insert(file("/a/icon.png", inode: 2))
        try store.finish(icon, state: "skipped", detail: "small image 160×160")   // small, and rightly skipped
        #expect(try store.readAgainOnce() == 1)
        #expect(try store.pending(limit: nil).map(\.path) == ["/a/chart.svg"])
        #expect(try store.readAgainOnce() == 0)
    }
    #endif

    @Test func modelFileHashesStreamInPieces() throws {
        let small = folder.appendingPathComponent("abc")
        try Data("abc".utf8).write(to: small)
        #expect(try ModelFiles.sha256(of: small) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        // Bigger than one 8 MB piece.
        let bytes = Data((0..<(9 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let big = folder.appendingPathComponent("big")
        try bytes.write(to: big)
        let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(try ModelFiles.sha256(of: big) == expected)
    }

    @Test func missingModelFilesInDownloadOrder() throws {
        #expect(ModelFiles.missing(in: folder) == [ModelFiles.text, ModelFiles.media])
        FileManager.default.createFile(atPath: folder.appendingPathComponent(ModelFiles.text.name).path, contents: nil)
        #expect(ModelFiles.missing(in: folder) == [ModelFiles.media])
        #expect(ModelFiles.totalBytes == 864_676_480)
    }

    @Test func modelFilesComeFromTheHuggingFaceCacheWhenThere() throws {
        // As `hf download` leaves them: snapshots/<revision>/<name> → a blob. Sparse, so no disk is used.
        let hub = folder.appendingPathComponent("hub")
        let snapshot = hub.appendingPathComponent("models--ggml-org--embeddinggemma-2-GGUF/snapshots/\(ModelFiles.revision)")
        let blobs = hub.appendingPathComponent("models--ggml-org--embeddinggemma-2-GGUF/blobs")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        let blob = blobs.appendingPathComponent("2188ac1d")
        FileManager.default.createFile(atPath: blob.path, contents: nil)
        try FileHandle(forWritingTo: blob).truncate(atOffset: UInt64(ModelFiles.text.bytes))
        try FileManager.default.createSymbolicLink(at: snapshot.appendingPathComponent(ModelFiles.text.name),
                                                   withDestinationURL: blob)
        setEnvironment("HF_HUB_CACHE", hub.path)
        defer { setEnvironment("HF_HUB_CACHE", nil) }
        #expect(ModelFiles.cachedCopy(of: ModelFiles.text)?.lastPathComponent == "2188ac1d")
        #expect(ModelFiles.cachedCopy(of: ModelFiles.media) == nil)   // not there
        try FileHandle(forWritingTo: blob).truncate(atOffset: 10)
        #expect(ModelFiles.cachedCopy(of: ModelFiles.text) == nil)    // not whole
    }

    @Test func syncKeepsTheRowsOfAFolderThatWentAway() throws {
        // The real path (/private/var/…), as the crawler reports it; resolvingSymlinksInPath() would drop "/private".
        let base = URL(fileURLWithPath: FolderSelection.realPath(folder.path))
        let drive = base.appendingPathComponent("drive")
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        try Data("notes from the trip".utf8).write(to: drive.appendingPathComponent("notes.txt"))
        let store = try IndexStore(directory: base.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions(),
                                  makeEmbedder: { throw WorkerError.notFound("no model needed to sync") })
        #expect(try indexer.sync([drive]).added == 1)
        try FileManager.default.moveItem(at: drive, to: base.appendingPathComponent("ejected"))
        #expect(try indexer.sync([drive]).removed == 0)   // an ejected drive is not "everything deleted"
        #expect(try store.files(under: [drive.path]).count == 1)
    }

    @Test func syncFindsTheRowsOfAFolderSpelledAnotherWay() throws {
        // The walk stores paths as the disk spells them, and on a Mac these folders are chosen spelled otherwise twice
        // over: under /var where the disk says /private/var (the temporary folder), and with a name the disk keeps
        // precomposed that `standardizedFileURL` decomposes (Google Drive's "내 드라이브", "Café"). Looking their rows up
        // by that spelling found none, so the second sync took every file for new: "UNIQUE constraint failed".
        let store = try IndexStore(directory: folder.appendingPathComponent("index"))
        let indexer = try Indexer(store: store, options: IndexOptions(),
                                  makeEmbedder: { throw WorkerError.notFound("no model needed to sync") })
        var chosen: [URL] = []
        for name in ["내 드라이브", "Café"] {
            let onDisk = folder.path + "/" + name.precomposedStringWithCanonicalMapping
            #if os(Windows)
            try FileManager.default.createDirectory(atPath: onDisk, withIntermediateDirectories: false)
            #else
            #expect(mkdir(onDisk, 0o755) == 0)   // FileManager would decompose the name
            #endif
            try Data("notes from the trip".utf8).write(to: URL(fileURLWithPath: onDisk + "/notes.txt"))
            chosen.append(URL(fileURLWithPath: onDisk).standardizedFileURL)
        }
        #expect(try indexer.sync(chosen).added == 2)
        let again = try indexer.sync(chosen)
        #expect(again.added == 0 && again.unchanged == 2)
        #expect(try store.files(under: chosen.map(\.path)).count == 2)
        store.scope = chosen.map(\.path)
        #expect(try store.pendingCount() == 2)
        #expect(try store.prune(keepingUnder: chosen.map(\.path)) == 0)
    }

    @Test func searcherReloadIfChangedAndLazyKinds() throws {
        let indexDir = folder.appendingPathComponent("lazy-index")
        let store = try IndexStore(directory: indexDir)
        let pdfID = try store.insert(Candidate(path: "/docs/budget.pdf", kind: .pdf, size: 100, mtime: 1, inode: 10, device: 1))
        let imgID = try store.insert(Candidate(path: "/photos/budget.jpg", kind: .image, size: 100, mtime: 1, inode: 11, device: 1))
        var vec = [Float](repeating: 0, count: Vectors.dimension)
        vec[0] = 1
        try store.addSegment(file: pdfID, kind: .page, modality: .text, loc: 1, excerpt: "budget report",
                             text: "budget report", vector: vec)
        try store.addSegment(file: imgID, kind: .image, modality: .image, vector: vec)
        try store.finish(pdfID, state: "done")
        try store.finish(imgID, state: "done")

        let searcher = try Searcher(store: store, loadVectors: false)
        #expect(!searcher.vectorsLoaded)

        // Keyword search with vectors unloaded still filters by kind and applies kindHints boost.
        let filtered = try searcher.search("budget", queryVector: nil, kinds: [.pdf])
        #expect(filtered.map(\.path) == ["/docs/budget.pdf"])
        let hinted = try searcher.search("pdf budget", queryVector: nil)
        #expect(hinted.first?.path == "/docs/budget.pdf")

        // First reloadIfChanged loads vectors; immediate repeat is a no-op.
        #expect(try searcher.reloadIfChanged())
        #expect(searcher.vectorsLoaded)
        #expect(searcher.vectorCount == 2)
        #expect(try !searcher.reloadIfChanged())

        // Same-connection write triggers reload.
        let docID = try store.insert(Candidate(path: "/docs/notes.md", kind: .doc, size: 50, mtime: 1, inode: 12, device: 1))
        try store.addSegment(file: docID, kind: .chunk, modality: .text, loc: 1, excerpt: "notes", text: "notes", vector: vec)
        try store.finish(docID, state: "done")
        #expect(try searcher.reloadIfChanged())
        #expect(searcher.vectorCount == 3)

        // Cross-connection write triggers reload via PRAGMA data_version.
        let writer = try IndexStore(directory: indexDir)
        let extraID = try writer.insert(Candidate(path: "/docs/extra.md", kind: .doc, size: 50, mtime: 1, inode: 13, device: 1))
        try writer.addSegment(file: extraID, kind: .chunk, modality: .text, loc: 1, excerpt: "extra", text: "extra", vector: vec)
        try writer.finish(extraID, state: "done")
        #expect(try searcher.reloadIfChanged())
        #expect(searcher.vectorCount == 4)

        // After releaseVectors(), keyword search continues working with lazy kind lookups.
        searcher.releaseVectors()
        #expect(!searcher.vectorsLoaded)
        let afterRelease = try searcher.search("budget", queryVector: nil, kinds: [.image])
        #expect(afterRelease.map(\.path) == ["/photos/budget.jpg"])
    }

    @Test func vectorPartialIndexAndCloudScanPlan() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("plans"))
        var countPlan: [String] = []
        try store.db.query("EXPLAIN QUERY PLAN SELECT COUNT(*) FROM segments WHERE vec IS NOT NULL") {
            countPlan.append($0.text(3) ?? "")
        }
        #expect(countPlan.contains { $0.contains("segments_vec") })

        // Verify unary + prevents files_state + temp B-tree sort flip at scale.
        var scanPlan: [String] = []
        try store.db.query("""
            EXPLAIN QUERY PLAN SELECT \(IndexStore.fileColumns) FROM files WHERE id>? AND +state='done'
            AND +kind IN ('image','screenshot','video','pdf') AND size<=? ORDER BY id LIMIT 256
            """, [.int(0), .int(IndexOptions().maxCloudBytes)]) {
            scanPlan.append($0.text(3) ?? "")
        }
        #expect(scanPlan.contains { $0.contains("INTEGER PRIMARY KEY") })
        #expect(!scanPlan.contains { $0.contains("TEMP B-TREE") })
    }

    @Test func indexerRunStreamsAcrossPageBoundary() throws {
        let docs = folder.appendingPathComponent("many-docs")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let count = 520
        for i in 0..<count {
            try Data("short document number \(i) with searchable words here".utf8)
                .write(to: docs.appendingPathComponent("doc_\(i).txt"))
        }
        let store = try IndexStore(directory: folder.appendingPathComponent("many-index"))
        let indexer = try Indexer(store: store, options: IndexOptions()) { FakeEmbedder() }
        let sync = try indexer.sync([docs])
        #expect(sync.added == count)

        var seenTotals = Set<Int>()
        var lastDone = 0
        let partial = try indexer.run(limit: 515, onEvent: { event in
            seenTotals.insert(event.total)
            lastDone = event.done
        })
        #expect(partial["done"] == 515)
        #expect(lastDone == 515)
        #expect(seenTotals == [515])
        #expect(try store.pendingCount() == 5)

        let rest = try indexer.run()
        #expect(rest["done"] == 5)
        #expect(try store.pendingCount() == 0)
    }

    @Test func structuredSearchFiltersBeforePostingAndResultLimits() throws {
        let store = try IndexStore(directory: folder.appendingPathComponent("filters"))
        for i in 1...3 {
            let id = try store.insert(Candidate(path: "/fixtures/\(i).md", kind: .doc, size: Int64(i),
                                                mtime: Double(i), inode: UInt64(i), device: 1))
            for _ in 0..<(i == 1 ? 1001 : 1) {
                try store.addSegment(file: id, kind: .chunk, modality: .text, text: i == 1 ? "budget" : "budget plan")
            }
            if i == 3 {
                try store.addSegment(file: id, kind: .chunk, modality: .text, text: "Internal Draft")
            }
            try store.finish(id, state: "done")
        }
        let searcher = try Searcher(store: store, loadVectors: false)
        let filters = #"kind:doc size:>=2 in:/fixtures -"internal draft""#
        let result = try searcher.searchWithCounts("budget " + filters, queryVector: nil, limit: 1)
        #expect(result.hits.map(\.path) == ["/fixtures/2.md"])
        #expect(result.counts == [.doc: 1])
        let browse = try searcher.searchWithCounts(filters, queryVector: [1])
        #expect(browse.hits.map(\.path) == ["/fixtures/2.md"])
        #expect(browse.counts == [.doc: 1])
        #expect(!searcher.vectorsLoaded)
        #expect(try searcher.search("kind:doc", queryVector: nil, limit: 1).first?.path == "/fixtures/3.md")
        #expect(try searcher.search(filters, queryVector: nil, kinds: [.pdf]).isEmpty)
    }

    @Test func searchWithCountsMatchesSeparateSearchesAndExactCoverage() throws {
        let indexDir = folder.appendingPathComponent("counts-index")
        let store = try IndexStore(directory: indexDir)
        let dim = Vectors.dimension
        func unit(_ first: Float, _ second: Float) -> [Float] {
            var v = [Float](repeating: 0, count: dim)
            v[0] = first; v[1] = second
            let n = (v[0] * v[0] + v[1] * v[1]).squareRoot()
            v[0] /= n; v[1] /= n
            return v
        }
        // Populate >= 25 text vectors and 2 image vectors to exercise modality means and small-group fallback.
        let query = unit(1, 0)
        for i in 0..<25 {
            let id = try store.insert(Candidate(path: "/docs/doc_\(i).pdf", kind: .pdf, size: 100, mtime: Double(i),
                                                inode: UInt64(100 + i), device: 1))
            let body: String
            let vec: [Float]
            if i == 0 {
                body = "quarterly budget report summary"
                vec = unit(0.95, 0.3)
            } else if i == 1 {
                body = "budget running notes" // Porter stemming test: "running" matches "run"
                vec = unit(0.55, 0.83)
            } else {
                body = "misc filler entry \(i)"
                vec = unit(0.05, 0.99)
            }
            try store.addSegment(file: id, kind: .page, modality: .text, loc: 1, excerpt: body, text: body, vector: vec)
            try store.finish(id, state: "done")
        }
        let imgID = try store.insert(Candidate(path: "/photos/budget.jpg", kind: .image, size: 100, mtime: 50,
                                               inode: 500, device: 1))
        try store.addSegment(file: imgID, kind: .image, modality: .image, vector: unit(0.99, 0.1))
        try store.finish(imgID, state: "done")
        let noteID = try store.insert(Candidate(path: "/notes/quarterly.md", kind: .doc, size: 100, mtime: 60,
                                                inode: 501, device: 1))
        try store.addSegment(file: noteID, kind: .chunk, modality: .text, loc: 1, excerpt: "quarterly budget",
                             text: "quarterly budget", vector: unit(0.35, 0.93))
        try store.finish(noteID, state: "done")

        let searcher = try Searcher(store: store, loadVectors: false)
        let snapshot = try Searcher.loadSnapshot(directory: indexDir)
        searcher.apply(snapshot)
        #expect(searcher.vectorsLoaded)
        #expect(searcher.vectorCount == 27)

        // Compare searchWithCounts against unfiltered + filtered `search`.
        let unfiltered = try searcher.search("quarterly budget", queryVector: query, kinds: nil, limit: 20)
        let filteredPDF = try searcher.search("quarterly budget", queryVector: query, kinds: [.pdf], limit: 20)
        let combined = try searcher.searchWithCounts("quarterly budget", queryVector: query, kinds: [.pdf], limit: 20)
        #expect(combined.hits.map(\.path) == filteredPDF.map(\.path))
        var expectedCounts: [FileKind: Int] = [:]
        for hit in unfiltered.prefix(Searcher.strongCount(unfiltered)) {
            expectedCounts[hit.kind, default: 0] += 1
        }
        #expect(combined.counts == expectedCounts)
        // Verify keyword snippets retain « » highlights from the subquery.
        #expect(combined.hits.contains { $0.excerpt?.contains("«") == true })
        // Verify Porter-stemming coverage works inside the in-memory FTS5 table.
        let stemmed = try searcher.search("run budget", queryVector: nil, limit: 10)
        #expect(stemmed.contains { $0.path == "/docs/doc_1.pdf" })
        // Verify cancellation aborts cleanly.
        let cancelled = try searcher.search("quarterly budget", queryVector: query, limit: 20, isCancelled: { true })
        #expect(cancelled.isEmpty)
    }
}

/// Sets an environment variable of this process, or removes it (nil).
private func setEnvironment(_ name: String, _ value: String?) {
    #if os(Windows)
    _ = name.withCString(encodedAs: UTF16.self) { name in
        guard let value else { return SetEnvironmentVariableW(name, nil) }
        return value.withCString(encodedAs: UTF16.self) { SetEnvironmentVariableW(name, $0) }
    }
    #else
    if let value { setenv(name, value, 1) } else { unsetenv(name) }
    #endif
}
