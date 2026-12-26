import Foundation

/// Structured filters extracted from a search query or supplied by the UI.
///
/// Pure and cross-platform (`Foundation` only) so both the engine and callers on macOS, Linux, and Windows can share
/// one definition and parser.
public struct SearchFilter: Sendable, Equatable {
    /// Allowed file kinds (`nil` means all kinds; an empty set matches nothing).
    public var kinds: Set<FileKind>?
    /// Inclusive lower bound on modification timestamp (Unix seconds, matching `files.mtime` / `SearchHit.modified`).
    public var modifiedAfter: Double?
    /// Exclusive upper bound on modification timestamp (Unix seconds, matching `files.mtime` / `SearchHit.modified`).
    public var modifiedBefore: Double?
    /// Inclusive lower bound on file size in bytes (matching `files.size` / `SearchHit.size`).
    public var minBytes: Int64?
    /// Inclusive upper bound on file size in bytes (matching `files.size` / `SearchHit.size`).
    public var maxBytes: Int64?
    /// Boundary-aware folder prefixes to include. When non-empty, a file must match at least one prefix.
    public var pathPrefixes: [String]
    /// Boundary-aware folder prefixes to exclude. A file matching any prefix is rejected.
    public var excludedPathPrefixes: [String]
    /// Normalized terms or phrases to exclude from text/content matching (carried for `Searcher`).
    public var excludedTerms: [String]

    public init(
        kinds: Set<FileKind>? = nil,
        modifiedAfter: Double? = nil,
        modifiedBefore: Double? = nil,
        minBytes: Int64? = nil,
        maxBytes: Int64? = nil,
        pathPrefixes: [String] = [],
        excludedPathPrefixes: [String] = [],
        excludedTerms: [String] = []
    ) {
        self.kinds = kinds
        self.modifiedAfter = modifiedAfter
        self.modifiedBefore = modifiedBefore
        self.minBytes = minBytes
        self.maxBytes = maxBytes
        self.pathPrefixes = pathPrefixes
        self.excludedPathPrefixes = excludedPathPrefixes
        self.excludedTerms = excludedTerms
    }

    /// True when no filter constraint or excluded term is active.
    public var isEmpty: Bool {
        kinds == nil
            && modifiedAfter == nil
            && modifiedBefore == nil
            && minBytes == nil
            && maxBytes == nil
            && pathPrefixes.isEmpty
            && excludedPathPrefixes.isEmpty
            && excludedTerms.isEmpty
    }

    /// Returns whether file metadata satisfies this filter's kind, date, size, and folder constraints.
    ///
    /// `excludedTerms` is not evaluated here because file body text and excerpts are unavailable at this level.
    public func matches(path: String, kind: FileKind, modified: Double, size: Int64) -> Bool {
        if let kinds, !kinds.contains(kind) { return false }
        if let modifiedAfter, !(modified >= modifiedAfter) { return false }
        if let modifiedBefore, !(modified < modifiedBefore) { return false }
        if let minBytes, size < minBytes { return false }
        if let maxBytes, size > maxBytes { return false }
        if !pathPrefixes.isEmpty && !pathPrefixes.contains(where: { Self.matchesPathPrefix(path, prefix: $0) }) {
            return false
        }
        if excludedPathPrefixes.contains(where: { Self.matchesPathPrefix(path, prefix: $0) }) {
            return false
        }
        return true
    }

    /// Parses structured filter prefixes and standalone exclusions out of `query`.
    ///
    /// Supported syntax:
    /// - `kind:` / `type:` (single value or comma-separated, e.g. `kind:pdf`, `type:image`, `kind:pdf,doc`)
    /// - `after:` / `before:` (`YYYY`, `YYYY-MM`, `YYYY-MM-DD`, resolved at start of period in `calendar`)
    /// - `size:` (`>10mb`, `>=1gb`, `<500kb`, `<=2m`, `=0b`; binary 1024-based units)
    /// - `in:` / `folder:` and `-in:` / `-folder:` (quoted or unquoted path prefixes)
    /// - `-term` / `-"phrase"` (standalone leading `-` only; negative numbers and hyphenated words stay in query)
    ///
    /// Ordinary prose and unrecognized or invalid filter values remain in the returned query string.
    public static func parse(
        _ query: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (query: String, filter: SearchFilter) {
        _ = now
        var filter = SearchFilter()
        var kept: [String] = []

        for token in tokenize(query) {
            if !token.hasUnclosedQuote, apply(token.raw, to: &filter, calendar: calendar) {
                continue
            }
            kept.append(token.raw)
        }

        return (kept.joined(separator: " "), filter)
    }

    // MARK: - Path matching

    private static func matchesPathPrefix(_ path: String, prefix: String) -> Bool {
        let normalizedPath = normalizeSeparators(path)
        let normalizedPrefix = normalizePrefix(prefix)
        guard !normalizedPrefix.isEmpty else { return false }
        return normalizedPath == normalizedPrefix || FolderSelection.isInside(normalizedPath, normalizedPrefix)
    }

    private static func normalizeSeparators(_ path: String) -> String {
        #if os(Windows)
        return path.replacingOccurrences(of: "\\", with: "/")
        #else
        return path
        #endif
    }

    private static func normalizePrefix(_ raw: String) -> String {
        var value = normalizeSeparators(raw)
        while value.count > 1, value.hasSuffix("/") {
            value.removeLast()
        }
        return value
    }

    // MARK: - Tokenizing

    fileprivate struct Token {
        let range: Range<String.Index>
        let raw: String
        let hasUnclosedQuote: Bool
    }

    fileprivate static func tokenize(_ query: String) -> [Token] {
        var tokens: [Token] = []
        var index = query.startIndex
        let end = query.endIndex

        while index < end {
            while index < end, query[index].isWhitespace {
                index = query.index(after: index)
            }
            guard index < end else { break }

            let start = index
            var inQuotes = false
            while index < end {
                let character = query[index]
                if inQuotes {
                    if character == "\\" {
                        let next = query.index(after: index)
                        if next < end, query[next] == "\"" || query[next] == "\\" {
                            index = query.index(after: next)
                            continue
                        }
                    } else if character == "\"" {
                        inQuotes = false
                    }
                    index = query.index(after: index)
                } else {
                    if character.isWhitespace {
                        break
                    }
                    if character == "\"" {
                        inQuotes = true
                    }
                    index = query.index(after: index)
                }
            }

            tokens.append(Token(range: start..<index, raw: String(query[start..<index]), hasUnclosedQuote: inQuotes))
        }

        return tokens
    }

    /// Unquotes a value that is wrapped in a single pair of ASCII double quotes.
    /// Returns `nil` when the string starts with `"` but contains interior unescaped quotes or no closing quote.
    private static func parseValue(_ raw: String) -> (value: String, wasQuoted: Bool)? {
        guard raw.hasPrefix("\"") else {
            return (raw, false)
        }
        guard raw.count >= 2, raw.hasSuffix("\"") else {
            return nil
        }

        var result = ""
        var index = raw.index(after: raw.startIndex)
        let last = raw.index(before: raw.endIndex)
        while index < last {
            let character = raw[index]
            if character == "\\" {
                let next = raw.index(after: index)
                if next < last, raw[next] == "\"" || raw[next] == "\\" {
                    result.append(raw[next])
                    index = queryNext(raw, after: next)
                    continue
                }
            } else if character == "\"" {
                return nil
            }
            result.append(character)
            index = queryNext(raw, after: index)
        }
        return (result, true)
    }

    private static func queryNext(_ string: String, after index: String.Index) -> String.Index {
        string.index(after: index)
    }

    // MARK: - Token dispatch

    private static let structuredKeys: Set<String> = ["kind", "type", "after", "before", "size", "in", "folder"]

    fileprivate static func apply(_ raw: String, to filter: inout SearchFilter, calendar: Calendar) -> Bool {
        if raw.hasPrefix("-") {
            return applyExclusion(String(raw.dropFirst()), to: &filter)
        }
        guard let colon = raw.firstIndex(of: ":") else { return false }
        let key = raw[..<colon].lowercased()
        guard structuredKeys.contains(key) else { return false }

        let rawValue = String(raw[raw.index(after: colon)...])
        guard let (unquoted, _) = parseValue(rawValue) else { return false }
        let value = unquoted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }

        switch key {
        case "kind", "type":
            guard let parsed = parseKinds(value) else { return false }
            if filter.kinds == nil {
                filter.kinds = parsed
            } else {
                filter.kinds?.formUnion(parsed)
            }
            return true

        case "after":
            guard let timestamp = parseDateBoundary(value, calendar: calendar) else { return false }
            filter.modifiedAfter = filter.modifiedAfter.map { max($0, timestamp) } ?? timestamp
            return true

        case "before":
            guard let timestamp = parseDateBoundary(value, calendar: calendar) else { return false }
            filter.modifiedBefore = filter.modifiedBefore.map { min($0, timestamp) } ?? timestamp
            return true

        case "size":
            guard let bounds = parseSizeBounds(value) else { return false }
            if let min = bounds.min {
                filter.minBytes = filter.minBytes.map { max($0, min) } ?? min
            }
            if let max = bounds.max {
                filter.maxBytes = filter.maxBytes.map { min($0, max) } ?? max
            }
            return true

        case "in", "folder":
            let prefix = normalizePrefix(value)
            guard !prefix.isEmpty else { return false }
            appendUnique(prefix, to: &filter.pathPrefixes)
            return true

        default:
            return false
        }
    }

    private static func applyExclusion(_ body: String, to filter: inout SearchFilter) -> Bool {
        guard !body.isEmpty, !body.hasPrefix("-") else { return false }

        if let colon = body.firstIndex(of: ":") {
            let key = body[..<colon].lowercased()
            if key == "in" || key == "folder" {
                let rawValue = String(body[body.index(after: colon)...])
                guard let (unquoted, _) = parseValue(rawValue) else { return false }
                let prefix = normalizePrefix(unquoted.trimmingCharacters(in: .whitespacesAndNewlines))
                guard !prefix.isEmpty else { return false }
                appendUnique(prefix, to: &filter.excludedPathPrefixes)
                return true
            }
            if structuredKeys.contains(key) {
                return false
            }
        }

        guard let (unquoted, wasQuoted) = parseValue(body) else { return false }
        let trimmed = unquoted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if !wasQuoted {
            if isNegativeNumber(trimmed) { return false }
            guard trimmed.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
                return false
            }
        }

        let normalized = SearchText.normalized(trimmed).lowercased()
        guard !normalized.isEmpty else { return false }
        appendUnique(normalized, to: &filter.excludedTerms)
        return true
    }

    private static func appendUnique(_ value: String, to list: inout [String]) {
        if !list.contains(value) {
            list.append(value)
        }
    }

    // MARK: - Kind parsing

    private static let kindAliases: [String: FileKind] = [
        "screenshot": .screenshot, "screenshots": .screenshot, "shot": .screenshot, "shots": .screenshot,
        "image": .image, "images": .image, "img": .image, "photo": .image, "photos": .image,
        "picture": .image, "pictures": .image, "pic": .image, "pics": .image,
        "pdf": .pdf, "pdfs": .pdf, "paper": .pdf, "papers": .pdf,
        "doc": .doc, "docs": .doc, "document": .doc, "documents": .doc,
        "text": .doc, "txt": .doc, "note": .doc, "notes": .doc,
        "markdown": .doc, "md": .doc, "rtf": .doc, "docx": .doc, "odt": .doc,
        "spreadsheet": .doc, "slides": .doc, "presentation": .doc,
        "audio": .audio, "sound": .audio, "music": .audio, "song": .audio, "songs": .audio,
        "podcast": .audio, "podcasts": .audio, "voice": .audio, "recording": .audio, "recordings": .audio,
        "video": .video, "videos": .video, "vid": .video, "clip": .video, "clips": .video,
        "movie": .video, "movies": .video,
        "code": .code, "source": .code, "src": .code, "script": .code,
        "notebook": .code, "notebooks": .code,
    ]

    private static func parseKinds(_ value: String) -> Set<FileKind>? {
        let parts = value.split(separator: ",", omittingEmptySubsequences: false)
        var result = Set<FileKind>()
        for part in parts {
            let word = SearchText.normalized(part.trimmingCharacters(in: .whitespaces)).lowercased()
            guard let kind = kindAliases[word] ?? Searcher.kindWords[word] else { return nil }
            result.insert(kind)
        }
        return result.isEmpty ? nil : result
    }

    // MARK: - Date parsing

    /// Parses `YYYY`, `YYYY-MM`, or `YYYY-MM-DD` strictly into Unix seconds at the start of that period.
    private static func parseDateBoundary(_ value: String, calendar: Calendar) -> Double? {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        guard parts[0].count == 4, let year = parseASCIIDigits(parts[0]), year >= 1 else { return nil }

        let month: Int
        if parts.count >= 2 {
            guard parts[1].count == 2, let m = parseASCIIDigits(parts[1]), (1...12).contains(m) else { return nil }
            month = m
        } else {
            month = 1
        }

        let day: Int
        if parts.count == 3 {
            guard parts[2].count == 2, let d = parseASCIIDigits(parts[2]), (1...31).contains(d) else { return nil }
            day = d
        } else {
            day = 1
        }

        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 0
        components.minute = 0
        components.second = 0

        guard let date = calendar.date(from: components) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return calendar.startOfDay(for: date).timeIntervalSince1970
    }

    private static func parseASCIIDigits(_ slice: Substring) -> Int? {
        guard !slice.isEmpty else { return nil }
        var value = 0
        for byte in slice.utf8 {
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            value = value * 10 + Int(byte - 0x30)
        }
        return value
    }

    // MARK: - Size parsing

    private enum SizeOperator {
        case greaterThan, greaterOrEqual, lessThan, lessOrEqual, equal
    }

    private static func parseSizeBounds(_ value: String) -> (min: Int64?, max: Int64?)? {
        let op: SizeOperator
        let rest: Substring
        if value.hasPrefix(">=") {
            op = .greaterOrEqual
            rest = value.dropFirst(2)
        } else if value.hasPrefix("<=") {
            op = .lessOrEqual
            rest = value.dropFirst(2)
        } else if value.hasPrefix(">") {
            op = .greaterThan
            rest = value.dropFirst(1)
        } else if value.hasPrefix("<") {
            op = .lessThan
            rest = value.dropFirst(1)
        } else if value.hasPrefix("=") {
            op = .equal
            rest = value.dropFirst(1)
        } else {
            return nil
        }

        let trimmed = rest.drop { $0.isWhitespace }
        guard !trimmed.isEmpty else { return nil }

        var cursor = trimmed.startIndex
        while cursor < trimmed.endIndex, trimmed[cursor].isASCII && trimmed[cursor].isNumber {
            cursor = trimmed.index(after: cursor)
        }
        guard cursor > trimmed.startIndex else { return nil }

        var hasDecimal = false
        if cursor < trimmed.endIndex, trimmed[cursor] == "." {
            hasDecimal = true
            let afterDot = trimmed.index(after: cursor)
            var fracEnd = afterDot
            while fracEnd < trimmed.endIndex, trimmed[fracEnd].isASCII && trimmed[fracEnd].isNumber {
                fracEnd = trimmed.index(after: fracEnd)
            }
            guard fracEnd > afterDot else { return nil }
            cursor = fracEnd
        }

        let numberString = String(trimmed[..<cursor])
        let unit = trimmed[cursor...].lowercased()
        guard let multiplier = byteMultiplier(for: unit) else { return nil }

        if !hasDecimal {
            guard let raw = UInt64(numberString) else { return nil }
            let (scaled, overflow) = raw.multipliedReportingOverflow(by: UInt64(multiplier))
            guard !overflow, scaled <= UInt64(Int64.max) else { return nil }
            let bytes = Int64(scaled)
            switch op {
            case .greaterThan:
                guard bytes < Int64.max else { return nil }
                return (bytes + 1, nil)
            case .greaterOrEqual:
                return (bytes, nil)
            case .lessThan:
                return (nil, bytes - 1)
            case .lessOrEqual:
                return (nil, bytes)
            case .equal:
                return (bytes, bytes)
            }
        } else {
            guard let number = Double(numberString), number.isFinite, number >= 0 else { return nil }
            let scaled = number * Double(multiplier)
            guard scaled.isFinite, scaled >= 0, scaled < Double(Int64.max) else { return nil }
            switch op {
            case .greaterThan:
                return (Int64(scaled.rounded(.down)) + 1, nil)
            case .greaterOrEqual:
                return (Int64(scaled.rounded(.up)), nil)
            case .lessThan:
                return (nil, Int64(scaled.rounded(.up)) - 1)
            case .lessOrEqual:
                return (nil, Int64(scaled.rounded(.down)))
            case .equal:
                guard scaled == scaled.rounded() else { return nil }
                let exact = Int64(scaled)
                return (exact, exact)
            }
        }
    }

    private static func byteMultiplier(for unit: String) -> Int64? {
        switch unit {
        case "", "b", "byte", "bytes": 1
        case "k", "kb", "kib": 1 << 10
        case "m", "mb", "mib": 1 << 20
        case "g", "gb", "gib": 1 << 30
        case "t", "tb", "tib": 1 << 40
        default: nil
        }
    }

    // MARK: - Negative number detection

    private static func isNegativeNumber(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        var i = 0
        func isDigit(_ b: UInt8) -> Bool { b >= 0x30 && b <= 0x39 }

        guard i < bytes.count, isDigit(bytes[i]) else { return false }
        while i < bytes.count, isDigit(bytes[i]) { i += 1 }

        while i < bytes.count, bytes[i] == 0x2E || bytes[i] == 0x2C { // '.' or ','
            let afterSep = i + 1
            guard afterSep < bytes.count, isDigit(bytes[afterSep]) else { return false }
            i = afterSep
            while i < bytes.count, isDigit(bytes[i]) { i += 1 }
        }

        if i < bytes.count, bytes[i] == 0x65 || bytes[i] == 0x45 { // 'e' or 'E'
            var j = i + 1
            if j < bytes.count, bytes[j] == 0x2B || bytes[j] == 0x2D { j += 1 } // '+' or '-'
            guard j < bytes.count, isDigit(bytes[j]) else { return false }
            while j < bytes.count, isDigit(bytes[j]) { j += 1 }
            i = j
        }

        if i < bytes.count {
            let suffix = String(decoding: bytes[i...], as: UTF8.self)
            switch suffix {
            case "%", "°", "°C", "°c", "°F", "°f", "°K", "°k":
                return true
            default:
                return false
            }
        }
        return true
    }
}

/// Keep source ranges alongside the original text. Parsed bounds alone lose aliases,
/// repeated constraints, quoting and whitespace.
package struct FilterQuery {
    private let source: String
    private let ranges: [Range<String.Index>]
    private let unfinished: Bool

    package init(_ source: String) {
        self.source = source
        let tokens = SearchFilter.tokenize(source)
        unfinished = tokens.last?.hasUnclosedQuote == true
        var filter = SearchFilter()
        let calendar = Calendar.current
        ranges = tokens.compactMap { token in
            guard !token.hasUnclosedQuote,
                  SearchFilter.apply(token.raw, to: &filter, calendar: calendar) else { return nil }
            return token.range
        }
    }

    package var chips: [String] { ranges.map { String(source[$0]) } }

    package func removing(_ index: Int) -> String {
        let range = ranges[index]
        var left = source[..<range.lowerBound]
        var right = source[range.upperBound...]
        if right.first == " " { right = right.dropFirst() }
        else if left.last == " " { left = left.dropLast() }
        return String(left) + right
    }

    package func adding(_ token: String) -> String {
        if unfinished { return token + " " + source }
        return source + (source.isEmpty ? "" : " ") + token
    }

    package static func folder(_ path: String, excluding: Bool) -> String {
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return (excluding ? "-in:" : "in:") + "\"" + escaped + "\""
    }
}
