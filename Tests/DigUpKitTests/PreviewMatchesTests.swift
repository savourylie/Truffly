import Foundation
import Testing
@testable import DigUpKit

@Suite struct PreviewMatchesTests {
    @Test func readingOrderAndOriginalOffsets() {
        let text = "📄 café book café"
        let words = SearchFilter.parse("book cafe kind:pdf").query.split(separator: " ").map(String.init)
        let hits = PreviewMatches.ranges(in: text, words: words + ["CAFÉ"])
        #expect(hits.map { (text as NSString).substring(with: $0) } == ["café", "book", "café"])
        #expect(hits.first?.location == 3)
        #expect(PreviewMatches.ranges(in: "pdf", words: words).isEmpty)
    }

    @Test func mediaBounds() {
        #expect(PreviewMatches.end(start: 58, reported: nil, duration: 60, fallback: 30) == 60)
        #expect(PreviewMatches.end(start: 8, reported: 7, duration: nil, fallback: 3) == 11)
        #expect(PreviewMatches.end(start: 8, reported: 10, duration: 12, fallback: 3) == 10)
    }
}

#if os(macOS)
extension PreviewMatchesTests {
    @Test func missingFileIsNotACloudPlaceholder() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(file.canPreviewLocally)
        #expect(!file.isPreviewPlaceholder)
        try FileManager.default.removeItem(at: file)
        #expect(!file.canPreviewLocally)
        #expect(!file.isPreviewPlaceholder)
    }
}
#endif
