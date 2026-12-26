import Foundation
import Testing
@testable import DigUpKit

/// Verifies `Indexer.sync()` and its low-memory sorted merge-scan reconciliation (`Indexer.reconcile`) preserve
/// exact sync semantics across new, unchanged, modified, moved/renamed, deleted, cloud-retry, and edge cases.
@Suite final class IndexerSyncMemoryTests {
    let base: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUpSyncMemoryTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return URL(fileURLWithPath: FolderSelection.realPath(url.path))
    }()

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    private func makeIndexer(_ name: String) throws -> (store: IndexStore, indexer: Indexer, root: URL) {
        let root = base.appendingPathComponent(name)
        let indexDir = base.appendingPathComponent("\(name)-index")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try IndexStore(directory: indexDir)
        let indexer = try Indexer(store: store, options: IndexOptions()) { FakeEmbedder() }
        return (store, indexer, root)
    }

    private func candidate(_ path: String, kind: FileKind = .doc, size: Int64 = 100, mtime: Double = 10.0,
                           inode: UInt64, device: UInt64 = 1) -> Candidate {
        Candidate(path: path, kind: kind, size: size, mtime: mtime, inode: inode, device: device)
    }

    @Test func endToEndSyncHandlesAddUnchangedModifyMoveDeleteAndCloudRetry() throws {
        let (store, indexer, root) = try makeIndexer("e2e")
        let fm = FileManager.default
        let keepURL = root.appendingPathComponent("keep.txt")
        let editURL = root.appendingPathComponent("edit.txt")
        let moveOldURL = root.appendingPathComponent("old_name.txt")
        let moveNewDir = root.appendingPathComponent("moved")
        let moveNewURL = moveNewDir.appendingPathComponent("new_name.txt")
        let deleteURL = root.appendingPathComponent("remove.txt")
        let retryURL = root.appendingPathComponent("cloud.txt")
        let failedOtherURL = root.appendingPathComponent("corrupt.txt")
        let addedURL = root.appendingPathComponent("brand_new.txt")

        try fm.createDirectory(at: moveNewDir, withIntermediateDirectories: true)
        for (url, text) in [
            (keepURL, "keep this document"),
            (editURL, "original content"),
            (moveOldURL, "content that will be renamed"),
            (deleteURL, "delete this document"),
            (retryURL, "waiting for cloud download"),
            (failedOtherURL, "permanent non-cloud failure"),
        ] {
            try Data(text.utf8).write(to: url)
        }

        // Initial sync adds all 6 files.
        let first = try indexer.sync([root])
        #expect(first.added == 6)
        #expect(first.changed == 0 && first.moved == 0 && first.removed == 0 && first.unchanged == 0)
        #expect(first.queued.count == 6)

        // Mark states to verify unchanged/retry/move-preserves-done semantics.
        let initialRows = Dictionary(uniqueKeysWithValues: try store.files(under: [root.path]).map { ($0.path, $0) })
        let keepRow = try #require(initialRows[keepURL.path])
        let editRow = try #require(initialRows[editURL.path])
        let moveRow = try #require(initialRows[moveOldURL.path])
        let retryRow = try #require(initialRows[retryURL.path])
        let failedOtherRow = try #require(initialRows[failedOtherURL.path])

        var unitVec = [Float](repeating: 0, count: Vectors.dimension)
        unitVec[0] = 1
        try store.addSegment(file: moveRow.id, kind: .chunk, modality: .text, loc: 1, excerpt: "moved",
                             text: "content that will be renamed", vector: unitVec)
        try store.finish(keepRow.id, state: "done")
        try store.finish(editRow.id, state: "done")
        try store.finish(moveRow.id, state: "done")
        try store.finish(retryRow.id, state: "failed", detail: "in the cloud: download timed out")
        try store.finish(failedOtherRow.id, state: "failed", detail: "corrupt file")

        // Apply filesystem changes: edit, move, delete, and add.
        try Data("modified content that is longer now".utf8).write(to: editURL)
        try fm.moveItem(at: moveOldURL, to: moveNewURL)
        try fm.removeItem(at: deleteURL)
        try Data("newly created note".utf8).write(to: addedURL)

        let second = try indexer.sync([root])
        #expect(second.added == 1)
        #expect(second.changed == 1)
        #expect(second.moved == 1)
        #expect(second.removed == 1)
        #expect(second.retried == 1)
        #expect(second.unchanged == 2)   // keep.txt + corrupt.txt (non-cloud failure is not retried)
        #expect(Set(second.queued).contains(editRow.id))
        #expect(Set(second.queued).contains(retryRow.id))
        #expect(second.queued.count == 3)

        let afterRows = Dictionary(uniqueKeysWithValues: try store.files(under: [root.path]).map { ($0.path, $0) })
        #expect(afterRows.count == 6)
        #expect(afterRows[deleteURL.path] == nil)
        #expect(afterRows[moveOldURL.path] == nil)
        #expect(afterRows[keepURL.path]?.state == "done")
        #expect(afterRows[editURL.path]?.state == "pending")
        #expect(afterRows[retryURL.path]?.state == "pending")
        #expect(afterRows[failedOtherURL.path]?.state == "failed")
        #expect(afterRows[addedURL.path]?.state == "pending")

        // Moved file kept its id, `done` state, and vector segment, and updated its FTS name entry.
        let movedAfter = try #require(afterRows[moveNewURL.path])
        #expect(movedAfter.id == moveRow.id)
        #expect(movedAfter.state == "done")
        var ftsNames: [String] = []
        try store.db.query("""
            SELECT fts.name FROM fts JOIN segments s ON s.id = fts.rowid WHERE s.file = ? AND s.kind = 'name'
            """, [.int(moveRow.id)]) { ftsNames.append($0.text(0) ?? "") }
        #expect(ftsNames == ["new_name.txt"])

        // Immediate third sync with only pending/done rows settled should report 0 changes.
        try store.finish(editRow.id, state: "done")
        try store.finish(retryRow.id, state: "done")
        try store.finish(try #require(afterRows[addedURL.path]).id, state: "done")
        let third = try indexer.sync([root])
        #expect(third.added == 0 && third.changed == 0 && third.moved == 0 && third.removed == 0 && third.retried == 0)
        #expect(third.unchanged == 6)
    }

    @Test func reconcilePreservesExactBoundariesAndMoveSemantics() throws {
        let (store, indexer, root) = try makeIndexer("edges")
        let p = { (name: String) in root.appendingPathComponent(name).path }

        // Seed existing rows covering:
        // - boundary mtime == 0.001 (unchanged on same path)
        // - boundary mtime > 0.001 (changed)
        // - kind change with identical size and mtime (changed)
        // - replaced file at same path (old inode moved elsewhere -> changed + added, NOT stolen move)
        // - move where mtime differs by more than 0.001 (NOT moved -> add + delete)
        // - move where device differs even with same inode (NOT moved -> add + delete)
        // - duplicate hard-link inode: one deleted row + two new candidates (moves once, adds second)
        // - failed cloud row moved to new path (move only, NOT retried)
        // - non-lowercase "IN THE CLOUD:" failure (NOT retried; matches Swift case-sensitive hasPrefix)
        let idBoundarySame = try store.insert(candidate(p("a-boundary.txt"), size: 100, mtime: 10.000, inode: 1))
        let idBoundaryOver = try store.insert(candidate(p("b-over.txt"), size: 100, mtime: 10.000, inode: 2))
        let idKindChange = try store.insert(candidate(p("c-kind.bin"), kind: .doc, size: 100, mtime: 10.0, inode: 3))
        let idReplaced = try store.insert(candidate(p("d-replaced.txt"), size: 100, mtime: 10.0, inode: 4))
        let idMoveDelta = try store.insert(candidate(p("e-move-old.txt"), size: 100, mtime: 10.000, inode: 5, device: 1))
        let idDiffDev = try store.insert(candidate(p("f-dev-old.txt"), size: 100, mtime: 10.0, inode: 6, device: 1))
        let idDup = try store.insert(candidate(p("g-dup-old.txt"), size: 100, mtime: 10.0, inode: 7, device: 1))
        let idCloudMoved = try store.insert(candidate(p("h-cloud-old.txt"), size: 100, mtime: 10.0, inode: 8, device: 1))
        let idUpperCloud = try store.insert(candidate(p("i-upper-cloud.txt"), size: 100, mtime: 10.0, inode: 9, device: 1))

        for id in [idBoundarySame, idBoundaryOver, idKindChange, idReplaced, idMoveDelta, idDiffDev, idDup] {
            try store.finish(id, state: "done")
        }
        try store.finish(idCloudMoved, state: "failed", detail: "in the cloud: download failed")
        try store.finish(idUpperCloud, state: "failed", detail: "IN THE CLOUD: download failed")

        var crawl = CrawlReport()
        // Shuffled order to verify candidate ordering independence.
        crawl.candidates = [
            candidate(p("i-upper-cloud.txt"), size: 100, mtime: 10.0, inode: 9),
            candidate(p("h-cloud-new.txt"), size: 100, mtime: 10.0, inode: 8),
            candidate(p("g-dup-new-2.txt"), size: 100, mtime: 10.0, inode: 7),
            candidate(p("g-dup-new-1.txt"), size: 100, mtime: 10.0, inode: 7),
            candidate(p("f-dev-new.txt"), size: 100, mtime: 10.0, inode: 6, device: 2),
            candidate(p("e-move-new.txt"), size: 100, mtime: 10.002, inode: 5, device: 1),
            candidate(p("d-replaced-elsewhere.txt"), size: 100, mtime: 10.0, inode: 4),
            candidate(p("d-replaced.txt"), size: 200, mtime: 10.0, inode: 40),
            candidate(p("c-kind.bin"), kind: .image, size: 100, mtime: 10.0, inode: 3),
            candidate(p("b-over.txt"), size: 100, mtime: 10.002, inode: 2),
            candidate(p("a-boundary.txt"), size: 100, mtime: 10.001, inode: 1),
        ]

        let summary = try indexer.reconcile(crawl, roots: [root])
        #expect(summary.unchanged == 2)   // a-boundary.txt + i-upper-cloud.txt
        #expect(summary.changed == 3)     // b-over.txt + c-kind.bin + d-replaced.txt
        #expect(summary.retried == 0)
        #expect(summary.moved == 2)       // g-dup-old -> g-dup-new-1, h-cloud-old -> h-cloud-new
        #expect(summary.added == 4)       // d-replaced-elsewhere, e-move-new, f-dev-new, g-dup-new-2
        #expect(summary.removed == 2)     // e-move-old, f-dev-old
        #expect(Set(summary.queued).isSuperset(of: [idBoundaryOver, idKindChange, idReplaced]))
        #expect(summary.queued.count == 7)

        let rows = Dictionary(uniqueKeysWithValues: try store.files(under: [root.path]).map { ($0.path, $0) })
        #expect(rows[p("h-cloud-new.txt")]?.id == idCloudMoved)
        #expect(rows[p("h-cloud-new.txt")]?.state == "failed")
        #expect(rows[p("g-dup-new-1.txt")]?.id == idDup)
        #expect(rows[p("g-dup-new-2.txt")]?.id != idDup)
        #expect(rows[p("e-move-old.txt")] == nil)
        #expect(rows[p("f-dev-old.txt")] == nil)
        #expect(rows[p("i-upper-cloud.txt")]?.state == "failed")
    }

    @Test func mergedPathRangesHandlesOverlapSiblingsAndUsesUniquePathIndex() throws {
        // Verify sibling prefixes ("/a" vs "/a-b" vs "/ab"), nested roots, and duplicates merge cleanly.
        let ranges = IndexStore.mergedPathRanges(under: ["/a", "/a/sub", "/a-b", "/ab", "/a"])
        #expect(ranges.count == 3)
        for i in 1..<ranges.count {
            #expect(ranges[i - 1].to.utf8.lexicographicallyPrecedes(ranges[i].from.utf8))
        }
        #expect(ranges.map(\.from) == ["/a-b/", "/a/", "/ab/"])

        let (store, indexer, root) = try makeIndexer("plan")
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("one file".utf8).write(to: sub.appendingPathComponent("note.txt"))
        // Overlapping roots [root, sub] must visit and insert each file exactly once.
        let first = try indexer.sync([root, sub])
        #expect(first.added == 1)
        let second = try indexer.sync([root, sub])
        #expect(second.added == 0 && second.unchanged == 1)

        // Confirm ORDER BY path uses the UNIQUE path index without a temp B-tree sort.
        var plan: [String] = []
        try store.db.query("""
            EXPLAIN QUERY PLAN
            SELECT id, path, kind, size, mtime, inode, device,
                   CASE WHEN state = 'failed' THEN detail ELSE NULL END
            FROM files
            WHERE path >= ? AND path < ?
            ORDER BY path
            """, [.text(root.path + "/"), .text(root.path + "/\u{10FFFF}")]) {
            plan.append($0.text(3) ?? "")
        }
        #expect(plan.contains { $0.contains("sqlite_autoindex_files") })
        #expect(!plan.contains { $0.contains("TEMP B-TREE") })
    }

    @Test func vanishedRootRetainsRowsWhileOtherRootStillSyncs() throws {
        let (store, indexer, presentRoot) = try makeIndexer("present")
        let missingRoot = base.appendingPathComponent("ejected")
        try FileManager.default.createDirectory(at: missingRoot, withIntermediateDirectories: true)

        let pFile = presentRoot.appendingPathComponent("local.txt")
        let mFile = missingRoot.appendingPathComponent("external.txt")
        try Data("local".utf8).write(to: pFile)
        try Data("external".utf8).write(to: mFile)
        #expect(try indexer.sync([presentRoot, missingRoot]).added == 2)

        // Eject missingRoot and remove local.txt from presentRoot.
        try FileManager.default.removeItem(at: missingRoot)
        try FileManager.default.removeItem(at: pFile)
        let resync = try indexer.sync([presentRoot, missingRoot])
        #expect(resync.removed == 1)
        #expect(try store.files(under: [presentRoot.path]).isEmpty)
        #expect(try store.files(under: [missingRoot.path]).count == 1)

        // Pure vanished-root sync with zero candidates retains rows cleanly.
        let ejectedOnly = try indexer.sync([missingRoot])
        #expect(ejectedOnly.removed == 0 && ejectedOnly.added == 0)
        #expect(try store.files(under: [missingRoot.path]).count == 1)
    }

    @Test func syntheticMediumScaleReconciliationMatchesExpectations() throws {
        // Lightweight synthetic smoke test (5,000 files) verifying merge scan across batches of adds, moves, edits,
        // deletes, and cloud retries without touching any user index or creating 5,000 real files on disk.
        let (store, indexer, root) = try makeIndexer("synthetic-5k")
        let count = 5_000
        let rootPath = root.standardizedFileURL.path
        let device: UInt64 = 42

        func path(_ i: Int, moved: Bool = false, added: Bool = false) -> String {
            let bucket = String(format: "%02d", i % 25)
            let prefix = added ? "new" : (moved ? "moved" : "dir")
            return "\(rootPath)/\(prefix)_\(bucket)/file_\(String(format: "%05d", i)).txt"
        }

        try store.db.transaction {
            for i in 0..<count {
                let id = try store.insert(candidate(path(i), size: Int64(100 + i), mtime: Double(i),
                                                    inode: UInt64(10_000 + i), device: device))
                if i % 100 == 1 {
                    try store.finish(id, state: "failed", detail: "in the cloud: download failed")
                } else {
                    try store.finish(id, state: "done")
                }
            }
        }

        var crawl = CrawlReport()
        crawl.candidates.reserveCapacity(count)
        for i in 0..<count {
            switch i % 100 {
            case 0: continue   // deleted (50)
            case 2:
                crawl.candidates.append(candidate(path(i), size: Int64(200 + i), mtime: Double(i),
                                                  inode: UInt64(10_000 + i), device: device))   // changed (50)
            case 3:
                crawl.candidates.append(candidate(path(i, moved: true), size: Int64(100 + i), mtime: Double(i),
                                                  inode: UInt64(10_000 + i), device: device))   // moved (50)
            default:
                crawl.candidates.append(candidate(path(i), size: Int64(100 + i), mtime: Double(i),
                                                  inode: UInt64(10_000 + i), device: device))
            }
        }
        for j in 0..<50 {
            crawl.candidates.append(candidate(path(count + j, added: true), size: 50, mtime: 1,
                                              inode: UInt64(90_000 + j), device: device))
        }
        // Reverse order to ensure sorting handles non-sorted crawl output.
        crawl.candidates.reverse()

        let summary = try indexer.reconcile(crawl, roots: [root])
        #expect(summary.added == 50)
        #expect(summary.changed == 50)
        #expect(summary.moved == 50)
        #expect(summary.removed == 50)
        #expect(summary.retried == 50)
        #expect(summary.unchanged == count - 200)
        #expect(try store.files(under: [rootPath]).count == count)
    }

    @Test func duplicateUnmatchedInodeMovesLastPathOrderRowAndDeletesSibling() throws {
        let (store, indexer, root) = try makeIndexer("dup-unmatched")
        let p = { (name: String) in root.appendingPathComponent(name).path }
        let idFirst = try store.insert(candidate(p("a-first.txt"), size: 50, mtime: 5.0, inode: 77, device: 1))
        let idLast = try store.insert(candidate(p("b-last.txt"), size: 50, mtime: 5.0, inode: 77, device: 1))
        try store.finish(idFirst, state: "done")
        try store.finish(idLast, state: "done")

        var crawl = CrawlReport()
        crawl.candidates = [candidate(p("c-moved.txt"), size: 50, mtime: 5.0, inode: 77, device: 1)]
        let summary = try indexer.reconcile(crawl, roots: [root])
        #expect(summary.moved == 1)
        #expect(summary.removed == 1)
        #expect(summary.added == 0)

        let rows = try store.files(under: [root.path])
        #expect(rows.count == 1)
        #expect(rows[0].id == idLast)
        #expect(rows[0].path == p("c-moved.txt"))
    }

    @Test func schemaVersionRemainsFive() throws {
        let (store, _, _) = try makeIndexer("schema")
        var version: Int64 = 0
        try store.db.query("PRAGMA user_version") { version = $0.int(0) }
        #expect(version == 5)
    }
}
