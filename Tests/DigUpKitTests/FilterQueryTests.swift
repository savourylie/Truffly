import DigUpKit
import Testing

@Suite struct FilterQueryTests {
    @Test func removeOnlySelectedOccurrence() {
        let raw = #"  résumé  TYPE:pdf,doc size:no size:>1mb size:>1mb -“draft” after:2025-02-30"#
        let query = FilterQuery(raw)
        #expect(query.chips == ["TYPE:pdf,doc", "size:>1mb", "size:>1mb", "-“draft”"])
        #expect(query.removing(2) == #"  résumé  TYPE:pdf,doc size:no size:>1mb -“draft” after:2025-02-30"#)
    }

    @Test func unfinishedQuoteDoesNotConsumeAddedFilter() {
        let raw = #"notes   in:"unfinished path"#
        let edited = FilterQuery(raw).adding("after:2025-01-01 before:2025-02-01")
        #expect(FilterQuery(edited).chips == ["after:2025-01-01", "before:2025-02-01"])
        #expect(FilterQuery(FilterQuery(edited).removing(1)).removing(0) == raw)
    }

    @Test func escapedFoldersRoundTrip() {
        let path = #"/fixture/a "quoted" \ folder"#
        for excluding in [true, false] {
            let token = FilterQuery.folder(path, excluding: excluding)
            let edited = FilterQuery("report -42  ").adding(token)
            let filter = SearchFilter.parse(edited).filter
            #expect((excluding ? filter.excludedPathPrefixes : filter.pathPrefixes) == [path])
            #expect(FilterQuery(edited).removing(0) == "report -42  ")
        }
    }
}
