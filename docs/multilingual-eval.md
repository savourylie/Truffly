# Multilingual & CJK Search Evaluation Baseline (Wave 1A)

Measured on December 26, 2026 against base commit `71b89e4` using an isolated temporary SQLite index (`user_version = 5`). Real indexes under `~/Library/Application Support/` were never opened, no cloud files were accessed, and no model download is required for the keyword/FTS5 evaluation.

This baseline establishes reproducible metrics for Traditional Chinese, Simplified Chinese, mixed CJK + English, full-width/compatibility forms, and regression guards for English, Arabic, and Bengali before Wave 2 modifies FTS5 tokenization or ranking in [`Searcher.swift`](../Sources/DigUpKit/Searcher.swift) and [`IndexStore.swift`](../Sources/DigUpKit/IndexStore.swift).

## Re-run the evaluation

```bash
scripts/eval-multilingual.sh --out build.noindex/eval/report.json
```

Optional flags:

- `--corpus <path>` — run against a different JSON fixture matching [`scripts/eval/multilingual_corpus.json`](../scripts/eval/multilingual_corpus.json).
- `--out <path>` — write structured JSON metrics (including per-query `ftsQuery`, rank, top path, and excerpt) for before/after comparisons in Wave 2.

Runner and fixture files:

- [`scripts/eval-multilingual.sh`](../scripts/eval-multilingual.sh) — builds `DigUpKit` in release mode and executes the standalone driver.
- [`scripts/eval/MultilingualEval.swift`](../scripts/eval/MultilingualEval.swift) — populates an isolated temp `IndexStore`, runs `Searcher.search(_:queryVector:nil, limit: 10)`, and checks `SearchText` highlight, `hasWords`/`hasProse`, snippet bounding, and `Landmark.find` behavior.
- [`scripts/eval/multilingual_corpus.json`](../scripts/eval/multilingual_corpus.json) — 28 synthetic documents, 39 keyword/FTS5 queries, 14 highlight checks, 9 `hasWords`/`hasProse` checks, 1 long-paragraph snippet-bounding check, and 2 `Landmark.find` checks.

### Optional real-embedding evaluation

When you have a local EmbeddingGemma 2 model and synthetic testbed available, full hybrid (vector + keyword) multilingual evaluation continues to run through the CLI harness:

```bash
digup eval evals/multilingual.json --index <isolated-index-dir>
```

See [`evals/multilingual.json`](../evals/multilingual.json) for the existing Arabic/Bengali/English hybrid query set.

## Environment

- **Host:** Apple M1 Ultra (20 cores, 64 GB RAM)
- **OS:** macOS 27.3 (Build 26C5056a)
- **Toolchain:** Apple Swift 6.4 (`swiftlang-6.4.0.25.4`), release build for `DigUpKit` and `-O` for the eval driver
- **Index schema:** `IndexStore` `user_version = 5`, tokenizer `porter unicode61 remove_diacritics 2 categories 'L* N* Co M*'`

## `SearchText` audit & Wave 1A fixes

[`Sources/DigUpKit/SearchText.swift`](../Sources/DigUpKit/SearchText.swift) was updated with minimal, pure-Foundation, cross-platform fixes (`Script.isCJK`, no external dependencies, no schema change):

1. **Continuous CJK and tight mixed boundaries in `matches(of:in:)`:** Previously, `isWordCharacter` rejected any match adjacent to `CharacterSet.alphanumerics`, which includes CJK ideographs and kana. Terms inside continuous Chinese/Japanese text (`"報表"` in `"第三季財務報表的初步審核"`) and tight mixed phrases (`"PDF"`/`"簽名"` in `"完成PDF簽名流程"`, `"Q3"`/`"報表"` in `"2026年Q3報表更新"`) returned `[]`. Introducing `isJoinedWord(_:_:)` treats any boundary touching a CJK character as valid while keeping whole-word checks intact for English (`"day"` does not match `"Sunday"`, `"PDF"` does not match `"myPDF簽名"`), Korean (Hangul is excluded because it is space-delimited), Arabic hamza/harakat preservation, and Bengali prefix inflection (which now also stops cleanly before adjacent CJK).
2. **Concise snippet windowing in `snippet(_:terms:words:)`:** Continuous CJK paragraphs contain no whitespace, so the original word-counting loop walked to both ends of the segment. The updated window counts ~3 CJK characters per word, only skips leading whitespace characters (also preventing character truncation when `words < 3`), and breaks ties at equal `lowerBound` by preferring the longer match so overlapping terms (`"財務報表"` vs `"報表"`) highlight cleanly.
3. **Continuous CJK prose detection in `hasProse(_:)`:** Because `split(whereSeparator: \.isWhitespace)` collapses an entire Chinese paragraph into one token, `hasProse` returned `false` for continuous CJK documents and PDF pages (preventing embedding generation in `Indexer`). Counting every two Han/kana/Bopomofo characters as roughly one word lets real prose pass while keeping short stubs (`"備忘錄"`, `"會議紀錄"`, `"年度總結報告"`, `"Q3 報表"`) and numeric dumps (`"1234567890元"`) excluded.
4. **Two-character CJK landmarks in `Landmark.find(page:texts:words:)`:** Two-character CJK words (`"報表"`, `"簽名"`) are complete content terms; they are now accepted alongside the existing `count >= 3` rule for non-CJK words.
5. **Normalization verification (`normalized(_:)`):** NFKC already folds full-width ASCII and spaces (`Ｑ３　報表` → `Q3 報表`, `（ＰＤＦ：簽名）` → `(PDF:簽名)`), half-width katakana (`ｶﾀｶﾅ` → `カタカナ`), CJK compatibility ideographs (`\u{F902}` → `車`), and Kangxi radicals (`\u{2F08}` → `人`). Full-width ASCII comma `，` folds to `,`, while ideographic punctuation (`。`, `、`, `「`, `」`) stays intact and acts as token separators in `unicode61`. Japanese voiced kana remain distinct under `.diacriticInsensitive` (`が` ≠ `か`, `ば` ≠ `ぱ`).

Unit tests covering these cases live in [`Tests/DigUpKitTests/CJKSearchTests.swift`](../Tests/DigUpKitTests/CJKSearchTests.swift) alongside the existing [`Tests/DigUpKitTests/SearchTextTests.swift`](../Tests/DigUpKitTests/SearchTextTests.swift).

## Before vs. after results

### `SearchText` quality checks (Wave 1A target)

| Suite | Before (`71b89e4`) | After (Wave 1A) | Notes |
| --- | ---: | ---: | --- |
| Highlight & snippet correctness | 5 / 14 | **14 / 14** | Continuous TC/SC, tight mixed `PDF`/`Q3`, full-width original preservation, compat ideograph, Kangxi radical, single-char match, plus EN/AR/BN guards |
| `hasWords` / `hasProse` | 5 / 9 | **9 / 9** | Continuous TC/SC and mixed prose now pass; stubs and numeric dumps remain `false` |
| Long continuous CJK snippet length (`<= 80` chars) | 0 / 1 (`nil`) | **1 / 1** (`45` chars) | Output: `…重點：我們已完成第三季財務«報表»的初步審核，整體營運現金流穩定提升百分之十八，並計畫…` |
| `Landmark.find` (2-char CJK) | 0 / 2 (`nil`) | **2 / 2** | Prefers page-unique `"簽名"` over shared `"報表"` on page 2 |

### Keyword / FTS5 retrieval baseline (28 docs, 39 queries, no model)

`Searcher.swift` and `IndexStore.swift` were intentionally left unchanged in Wave 1A, so retrieval metrics are identical before and after and serve as the baseline for Wave 2:

| Tag | `n` | R@1 | R@5 | R@10 | MRR | Notes |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| `ar-bn-control` | 4 | 1.00 | 1.00 | 1.00 | 1.00 | Arabic hamza/harakat & Bengali prefix inflection intact |
| `en-control` | 3 | 1.00 | 1.00 | 1.00 | 1.00 | Multi-word English, invoice ID, confirmation code |
| `tc-spaced` | 4 | 1.00 | 1.00 | 1.00 | 1.00 | Works today when corpus text has spaces around words |
| `sc-spaced` | 2 | 1.00 | 1.00 | 1.00 | 1.00 | Same limitation as `tc-spaced` |
| `mixed-spaced` | 3 | 1.00 | 1.00 | 1.00 | 1.00 | `Q3 報表`, `PDF 簽名`, `API 金鑰` with spaces |
| `tc-filename` | 2 | 1.00 | 1.00 | 1.00 | 1.00 | Full filename & folder name match (`財務部門`, `年度預算規劃表`) |
| `tc-kind-hint` | 2 | 1.00 | 1.00 | 1.00 | 1.00 | Passes only via 50% coverage; `截圖` and `影片` are not yet kind hints/stopwords |
| `fullwidth-norm` | 4 | 0.50 | 0.50 | 0.50 | 0.50 | `Ｑ３　報表` & `ＰＤＦ：簽名` hit; continuous `車輛維修` / `⼈員名單` miss due to `unicode61` |
| `tc-continuous` | 4 | **0.25** | **0.25** | **0.25** | **0.25** | Only `豆瓣醬` hit because it sits right after `、` (prefix fallback matches start of clause) |
| `sc-continuous` | 2 | **0.00** | **0.00** | **0.00** | **0.00** | Mid-clause substrings missed by `unicode61` |
| `mixed-tight` | 4 | **0.00** | **0.00** | **0.00** | **0.00** | `PDF簽名流程`, `Q3報表更新`, `API金鑰`, `macOS系統權限` all glued into surrounding CJK tokens |
| `tc-sc-cross` | 3 | **0.00** | **0.00** | **0.00** | **0.00** | No Traditional ↔ Simplified folding (`預算 方案` returned TC doc instead of SC target) |
| `single-char` | 2 | **0.00** | **0.00** | **0.00** | **0.00** | `稅`, `貓` dropped by `Searcher.terms` (`unicodeScalars.count >= 2`) |
| **ALL** | **39** | **0.59** | **0.59** | **0.59** | **0.59** | Baseline target for Wave 2 FTS5 & ranking improvements |

## Known gaps & Wave 2 recommendations

1. **Continuous CJK FTS5 tokenization (highest impact):** SQLite `unicode61` treats an entire space-free Chinese clause as a single token, so mid-clause queries fail unless a word happens to appear immediately after punctuation (where the prefix fallback `"word"*` catches it). Note that the Chinese query (`報表`) in [`performance-baseline.md`](performance-baseline.md) appeared fast only because that synthetic harness surrounded Chinese tokens with spaces. Wave 2 should evaluate CJK bigram/trigram indexing or lightweight segmentation while keeping index size, query latency, and `user_version = 5` compatibility in mind.
2. **Mixed CJK + ASCII token splitting:** `unicode61` and `Searcher.terms` glue Latin/digits to adjacent CJK characters (`完成pdf簽名流程`, `2026年q3報表更新`, `macos系統權限`), breaking both exact and partial matches in real documents. Splitting at CJK ↔ non-CJK script transitions during indexing and query parsing would resolve `mixed-tight` and help `fullwidth-norm`.
3. **Traditional ↔ Simplified folding:** Queries in one script (`财务报表`, `簽署 流程`, `預算 方案`) do not match documents in the other script via FTS5 or `SearchText.matches`. Decide in Wave 2 whether to rely on multilingual embeddings for cross-script recall or add a lightweight, opt-in folding table (avoiding heavy external dependencies).
4. **Single-character CJK queries:** `Searcher.terms` discards terms shorter than 2 Unicode scalars, dropping valid single-character queries such as `稅` or `貓`. Once CJK tokenization exists, evaluate allowing single CJK ideographs (likely with tighter ranking or phrase context to prevent posting-list blowup).
5. **Chinese stopwords and kind hints:** Queries such as `電子發票 截圖` and `kyoto 影片` still emit `"截圖"` and `"影片"` into `ftsQuery` because Chinese kind words and common particles (`的`, `在`, `是`, `我`, `找`) are absent from `Searcher.kindWords` and `Searcher.stopwords`. They pass R@1 in this small corpus only because 1 of 2 terms satisfies the 50% coverage gate.
6. **Filename-segment excerpts:** When a `name` row outranks body segments (`bm25(fts, 3.0, 1.0)`), `topExcerpt` falls back to folder names (e.g., `eval docs 財務部門`) or `nil` rather than the matching body chunk. Consider refining excerpt selection in Wave 2 when a body segment also matches.

## Wave 2c results

On the same 28 synthetic documents and 39 queries, the release runner measured
23/39 first-place hits on `a9b4981` and 38/39 with character phrases. Recall at
five rose from 23/39 to 39/39. MRR rose from 0.59 to 0.99. The expected document
for `财务报表` ranked second behind a filename containing the same words separated
by whitespace. Continuous Chinese improved from 1/6 to 6/6 at rank one, tight
mixed queries from 0/4 to 4/4, and cross-script queries from 0/3 to 2/3.
English (3/3) and Arabic/Bengali (4/4) retained all first-place hits.

The runner times only calls to search. Median total time across nine fresh
processes per release binary was 9.731 ms before and 17.348 ms after for all
39 queries, including the additional hits and excerpts. Restricting the JSON
queries to `en-control` while retaining every document gave 2.460 and 2.503 ms
for three queries. These tiny fixtures do not predict large-index latency.

New FTS writes separate CJK characters and fold Traditional Chinese to Simplified
using Foundation when available. Quoted phrases keep order and adjacency across
ASCII/CJK boundaries. FTS punctuation and whitespace can also separate adjacent
tokens. Simplification can conflate distinct characters. More postings and
stored originals may increase index size. Existing schema-5 rows remain searchable
through the legacy token alternative. Reindex existing files to obtain full
substring and cross-script coverage. No automatic rebuild or migration runs.
