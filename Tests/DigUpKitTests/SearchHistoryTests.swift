#if os(macOS)
import Foundation
import Testing
@testable import DigUpKit

@Suite struct SearchHistoryTests {
    @Test func recentAndPrivateMode() throws {
        let suite = "history-tests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var history = SearchHistory(defaults: defaults)
        for i in 0...20 { history.commit("item \(i)") }
        history.commit(" item 3 ")
        history.commit("  ")
        #expect(history.recent.count == 20)
        #expect(history.recent.first == "item 3")
        #expect(history.recent.last == "item 1")
        let raw = "kind:pdf \"annual report\""
        history.toggleQuery(raw)
        history.isPrivate = true
        history.commit("secret")
        history.toggleQuery("secret")
        history.toggleFile("/secret")
        let restored = SearchHistory(defaults: defaults)
        #expect(restored.isPrivate)
        #expect(restored.recent == history.recent)
        #expect(!restored.recent.contains("secret"))
        #expect(restored.paths.isEmpty)
        history.clear()
        history = SearchHistory(defaults: defaults)
        #expect(history.recent.isEmpty)
        #expect(history.queries == [raw])
        history.toggleQuery(raw)
        #expect(SearchHistory(defaults: defaults).queries.isEmpty)
    }

    @Test func missingPinCanBeRemoved() throws {
        let suite = "pins-tests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var history = SearchHistory(defaults: defaults)
        history.toggleFile(file.path)
        history.clear()
        history = SearchHistory(defaults: defaults)
        #expect(history.availableFile(file.path) != nil)
        try FileManager.default.removeItem(at: file)
        #expect(history.availableFile(file.path) == nil)
        history.toggleFile(file.path)
        #expect(SearchHistory(defaults: defaults).paths.isEmpty)
    }
}
#endif
