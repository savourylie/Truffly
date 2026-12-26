import Foundation
import Testing
@testable import DigUpKit

@Suite struct SearchFilterTests {
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private static func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Double {
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        return utcCalendar.date(from: components)!.timeIntervalSince1970
    }

    @Test func emptyFilterReportsEmptyAndMatchesEverything() {
        let filter = SearchFilter()
        #expect(filter.isEmpty)
        #expect(filter.matches(path: "/Docs/a.pdf", kind: .pdf, modified: 0, size: 0))

        let (query, parsed) = SearchFilter.parse("quarterly budget review", calendar: Self.utcCalendar)
        #expect(query == "quarterly budget review")
        #expect(parsed.isEmpty)
        #expect(parsed == SearchFilter())

        #expect(!SearchFilter(kinds: []).isEmpty)
        #expect(!SearchFilter(kinds: []).matches(path: "/Docs/a.pdf", kind: .pdf, modified: 0, size: 0))
        #expect(!SearchFilter(excludedTerms: ["draft"]).isEmpty)
        #expect(!SearchFilter(modifiedAfter: 1).isEmpty)
        #expect(!SearchFilter(modifiedBefore: 1).isEmpty)
        #expect(!SearchFilter(minBytes: 1).isEmpty)
        #expect(!SearchFilter(maxBytes: 1).isEmpty)
        #expect(!SearchFilter(pathPrefixes: ["/Docs"]).isEmpty)
        #expect(!SearchFilter(excludedPathPrefixes: ["/Docs/Old"]).isEmpty)
    }

    @Test func ordinaryProseAndHyphenatedNamesStayInQuery() {
        let cases = [
            "2026",
            "after dinner",
            "before meeting",
            "my-app",
            "my-report.pdf",
            "foo-bar-baz",
            "temperature -5",
            "balance -12.34",
            "delta -1,000",
            "drop -10%",
            "ratio -1.5e-3",
            "arctic -20°C",
            "year -2026",
            "--verbose",
            "---",
            "foo - bar",
            "\"after dinner\"",
            "https://example.com/a",
            "meeting at 12:30",
        ]
        for input in cases {
            let (query, filter) = SearchFilter.parse(input, calendar: Self.utcCalendar)
            #expect(query == input, "Expected query unchanged for: \(input)")
            #expect(filter.isEmpty, "Expected empty filter for: \(input)")
        }
    }

    @Test func parsesKindsAndAliases() {
        let (q1, f1) = SearchFilter.parse("tax kind:pdf", calendar: Self.utcCalendar)
        #expect(q1 == "tax")
        #expect(f1.kinds == [.pdf])

        let (q2, f2) = SearchFilter.parse("type:photo TYPE:screenshot sunset", calendar: Self.utcCalendar)
        #expect(q2 == "sunset")
        #expect(f2.kinds == [.image, .screenshot])

        let (q3, f3) = SearchFilter.parse("kind:pdf,doc,video,audio,code report", calendar: Self.utcCalendar)
        #expect(q3 == "report")
        #expect(f3.kinds == [.pdf, .doc, .video, .audio, .code])

        let (q4, f4) = SearchFilter.parse("kind:\"image\" cat", calendar: Self.utcCalendar)
        #expect(q4 == "cat")
        #expect(f4.kinds == [.image])

        // Invalid kind leaves token in query text.
        let (q5, f5) = SearchFilter.parse("kind:pdf,unknown kind:banana type:", calendar: Self.utcCalendar)
        #expect(q5 == "kind:pdf,unknown kind:banana type:")
        #expect(f5.isEmpty)

        // Multilingual kind word reused from Searcher.kindWords.
        let (q6, f6) = SearchFilter.parse("kind:ভিডিও trip", calendar: Self.utcCalendar)
        #expect(q6 == "trip")
        #expect(f6.kinds == [.video])
    }

    @Test func parsesDateBoundsStrictly() {
        let (q1, f1) = SearchFilter.parse("invoice after:2025 before:2026", calendar: Self.utcCalendar)
        #expect(q1 == "invoice")
        #expect(f1.modifiedAfter == Self.utc(2025, 1, 1))
        #expect(f1.modifiedBefore == Self.utc(2026, 1, 1))
        #expect(!f1.matches(path: "/a.pdf", kind: .pdf, modified: Self.utc(2024, 12, 31, 23, 59, 59), size: 10))
        #expect(f1.matches(path: "/a.pdf", kind: .pdf, modified: Self.utc(2025, 1, 1, 0, 0, 0), size: 10))
        #expect(f1.matches(path: "/a.pdf", kind: .pdf, modified: Self.utc(2025, 12, 31, 23, 59, 59), size: 10))
        #expect(!f1.matches(path: "/a.pdf", kind: .pdf, modified: Self.utc(2026, 1, 1, 0, 0, 0), size: 10))

        let (q2, f2) = SearchFilter.parse("after:2026-03 before:2026-04 notes", calendar: Self.utcCalendar)
        #expect(q2 == "notes")
        #expect(f2.modifiedAfter == Self.utc(2026, 3, 1))
        #expect(f2.modifiedBefore == Self.utc(2026, 4, 1))

        let (q3, f3) = SearchFilter.parse("after:2024-02-29 before:2024-03-01", calendar: Self.utcCalendar)
        #expect(q3.isEmpty)
        #expect(f3.modifiedAfter == Self.utc(2024, 2, 29))
        #expect(f3.modifiedBefore == Self.utc(2024, 3, 1))

        // Overlapping bounds narrow to the tighter interval.
        let (_, f4) = SearchFilter.parse("after:2024 after:2025-06 before:2027 before:2026-02-15", calendar: Self.utcCalendar)
        #expect(f4.modifiedAfter == Self.utc(2025, 6, 1))
        #expect(f4.modifiedBefore == Self.utc(2026, 2, 15))

        // NaN modification timestamps fail closed when a date bound is active.
        #expect(!f1.matches(path: "/a.pdf", kind: .pdf, modified: .nan, size: 10))

        // Invalid calendar dates and formats remain in query text.
        let invalid = "after:2026-02-29 after:2026-13 before:2026-04-31 after:26-01 before:2026-1 after:2026/01 after:soon"
        let (q5, f5) = SearchFilter.parse(invalid, calendar: Self.utcCalendar)
        #expect(q5 == invalid)
        #expect(f5.isEmpty)
    }

    @Test func parsesSizeBoundsAndUnits() {
        let (q1, f1) = SearchFilter.parse("video size:>10mb size:<500mb", calendar: Self.utcCalendar)
        #expect(q1 == "video")
        #expect(f1.minBytes == Int64(10 * (1 << 20) + 1))
        #expect(f1.maxBytes == Int64(500 * (1 << 20) - 1))
        #expect(!f1.matches(path: "/v.mp4", kind: .video, modified: 0, size: 10 * (1 << 20)))
        #expect(f1.matches(path: "/v.mp4", kind: .video, modified: 0, size: 10 * (1 << 20) + 1))
        #expect(f1.matches(path: "/v.mp4", kind: .video, modified: 0, size: 500 * (1 << 20) - 1))
        #expect(!f1.matches(path: "/v.mp4", kind: .video, modified: 0, size: 500 * (1 << 20)))

        let (_, f2) = SearchFilter.parse("size:>=1gb size:<=2t", calendar: Self.utcCalendar)
        #expect(f2.minBytes == 1 << 30)
        #expect(f2.maxBytes == Int64(2) * (1 << 40))

        let (_, f3) = SearchFilter.parse("size:<500kb size:>=2m", calendar: Self.utcCalendar)
        #expect(f3.minBytes == Int64(2 * (1 << 20)))
        #expect(f3.maxBytes == Int64(500 * (1 << 10) - 1))

        let (_, f4) = SearchFilter.parse("size:=0b", calendar: Self.utcCalendar)
        #expect(f4.minBytes == 0)
        #expect(f4.maxBytes == 0)
        #expect(f4.matches(path: "/empty.txt", kind: .doc, modified: 0, size: 0))
        #expect(!f4.matches(path: "/nonempty.txt", kind: .doc, modified: 0, size: 1))

        let (_, f5) = SearchFilter.parse("size:>1.5mb size:<=2.5kb", calendar: Self.utcCalendar)
        #expect(f5.minBytes == Int64(1.5 * Double(1 << 20)) + 1)
        #expect(f5.maxBytes == Int64(2.5 * Double(1 << 10)))

        let (_, f6) = SearchFilter.parse("size:>0", calendar: Self.utcCalendar)
        #expect(f6.minBytes == 1)
        #expect(!f6.matches(path: "/empty.txt", kind: .doc, modified: 0, size: 0))
        #expect(f6.matches(path: "/one.txt", kind: .doc, modified: 0, size: 1))

        // Invalid sizes stay in query text (missing operator, unknown unit, overflow, bad decimals, non-exact '=').
        let invalid = "size:10mb size:>10xb size:big size:> size:>99999999999999tb size:>10.mb size:=1.2kb size:>-5mb"
        let (q7, f7) = SearchFilter.parse(invalid, calendar: Self.utcCalendar)
        #expect(q7 == invalid)
        #expect(f7.isEmpty)
    }

    @Test func boundaryAwareFolderPrefixesAndExclusions() {
        let (q1, f1) = SearchFilter.parse(
            #"receipt in:/Docs/ folder:"/My Projects/2026" -in:/Docs/Archive -folder:"/Docs/Drafts""#,
            calendar: Self.utcCalendar
        )
        #expect(q1 == "receipt")
        #expect(f1.pathPrefixes == ["/Docs", "/My Projects/2026"])
        #expect(f1.excludedPathPrefixes == ["/Docs/Archive", "/Docs/Drafts"])

        #expect(f1.matches(path: "/Docs", kind: .pdf, modified: 0, size: 1))
        #expect(f1.matches(path: "/Docs/report.pdf", kind: .pdf, modified: 0, size: 1))
        #expect(f1.matches(path: "/My Projects/2026/inv.pdf", kind: .pdf, modified: 0, size: 1))
        #expect(!f1.matches(path: "/Docs2/report.pdf", kind: .pdf, modified: 0, size: 1))
        #expect(!f1.matches(path: "/Other/Docs/report.pdf", kind: .pdf, modified: 0, size: 1))
        #expect(!f1.matches(path: "/Docs/Archive/old.pdf", kind: .pdf, modified: 0, size: 1))
        #expect(f1.matches(path: "/Docs/Archive2/keep.pdf", kind: .pdf, modified: 0, size: 1))
        #expect(!f1.matches(path: "/Docs/Drafts/wip.pdf", kind: .pdf, modified: 0, size: 1))

        // Root prefix matches everything beneath "/".
        let rootFilter = SearchFilter(pathPrefixes: ["/"])
        #expect(rootFilter.matches(path: "/anything/here.txt", kind: .doc, modified: 0, size: 1))

        // Direct init with trailing slash still matches cleanly.
        let trailing = SearchFilter(pathPrefixes: ["/Docs/"])
        #expect(trailing.matches(path: "/Docs/file.txt", kind: .doc, modified: 0, size: 1))
        #expect(!trailing.matches(path: "/Docs2/file.txt", kind: .doc, modified: 0, size: 1))

        // Duplicates are collapsed and empty values stay in query text.
        let (q2, f2) = SearchFilter.parse(#"in:/Docs in:/Docs/ in: folder:"" -in: -folder:"""#, calendar: Self.utcCalendar)
        #expect(q2 == #"in: folder:"" -in: -folder:"""#)
        #expect(f2.pathPrefixes == ["/Docs"])
        #expect(f2.excludedPathPrefixes.isEmpty)
    }

    @Test func parsesExcludedTermsAndQuotedValues() {
        let (q1, f1) = SearchFilter.parse(#"proposal -Draft -"old  copy" -draft -"2026" -v2 -my-report"#, calendar: Self.utcCalendar)
        #expect(q1 == "proposal")
        #expect(f1.excludedTerms == ["draft", "old  copy", "2026", "v2", "my-report"])

        // Escaped quotes and backslashes inside quoted phrases.
        let (q2, f2) = SearchFilter.parse(#"notes -"say \"hi\"" in:"/Docs/A\\B""#, calendar: Self.utcCalendar)
        #expect(q2 == "notes")
        #expect(f2.excludedTerms == [#"say "hi""#])
        #expect(f2.pathPrefixes == [#"/Docs/A\B"#])

        // Windows-style backslashes before non-special characters stay intact.
        let (q3, f3) = SearchFilter.parse(#"in:"C:\Users\me\Docs" budget"#, calendar: Self.utcCalendar)
        #expect(q3 == "budget")
        #expect(f3.pathPrefixes == [#"C:\Users\me\Docs"#])

        // Unclosed quotes, empty quoted exclusions, and negated non-folder filter keys stay in query text.
        let (q4a, f4a) = SearchFilter.parse(#"notes -"unclosed"#, calendar: Self.utcCalendar)
        #expect(q4a == #"notes -"unclosed"#)
        #expect(f4a.isEmpty)

        let invalid = #"-"" -"   " -kind:pdf -size:>10mb -!"#
        let (q4b, f4b) = SearchFilter.parse(invalid, calendar: Self.utcCalendar)
        #expect(q4b == invalid)
        #expect(f4b.isEmpty)

        // Quoted positive query phrase stays untouched.
        let (q5, f5) = SearchFilter.parse(#""quarterly report" -draft kind:pdf"#, calendar: Self.utcCalendar)
        #expect(q5 == #""quarterly report""#)
        #expect(f5.excludedTerms == ["draft"])
        #expect(f5.kinds == [.pdf])
    }

    @Test func combinesAllFiltersAndEvaluatesMetadataPredicate() {
        let (query, filter) = SearchFilter.parse(
            #"  kind:pdf  after:2026-01-01  before:2026-12-31  size:>=100kb  size:<=5mb  in:"/Work/Q1"  -in:/Work/Q1/Old  annual  report  -draft  "#,
            calendar: Self.utcCalendar
        )
        #expect(query == "annual report")
        #expect(filter.kinds == [.pdf])
        #expect(filter.modifiedAfter == Self.utc(2026, 1, 1))
        #expect(filter.modifiedBefore == Self.utc(2026, 12, 31))
        #expect(filter.minBytes == Int64(100 * (1 << 10)))
        #expect(filter.maxBytes == Int64(5 * (1 << 20)))
        #expect(filter.pathPrefixes == ["/Work/Q1"])
        #expect(filter.excludedPathPrefixes == ["/Work/Q1/Old"])
        #expect(filter.excludedTerms == ["draft"])

        let inside = Self.utc(2026, 6, 15, 12, 0, 0)
        #expect(filter.matches(path: "/Work/Q1/annual-report.pdf", kind: .pdf, modified: inside, size: 1 << 20))
        #expect(!filter.matches(path: "/Work/Q1/annual-report.docx", kind: .doc, modified: inside, size: 1 << 20))
        #expect(!filter.matches(path: "/Work/Q1/annual-report.pdf", kind: .pdf, modified: Self.utc(2025, 12, 31), size: 1 << 20))
        #expect(!filter.matches(path: "/Work/Q1/annual-report.pdf", kind: .pdf, modified: inside, size: 100 * (1 << 10) - 1))
        #expect(!filter.matches(path: "/Work/Q1/Old/annual-report.pdf", kind: .pdf, modified: inside, size: 1 << 20))
        #expect(!filter.matches(path: "/Work/Q10/annual-report.pdf", kind: .pdf, modified: inside, size: 1 << 20))
    }
}
