import Foundation

/// Text the way keyword search keeps it and matches it, so that a word is found however it was typed or extracted.
public enum SearchText {
    /// NFKC (Arabic presentation forms and ligatures become plain letters, full-width becomes ASCII, and Bengali's
    /// two spellings of "ো" become one), invisible formatting characters dropped (Bengali's zero-width joiners,
    /// direction marks), and Arabic the way people type it: no tatweel, no short-vowel marks, one alef.
    public static func normalized(_ text: String) -> String {
        let compatible = text.precomposedStringWithCompatibilityMapping
        var scalars = String.UnicodeScalarView()
        for scalar in compatible.unicodeScalars {
            switch scalar.value {
            case 0x200B: scalars.append(" ")   // zero-width space: a word break (Thai, Khmer)
            case 0x00AD, 0x061C, 0x200C...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF:
                continue                         // joiners, direction marks, soft hyphen, BOM
            case 0x0640, 0x064B...0x065F, 0x0670:
                continue                         // tatweel; harakat and the dagger alef
            case 0x0622, 0x0623, 0x0625, 0x0671:
                scalars.append("\u{0627}")       // alef with hamza or madda, wasla → alef
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    // Keep display normalization and filter parsing independent of FTS token boundaries.
    static func keywordTokens(_ text: String) -> String {
        let value = normalized(text)
        guard value.unicodeScalars.contains(where: { Script.isCJK($0.value) }) else { return value }
        var result = String.UnicodeScalarView()
        var previousCJK = false
        for scalar in simplified(value).unicodeScalars {
            let cjk = Script.isCJK(scalar.value)
            if (previousCJK || cjk), !result.isEmpty { result.append(" ") }
            result.append(scalar)
            previousCJK = cjk
        }
        return String(result)
    }

    private static func simplified(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { Script.isCJK($0.value) }) else { return text }
        return text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
    }

    /// True for words of scripts that attach endings to words (Bengali, Hindi, Arabic): keyword search matches them as
    /// prefixes, so "কুমির" finds "কুমিরও" and "مدرس" finds "مدرسة".
    public static func inflects(_ word: String) -> Bool {
        word.unicodeScalars.contains { Script.indic.contains($0.value) || Script.arabic.contains($0.value) }
    }

    /// Whether text says something in words: at least a fifth of what isn't space is letters (marks count, such as
    /// Bengali vowel signs). A data dump or a table of numbers isn't, and gets keyword search only: a meaning vector of
    /// digits matches nothing anyone would describe. On the testbed (2026-10-09) real pages and chunks had 30% letters
    /// or more; a 970,000-character dump of numbers saved as .txt had none, and would have been 607 vectors.
    public static func hasWords(_ text: String) -> Bool {
        var letters = 0, others = 0
        for scalar in text.unicodeScalars where !CharacterSet.whitespacesAndNewlines.contains(scalar) {
            if CharacterSet.letters.contains(scalar) { letters += 1 } else { others += 1 }
        }
        return letters > 0 && letters * 4 >= others
    }

    /// Enough prose for a vector: `hasWords`, and at least four words with a letter in them. A stub (`DEBUG=true`,
    /// `root = true`, a two-line .gitignore) passes the letters test and then wins generic queries on meaning alone,
    /// since text that short collapses toward the model's generic centre; its words are still found by keyword.
    /// Continuous CJK text has no spaces, so every two Han/kana characters count as roughly one word.
    public static func hasProse(_ text: String) -> Bool {
        guard hasWords(text) else { return false }
        var words = 0
        for token in text.split(whereSeparator: \.isWhitespace) {
            var cjk = 0
            var hasOtherLetter = false
            for scalar in token.unicodeScalars where CharacterSet.letters.contains(scalar) {
                if Script.isCJK(scalar.value) {
                    cjk += 1
                } else {
                    hasOtherLetter = true
                }
            }
            guard cjk > 0 || hasOtherLetter else { continue }
            words += hasOtherLetter ? 1 + cjk / 2 : max(1, cjk / 2)
            if words >= 4 { return true }
        }
        return false
    }

    /// Where `word` is in `text` as keyword search would find it (normalized, ignoring case and accents), as ranges of
    /// the text as it's written: whole words, and for a word of a language that attaches endings, the whole word it
    /// starts ("কুমির" marks all of "কুমিরের"). Adjacent CJK characters always form a boundary so terms inside
    /// continuous Chinese/Japanese text and tight mixed phrases (like "PDF" in "PDF簽名") still match and highlight.
    /// For marking matches on what's shown (it never splits a letter from its vowel sign).
    public static func matches(of word: String, in text: String) -> [Range<String.Index>] {
        let needle = simplified(normalized(word).lowercased())
        guard !needle.isEmpty else { return [] }
        let folded = Folded(text, simplify: needle.unicodeScalars.contains { Script.isCJK($0.value) })
        let haystack = folded.text as NSString
        let prefix = inflects(word)
        var found: [Range<String.Index>] = []
        var searchRange = NSRange(location: 0, length: haystack.length)
        while found.count < 500 {
            let hit = haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange)
            guard hit.location != NSNotFound else { break }
            searchRange = NSRange(location: hit.upperBound, length: haystack.length - hit.upperBound)
            guard var range = folded.original(hit) else { continue }
            let first = text[range.lowerBound]
            let last = text[text.index(before: range.upperBound)]
            if range.lowerBound > text.startIndex, isJoinedWord(text[text.index(before: range.lowerBound)], first) {
                continue
            }
            if range.upperBound < text.endIndex, isJoinedWord(last, text[range.upperBound]) {
                guard prefix else { continue }
                var end = range.upperBound
                while end < text.endIndex, isJoinedWord(text[text.index(before: end)], text[end]) {
                    end = text.index(after: end)
                }
                range = range.lowerBound..<end
            }
            if let last = found.last, last.overlaps(range) { continue }
            found.append(range)
        }
        return found
    }

    /// One line from `text` around the first of `terms` it has, the terms marked « » as SQLite's snippet() marks them:
    /// the excerpt of a keyword match, from the text as it's written. Nil when none of the terms is in it.
    public static func snippet(_ text: String, terms: [String], words: Int = 12) -> String? {
        let rawMarks: [Range<String.Index>] = terms.flatMap { matches(of: $0, in: text) }
        let marks = rawMarks.sorted { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound { return lhs.lowerBound < rhs.lowerBound }
            return lhs.upperBound > rhs.upperBound
        }
        guard let first = marks.first else { return nil }
        // About `words` words, starting a few before the first match. Count ~3 CJK characters per word so continuous
        // Chinese/Japanese paragraphs stay concise instead of quoting the entire segment.
        let cjkPerWord = 3
        let beforeBudget = words / 3
        var start = first.lowerBound, before = 0, cjkBefore = 0
        while start > text.startIndex, before + cjkBefore / cjkPerWord < beforeBudget {
            start = text.index(before: start)
            if isCJK(text[start]) { cjkBefore += 1 }
            if text[start].isWhitespace, start < first.lowerBound, !text[text.index(after: start)].isWhitespace {
                before += 1
            }
        }
        if start < text.endIndex, text[start].isWhitespace { start = text.index(after: start) }
        let afterBudget = max(0, words - (before + cjkBefore / cjkPerWord))
        var end = first.upperBound, after = 0, cjkAfter = 0
        while end < text.endIndex, after + cjkAfter / cjkPerWord < afterBudget {
            if isCJK(text[end]) { cjkAfter += 1 }
            if text[end].isWhitespace { after += 1 }
            end = text.index(after: end)
        }
        var out = start > text.startIndex ? "…" : ""
        var cursor = start
        for mark in marks where mark.lowerBound >= start && mark.upperBound <= end && mark.lowerBound >= cursor {
            out += text[cursor..<mark.lowerBound]
            out += "«"
            out += text[mark]
            out += "»"
            cursor = mark.upperBound
        }
        out += text[cursor..<end] + (end < text.endIndex ? "…" : "")
        return out.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { Script.isCJK($0.value) }
    }

    /// True when `left` and `right` belong to the same non-CJK word (so splitting between them would match inside a word).
    private static func isJoinedWord(_ left: Character, _ right: Character) -> Bool {
        isWordCharacter(left) && isWordCharacter(right) && !isCJK(left) && !isCJK(right)
    }

    /// `text` normalized one character at a time, remembering where each piece came from.
    private struct Folded {
        let text: String
        /// For each UTF-16 unit of `text`, the original character it came from.
        private let origin: [String.Index]
        private let source: String

        init(_ source: String, simplify: Bool) {
            self.source = source
            var text = "", origin: [String.Index] = []
            var index = source.startIndex
            for character in source {
                let piece = normalized(String(character)).lowercased()
                text += piece
                origin += Array(repeating: index, count: piece.utf16.count)
                index = source.index(after: index)
            }
            // Preserve the UTF-16 origin map if a platform transform changes length.
            let folded = simplify ? simplified(text) : text
            self.text = folded.utf16.count == origin.count ? folded : text
            self.origin = origin
        }

        /// The characters of the source that `range` (in `text`) came from.
        func original(_ range: NSRange) -> Range<String.Index>? {
            guard range.length > 0, range.upperBound <= origin.count else { return nil }
            let first = origin[range.location], last = origin[range.upperBound - 1]
            return first..<source.index(after: last)
        }
    }
}

/// Words to search for in a PDF so its page is among the matches (Preview, opened the way Spotlight opens documents,
/// fills its search with them and lists the matches by page).
public enum Landmark {
    /// `texts`: the PDF's own text (what the app searches, as PDFKit reads it) of pages 1 through `page`. The first of
    /// `words` that's on that page, spelled as the page spells it, preferring one that isn't on an earlier page. Nil for
    /// page 1 (it opens there anyway), or when none of the words is on it.
    public static func find(page: Int, texts: [String], words: [String]) -> String? {
        guard page > 1, texts.count >= page else { return nil }
        let target = texts[page - 1]
        let before = texts.prefix(page - 1).map { SearchText.normalized($0).lowercased() }
        let onPage = words.filter {
            $0.count >= 3 || ($0.count >= 2 && $0.unicodeScalars.allSatisfy { Script.isCJK($0.value) })
        }.compactMap { word in
            SearchText.matches(of: word, in: target).first.map { String(target[$0]) }
        }
        return onPage.first { word in !before.contains { $0.contains(SearchText.normalized(word).lowercased()) } }
            ?? onPage.first
    }
}

enum Script {
    static let indic: ClosedRange<UInt32> = 0x0900...0x0DFF
    static let arabic: ClosedRange<UInt32> = 0x0600...0x06FF

    /// Han ideographs (including compatibility ideographs and Kangxi radicals), Hiragana, Katakana, and Bopomofo.
    /// These scripts do not require spaces between words; Hangul is excluded because Korean is space-delimited.
    static func isCJK(_ value: UInt32) -> Bool {
        switch value {
        case 0x2F00...0x2FDF,       // Kangxi Radicals (NFKC maps them to unified ideographs)
             0x3005, 0x3007,        // Ideographic iteration mark (々) and zero (〇)
             0x3040...0x309F,       // Hiragana
             0x30A0...0x30FF,       // Katakana
             0x3100...0x312F,       // Bopomofo
             0x31A0...0x31BF,       // Bopomofo Extended
             0x31F0...0x31FF,       // Katakana Phonetic Extensions
             0x3400...0x4DBF,       // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF,       // CJK Unified Ideographs
             0xF900...0xFAFF,       // CJK Compatibility Ideographs
             0xFF66...0xFF9F,       // Halfwidth Katakana
             0x20000...0x2EE5F,     // CJK Unified Ideographs Extensions B–I
             0x2F800...0x2FA1F,     // CJK Compatibility Ideographs Supplement
             0x30000...0x323AF:     // CJK Unified Ideographs Extensions G–H
            true
        default:
            false
        }
    }
}

/// What's wrong with the text PDFKit read from a page, when the page's text layer can't be used as it is.
enum PageTextProblem: Equatable {
    /// Bengali or Hindi read in glyph order: vowel signs ahead of their consonants, conjuncts lost ("চুক্তিপত্র" reads
    /// "চিপ"). PDFKit reads most Bengali PDFs this way, whatever made them (Quartz, WebKit, Chrome). The page is used
    /// as a picture instead (Apple's OCR doesn't read Bengali).
    case glyphOrder
    /// Arabic letters lost where the font drew a lam ligature: the article's lam goes with the ligature, leaving a bare
    /// alef before a "?" or "." ("الأردن" reads "ا?ردن", "المبيعات" "ا.بيعات"). The page is read again by OCR. A bare
    /// alef, not أ: "أ.د." (Prof. Dr.) and "ذ.م.م" (LLC) are real abbreviations.
    case lostLetters

    static func check(_ text: String) -> PageTextProblem? {
        let text = text.precomposedStringWithCanonicalMapping
        var vowelSigns = 0, misplaced = 0, lostLetters = 0
        var previous: Unicode.Scalar = " ", beforePrevious: Unicode.Scalar = " "
        for scalar in text.unicodeScalars {
            if isIndicVowelSign(scalar.value) {
                vowelSigns += 1
                if !isIndicConsonantOrNukta(previous.value) { misplaced += 1 }
            }
            if beforePrevious == "\u{0627}", "?.\u{FFFD}".unicodeScalars.contains(previous),
               Script.arabic.contains(scalar.value), scalar.properties.isAlphabetic {
                lostLetters += 1
            }
            beforePrevious = previous
            previous = scalar
        }
        if vowelSigns >= 10, misplaced * 20 >= vowelSigns { return .glyphOrder }
        if lostLetters >= 2 { return .lostLetters }
        return nil
    }

    /// Dependent vowel signs of Bengali and Devanagari: in a real word, each follows a consonant (or its nukta).
    private static func isIndicVowelSign(_ value: UInt32) -> Bool {
        switch value {
        case 0x09BE...0x09C4, 0x09C7, 0x09C8, 0x09CB, 0x09CC, 0x09D7, 0x09E2, 0x09E3: true
        case 0x093A, 0x093B, 0x093E...0x094C, 0x094E, 0x094F, 0x0955...0x0957, 0x0962, 0x0963: true
        default: false
        }
    }

    private static func isIndicConsonantOrNukta(_ value: UInt32) -> Bool {
        switch value {
        case 0x0995...0x09B9, 0x09BC, 0x09CE, 0x09DC, 0x09DD, 0x09DF, 0x09F0, 0x09F1: true
        case 0x0915...0x0939, 0x093C, 0x0958...0x095F, 0x0979...0x097F: true
        default: false
        }
    }
}
