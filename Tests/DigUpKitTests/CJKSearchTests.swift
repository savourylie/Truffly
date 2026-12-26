import Foundation
import Testing
@testable import DigUpKit

@Suite struct CJKSearchTests {
    @Test func normalizedHandlesFullwidthPunctuationAndCJKCompatibility() {
        #expect(SearchText.normalized("Ｑ３\u{3000}報表") == "Q3 報表")
        #expect(SearchText.normalized("（ＰＤＦ：簽名）") == "(PDF:簽名)")
        #expect(SearchText.normalized("，。、「」") == ",。、「」")
        #expect(SearchText.normalized("公務\u{F902}輛") == "公務車輛")      // CJK compatibility ideograph
        #expect(SearchText.normalized("部門\u{2F08}員") == "部門人員")      // Kangxi radical
        #expect(SearchText.normalized("ｶﾀｶﾅ") == "カタカナ")                 // half-width katakana
    }

    @Test func hasWordsAndHasProseHandleContinuousAndMixedCJK() {
        let tcProse = "我們已完成第三季財務報表的初步審核，整體營運現金流穩定提升。"
        let scProse = "团队已完成本年度财务报表审核工作，各项核心指标均达到预期目标。"
        let mixedTight = "請在周五前完成PDF簽名流程"
        let mixedSpaced = "2026 Q3 報表摘要更新"
        let jpProse = "日本語のドキュメント検索テストを実施しています。"
        for prose in [tcProse, scProse, mixedTight, mixedSpaced, jpProse] {
            #expect(SearchText.hasWords(prose), "\(prose)")
            #expect(SearchText.hasProse(prose), "\(prose)")
        }

        // Space-separated single-character CJK words still count individually.
        #expect(SearchText.hasProse("我 你 他 她"))

        // Short CJK stubs and numeric dumps remain excluded from prose vectors.
        for stub in ["備忘錄", "會議紀錄", "年度總結報告", "Q3 報表", "PDF 簽名", "設定=開啟"] {
            #expect(SearchText.hasWords(stub), "\(stub)")
            #expect(!SearchText.hasProse(stub), "\(stub)")
        }
        #expect(!SearchText.hasWords("1234567890元"))
        #expect(!SearchText.hasProse("1234567890元"))
    }

    @Test func matchesFindTermsInsideContinuousCJKAndTightMixedText() {
        let tc = "我們已完成第三季財務報表的初步審核，整體營運現金流穩定提升。"
        #expect(SearchText.matches(of: "報表", in: tc).map { String(tc[$0]) } == ["報表"])
        #expect(SearchText.matches(of: "財務報表", in: tc).map { String(tc[$0]) } == ["財務報表"])

        let sc = "团队已完成本年度财务报表审核工作，各项核心指标均达到预期目标。"
        #expect(SearchText.matches(of: "财务报表", in: sc).map { String(sc[$0]) } == ["财务报表"])

        let mixed = "請在週五下班前完成PDF簽名流程並歸檔。2026年Q3報表更新。"
        #expect(SearchText.matches(of: "PDF", in: mixed).map { String(mixed[$0]) } == ["PDF"])
        #expect(SearchText.matches(of: "簽名", in: mixed).map { String(mixed[$0]) } == ["簽名"])
        #expect(SearchText.matches(of: "Q3", in: mixed).map { String(mixed[$0]) } == ["Q3"])
        #expect(SearchText.matches(of: "報表", in: mixed).map { String(mixed[$0]) } == ["報表"])

        let single = "年度綜合所得稅申報注意事項"
        #expect(SearchText.matches(of: "稅", in: single).map { String(single[$0]) } == ["稅"])

        let fullwidth = "Ｑ３報表確認事項：請核對（ＰＤＦ：簽名）欄位。"
        #expect(SearchText.matches(of: "Q3", in: fullwidth).map { String(fullwidth[$0]) } == ["Ｑ３"])
        #expect(SearchText.matches(of: "PDF", in: fullwidth).map { String(fullwidth[$0]) } == ["ＰＤＦ"])

        let compat = "公務\u{F902}輛與部門\u{2F08}員名單"
        #expect(SearchText.matches(of: "車輛", in: compat).map { String(compat[$0]) } == ["\u{F902}輛"])
        #expect(SearchText.matches(of: "人員", in: compat).map { String(compat[$0]) } == ["\u{2F08}員"])

        let jp = "日本語のテキスト検索の評価です"
        #expect(SearchText.matches(of: "テキスト", in: jp).map { String(jp[$0]) } == ["テキスト"])
        #expect(SearchText.matches(of: "検索", in: jp).map { String(jp[$0]) } == ["検索"])

        let repeated = "報表與財務報表"
        #expect(SearchText.matches(of: "報表", in: repeated).map { String(repeated[$0]) } == ["報表", "報表"])
    }

    @Test func nonCJKWordBoundariesAndInflectionsStayIntact() {
        let mixedAscii = "請檢查myPDF簽名與yourPDF檔案，以及RQ3報表和Q30報表"
        #expect(SearchText.matches(of: "PDF", in: mixedAscii).isEmpty)
        #expect(SearchText.matches(of: "Q3", in: mixedAscii).isEmpty)

        // Partial ASCII + CJK match still refuses to cut inside an ASCII word.
        let pdfSign = "PDF簽名"
        #expect(SearchText.matches(of: "DF簽", in: pdfSign).isEmpty)

        // Bengali inflection stops cleanly before adjacent CJK instead of swallowing it.
        let bnCJK = "中文কুমিরের測試"
        #expect(SearchText.matches(of: "কুমির", in: bnCJK).map { String(bnCJK[$0]) } == ["কুমিরের"])

        // Korean remains space-delimited (Hangul is excluded from CJK splitting).
        let ko = "한국어 테스트"
        #expect(SearchText.matches(of: "국어", in: ko).isEmpty)
        #expect(SearchText.matches(of: "한국어", in: ko).map { String(ko[$0]) } == ["한국어"])
    }

    @Test func snippetHighlightsAndBoundsLongContinuousCJK() {
        let long = "第一段先說明本年度專案背景與研究動機，包含過去兩年各部門在跨語言檔案檢索上的常見痛點與錯誤案例分析，接著進入第二段核心重點：我們已完成第三季財務報表的初步審核，整體營運現金流穩定提升百分之十八，並計畫於下週董事會報告最新成本控制與毛利率預測結果，所有主管請提前閱讀附件並確認數字無誤，最後再補充第四季的招募進度與海外辦公室搬遷時程安排。"
        let snippet = SearchText.snippet(long, terms: ["報表"])
        #expect(snippet?.contains("«報表»") == true)
        #expect(snippet?.hasPrefix("…") == true)
        #expect(snippet?.hasSuffix("…") == true)
        #expect((snippet?.count ?? .max) <= 80)

        // Overlapping terms pick the longer match when starting at the same position.
        let tight = "這是Q3財務報表更新內容"
        let combined = SearchText.snippet(tight, terms: ["Q3", "報表", "財務報表"])
        #expect(combined == "這是«Q3»«財務報表»更新內容")

        // Short words budget never drops the first character of a match.
        let short = SearchText.snippet("abc target def", terms: ["target"], words: 1)
        #expect(short == "…«target» …")
    }

    @Test func landmarkFindsTwoCharacterCJKWords() {
        let pages = [
            "2026年財務報表總覽與說明",
            "2026年財務報表附件：電子簽名流程指引"
        ]
        #expect(Landmark.find(page: 2, texts: pages, words: ["報表", "簽名"]) == "簽名")
        #expect(Landmark.find(page: 2, texts: pages, words: ["報表"]) == "報表")
        #expect(Landmark.find(page: 1, texts: pages, words: ["簽名"]) == nil)
        // Two-letter Latin words remain ignored as landmarks.
        #expect(Landmark.find(page: 2, texts: ["intro", "go now"], words: ["go"]) == nil)
    }

    @Test func continuousMixedAndCrossScriptPhrases() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try IndexStore(directory: folder)
        let id = try store.insert(Candidate(path: "/docs/年度預算表.txt", kind: .doc,
                                            size: 1, mtime: 1, inode: 1, device: 1))
        try store.addSegment(file: id, kind: .chunk, modality: .text, loc: 1,
                             text: "完成ＰＤＦ簽名後確認财务报表與稅額")
        let searcher = try Searcher(store: store, loadVectors: false)
        let parsed = SearchFilter.parse("kind:pdf PDF签名")
        #expect(parsed.query == "PDF签名")
        for query in ["PDF签名", "簽名", "財務報表", "稅", "预算"] {
            let hits = try searcher.search(query, queryVector: nil)
            #expect(hits.map(\.path) == ["/docs/年度預算表.txt"], "\(query)")
        }
        for query in ["報財", "簽後", "DF簽名"] {
            let hits = try searcher.search(query, queryVector: nil)
            #expect(hits.isEmpty, "\(query)")
        }
        #expect(SearchText.snippet("完成ＰＤＦ簽名後", terms: ["PDF签名"]) == "完成«ＰＤＦ簽名»後")
        #expect(Searcher.terms("a I 稅") == ["稅"])
        // Simulate a legacy row without character boundaries.
        try store.db.execute("UPDATE fts SET body = '舊版資料' WHERE body != ''")
        let legacy = try searcher.search("舊版資料", queryVector: nil)
        #expect(legacy.count == 1)
    }

    @Test func spacedCompatibilityAndFullwidthTermsMatchInIndexStore() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DigUpCJKTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = try IndexStore(directory: folder)
        let id = try store.insert(Candidate(path: "/docs/cjk.txt", kind: .doc, size: 1, mtime: 1, inode: 1, device: 1))
        try store.addSegment(
            file: id,
            kind: .chunk,
            modality: .text,
            loc: 1,
            text: "Ｑ３\u{3000}報表 \u{F902}輛 \u{2F08}員"
        )
        let searcher = try Searcher(store: store, loadVectors: false)
        let hits = try searcher.search("Q3 車輛 人員", queryVector: nil)
        #expect(hits.map(\.path) == ["/docs/cjk.txt"])
        #expect(hits.first?.excerpt?.contains("«Ｑ３»") == true)
        #expect(hits.first?.excerpt?.contains("«\u{F902}輛»") == true)
        #expect(hits.first?.excerpt?.contains("«\u{2F08}員»") == true)

        var version: Int64 = 0
        try store.db.query("PRAGMA user_version") { version = $0.int(0) }
        #expect(version == 5)
    }
}
