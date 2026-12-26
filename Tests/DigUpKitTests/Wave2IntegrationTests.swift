#if os(macOS)
import Foundation
import Testing
@testable import DigUpKit

@Test func replayFilteredQueryAndHighlightOnlyContent() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "TrufflyTests." + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    let store = try IndexStore(directory: folder)
    let body = "doc draft size 年度財務報表更新"
    for i in 1...3 {
        let id = try store.insert(Candidate(path: "/private/tmp/My Docs/\(i).md", kind: .doc, size: Int64(i),
                                            mtime: 1_750_000_000, inode: UInt64(i), device: 1))
        try store.addSegment(file: id, kind: .chunk, modality: .text, text: body + (i == 3 ? " 草稿" : ""))
        try store.finish(id, state: "done")
    }
    let raw = FilterQuery("財務報表 kind:doc after:2025 size:>=2 -草稿")
        .adding(FilterQuery.folder("/tmp/My Docs", excluding: false))
    var history = SearchHistory(defaults: defaults)
    history.commit(raw)
    history.toggleQuery(raw)
    let replay = try #require(SearchHistory(defaults: defaults).queries.first)
    #expect(replay == raw)
    let searcher = try Searcher(store: store, loadVectors: false)
    let results = try searcher.searchWithCounts(replay, queryVector: nil)
    #expect(results.hits.map(\.path) == ["/private/tmp/My Docs/2.md"])
    #expect(results.counts == [.doc: 1])
    let excluded = try searcher.search("kind:doc -in:/tmp", queryVector: nil)
    #expect(excluded.isEmpty)
    let terms = PreviewMatches.terms(for: replay)
    #expect(terms == ["財務報表"])
    #expect(PreviewMatches.ranges(in: body, words: terms) == [(body as NSString).range(of: "財務報表")])
    #expect(PreviewMatches.terms(for: "kind:doc -draft").isEmpty)
    history.isPrivate = true
    history.commit("private query")
    #expect(SearchHistory(defaults: defaults).recent == [raw])
}

@Test func canonicalHitsRespectSelectedAndSkippedMacFolders() {
    let selected = FolderSelection.indexPaths(["/tmp/My Docs"])
    let skipped = FolderSelection.indexPaths(["/tmp/My Docs/Drafts"])
    #expect(FolderSelection.isSearched("/private/tmp/My Docs/report.txt", folders: selected, skipped: skipped))
    #expect(!FolderSelection.isSearched("/private/tmp/My Docs/Drafts/report.txt", folders: selected, skipped: skipped))
    #expect(FolderSelection.indexPaths(["/tmp2", "/various"]) == ["/tmp2", "/various"])
}
#endif
