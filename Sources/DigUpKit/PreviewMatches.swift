import Foundation

package enum PreviewMatches {
    /// Only highlight the searchable text, never filter labels, paths or exclusions.
    package static func terms(for query: String) -> [String] {
        Searcher.terms(SearchFilter.parse(query).query)
    }

    /// Offsets in the original string, including composed characters, in reading order.
    package static func ranges(in text: String, words: [String]) -> [NSRange] {
        var hits = Set<NSRange>()
        for word in Set(words) where !word.isEmpty {
            for match in SearchText.matches(of: word, in: text) {
                hits.insert(NSRange(match, in: text))
            }
        }
        return hits.sorted {
            $0.location == $1.location ? $0.length > $1.length : $0.location < $1.location
        }
    }

    package static func end(start: Double, reported: Double?, duration: Double?, fallback: Double) -> Double {
        let end = reported.flatMap { $0.isFinite && $0 > start ? $0 : nil } ?? start + fallback
        guard let duration, duration.isFinite, duration > 0 else { return end }
        return max(start, min(end, duration))
    }
}

#if os(macOS)
extension URL {
    package var isPreviewPlaceholder: Bool {
        isFileURL && FileSystem.info(of: path)?.dataless == true
    }
}
#endif
