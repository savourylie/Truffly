# Large-library performance baseline (Phase 3.2.1)

Measured on December 25, 2026 against commit `c62bd21` using isolated synthetic SQLite indexes. Real DigUp and Truffly indexes under `~/Library/Application Support/` were never opened, and no cloud files were accessed.

Re-run at any time:

```bash
scripts/bench-large-index.sh --scales 10000,100000,500000,1000000 --iters 15 --out build.noindex/bench/baseline.json
```

Raw JSON output from this run: `build.noindex/bench/baseline.json` (gitignored under `build.noindex/`).

## Environment

- **Host:** Apple M1 Ultra (20 cores, 64 GB RAM)
- **OS:** macOS 27.3 (Build 26C5056a)
- **Toolchain:** Apple Swift 6.4, Release build (`-c release` for `DigUpKit`, `-O` for benchmark driver)
- **Index schema:** v5 via `IndexStore` (768 × `float16` vectors = 1,536 bytes/vector, `PRAGMA journal_mode = WAL`, `PRAGMA mmap_size = 1 GiB`)
- **Synthetic mix per 20 vectors:** 4 screenshots (with OCR FTS5 rows, no OCR vector), 4 photos, 7 PDF pages (1 in 6 PDFs has 60 pages so `rowSetsScale` triggers), 3 doc chunks, 1 video frame, 1 audio window. Every vector is a distinct L2-normalized `float16` unit vector with 25 planted high-similarity rows and 1 rare token (`TRX904218`).

### Caveats

- **Common-word FTS5 density:** Synthetic text draws from 48 English words (+ 16 Traditional Chinese words on 10% of rows), so common terms like `report`, `budget`, and `quarterly` match a large fraction of the text corpus. Real corpora will have lower posting density for most words, though frequent domain terms (`invoice`, `meeting`, `report`, `project`) and short prefixes still trigger full BM25 scans.
- **Warm OS cache on 64 GB RAM:** The entire 2.6 GiB 1M-vector database fits in unified memory on this M1 Ultra, hiding cold-disk I/O and 8 GB / 16 GB MacBook memory pressure.
- **Sequential single-process loop:** All four scales ran sequentially in one process, so `base` `phys_footprint` rose after earlier scales. Use `loaded Δ` (`loaded - base`) for clean per-scale vector + metadata footprint. The packaged `Truffly.app` idle snapshot was measured separately.

## Results by scale

### Storage and memory

| Scale (vectors) | Files | Segments | DB size | `> 1 GiB mmap` | Populate | `phys_footprint` loaded Δ | After release |
| ---: | ---: | ---: | ---: | :---: | ---: | ---: | ---: |
| 10,000 | 5,463 | 17,463 | 26.3 MiB | No | 0.2 s | +15.1 MiB | 35.6 MiB (15.5 MiB after drop) |
| 100,000 | 54,586 | 174,586 | 264.8 MiB | No | 2.0 s | +151.5 MiB | 35.3 MiB |
| 500,000 | 272,911 | 872,911 | **1,318.9 MiB** | **Yes** | 10.7 s | +757.4 MiB | 156.9 MiB (from 109.0 MiB base) |
| 1,000,000 | 545,811 | 1,745,811 | **2,638.3 MiB** | **Yes** | 22.5 s | **+1,483.5 MiB** | 198.0 MiB (from 156.5 MiB base) |

- **Separately measured `Truffly.app` idle footprint (empty temp index, window launch):** **54 MiB `phys_footprint`** (123 MB RSS), well below the 150 MB idle target. (Note: passing `-onboarded YES` started a model download into the temp folder; the process was stopped after 4 seconds and the temp folder deleted.)
- **Projected memory for 720k–1M vectors loaded on smaller Macs:**
  - `720k` vectors: ~**1.05 GiB** matrix + ~18 MiB row arrays + ~25–35 MiB `fileKind` dictionary ≈ **1.1 GiB** (plus ~0.25 GiB query encoder while warm = **~1.35 GiB**).
  - `1M` vectors: **1.46 GiB** matrix + ~25 MiB row arrays + ~35–50 MiB `fileKind` dictionary ≈ **1.5 GiB** (plus ~0.25 GiB query encoder = **~1.75 GiB**). That is heavy on an 8 GB MacBook when kept pinned for 10 minutes (`encoderIdleSeconds = 600`).

### Latency (p50 / p95 ms)

| Operation | 10k | 100k | 500k | 1M | Preliminary target |
| --- | ---: | ---: | ---: | ---: | --- |
| `Searcher.reload()` (full) | 9.5 (max 11.0) | 100.4 (max 120.2) | **634.3** (max 749.1) | **1,684.4** (max 1,969.2) | — |
| `SELECT COUNT(*) ... vec IS NOT NULL` | 1.6 | 18.4 | 136.7 | **472.8** | — |
| `SELECT id, kind FROM files` | 0.2 | 2.1 | 11.1 | 22.9 | — |
| Keyword: rare ID (`TRX904218`) | 0.1 / 0.1 | 0.3 / 0.4 | 0.5 / 0.6 | 2.2 / 2.5 | < 200 ms |
| Keyword: common word (`report`) | 23.4 / 24.6 | 85.3 / 88.6 | **458.7 / 470.2** | **1,422.6 / 1,428.3** | < 200 ms |
| Keyword: 3 common words | 37.4 / 38.1 | 162.2 / 170.8 | **878.1 / 892.5** | **2,554.7 / 2,593.3** | < 200 ms |
| Keyword: prefix (`quart`) | 23.9 / 25.4 | 91.1 / 93.5 | **475.3 / 485.5** | **1,424.3 / 1,497.9** | < 200 ms |
| Keyword: Chinese (`報表`) | 5.0 / 5.4 | 23.5 / 24.4 | 73.0 / 76.9 | 179.8 / 194.0 | < 200 ms |
| Hybrid: semantic-only (no FTS hits) | 2.4 / 2.8 | 18.9 / 19.5 | 90.9 / 92.4 | **190.6 / 197.9** | < 200 ms |
| Hybrid: rare ID | 2.6 / 2.9 | 19.0 / 19.1 | 91.2 / 95.1 | **187.7 / 191.7** | < 200 ms |
| Hybrid: common multi (`limit: 40`) | 38.6 / 39.3 | 176.8 / 187.5 | **973.0 / 1,032.5** | **2,711.3 / 2,791.4** | < 200 ms |
| Hybrid: common multi (`limit: 120`) | 41.0 / 42.3 | 178.2 / 186.9 | **967.7 / 1,007.6** | **2,680.6 / 2,751.3** | < 200 ms |
| Hybrid: kind filter (`pdf`, `doc`) | 40.8 / 41.3 | 177.1 / 184.9 | **961.9 / 974.2** | **2,704.8 / 3,289.0** | < 200 ms |
| `SearchWindow` filtered 2× scan | 82.3 / 84.7 | 359.6 / 373.3 | **1,918.9 / 1,931.2** | **5,662.3 / 6,133.7** | < 200 ms |

### Hot-path micro-benchmarks (p50 ms)

| Breakdown | 100k | 500k | 1M | Notes |
| --- | ---: | ---: | ---: | --- |
| `vImageConvert_Planar16FtoPlanarF` only | 7.7 | 39.3 | 78.6 | Single-threaded CPU conversion dominates `score()` |
| `vDSP_mmul` only | 2.2 | 11.0 | 22.1 | Compute is fast once converted |
| `score()` current (`blockRows = 1024`) | 7.7 | 38.8 (19.8 GB/s) | **78.1** (19.7 GB/s) | Only ~2.5% of M1 Ultra memory bandwidth |
| `score()` `blockRows = 256` / `512` / `4096` | 8.4 / 8.4 / 11.6 | 41.7 / 40.5 / 57.9 | 83.7 / 83.4 / 116.9 | `4096` spills out of L2 cache; `1024` is best |
| `score()` parallel (4 / 8 / 12 threads) | **2.2** / 2.8 / 2.9 | 10.0 / 9.7 / **9.5** | 23.8 / **20.7** / 19.1 | **3.8×–4.1× faster** with zero recall loss |
| `meaning()` current (2× `[Double]` allocs) | 0.8 | 4.3 | 8.2 | Allocates 16 MiB per query at 1M |
| `meaning()` single-pass, zero-alloc | **0.1** | **0.7** | **1.4** | **5.9×–8× faster**, zero temporary arrays |
| `best` Dictionary over all rows | 4.0 | 20.2 | **42.2** | Hashes every row even when `z < zGate` |
| `best` Dictionary threshold-filtered (~1%) | **0.1** | **0.3** | **0.7** | **60× faster** (real queries pass < 0.1%) |
| FTS5 `LIMIT 1000` with vs without `snippet()` | 91.4 vs 53.5 | 427.0 vs 374.5 | 1,278.9 vs 1,231.2 | `snippet()` costs 22–53 ms; BM25 full scan dominates at 500k–1M |
| FTS5 `mmap_size` 1 GiB vs 4 GiB (warm) | 91.6 vs 90.4 | 432.0 vs 419.6 | 1,267.4 vs 1,264.7 | Warm cache masks the 1 GiB cap; re-test cold in 3.2.2 |

## `EXPLAIN QUERY PLAN` diagnostics

- **`Searcher.reload()`:** `SCAN s`, `SEARCH f USING INTEGER PRIMARY KEY (rowid=?)` — scans all 1.75M rows (including `name`/`ocr` rows without vectors) and runs `json_extract(f.info, '$.pages')` per row.
- **`SELECT COUNT(*) FROM segments WHERE vec IS NOT NULL`:** `SCAN segments` — full table scan taking **472.8 ms** at 1M vectors.
- **FTS5 search:** `SCAN fts VIRTUAL TABLE INDEX 0:M3`, `SEARCH s USING INTEGER PRIMARY KEY (rowid=?)`, `USE TEMP B-TREE FOR ORDER BY` — evaluates BM25 and joins `segments` for every matching posting before taking the top 1,000 rows.
- **`CloudThumbnails.scan()`:** Plan flips at scale!
  - 10k / 100k: `SEARCH files USING INTEGER PRIMARY KEY (rowid>?)`
  - 500k / 1M: `SEARCH files USING INDEX files_state (state=? AND kind=? AND rowid>?)`, `USE TEMP B-TREE FOR ORDER BY` — scans and sorts matching rows on every 256-row page instead of streaming sequentially by `id`.

## Source code audit findings

| # | Severity | Area | Finding & location | Target phase |
| --- | --- | --- | --- | --- |
| 1 | **P0** | FTS5 latency | `ORDER BY bm25(fts, 3.0, 1.0) LIMIT 1000` with `OR` terms dominates 90–94% of latency at 500k–1M (2.55 s for 3 common words). `snippet()` also runs before deduplicating to the top 100 files. [Searcher.swift:152-162](../Sources/DigUpKit/Searcher.swift#L152-L162) | 3.2.3 |
| 2 | **P0** | Indexing stall | `Engine.refreshSearcher()` calls full `Searcher.reload()` every 2 s while indexing if vectors are loaded, spending **0.63–1.68 s** blocking `searchQueue` every 2 s at 500k–1M. [Engine.swift:800-809](../Sources/DigUpApp/Engine.swift#L800-L809), [Searcher.swift:58-88](../Sources/DigUpKit/Searcher.swift#L58-L88) | 3.2.2 / 3.2.3 |
| 3 | **P0** | Double vector scan | `SearchWindow` runs `engine.search()` twice back-to-back whenever a kind filter is active (`2,705 ms × 2 = 5,662 ms` at 1M). [SearchWindow.swift:311-313](../Sources/DigUpApp/SearchWindow.swift#L311-L313) | 3.2.3 |
| 4 | **P0** | Vector CPU path | Single-threaded `vImageConvert_Planar16FtoPlanarF` leaves ~97.5% of M1 Ultra bandwidth idle (78.1 ms vs **20.7 ms** on 8 threads). [Math+Apple.swift:11-17](../Sources/DigUpKit/Platform/Apple/Math+Apple.swift#L11-L17), [Searcher.swift:312-316](../Sources/DigUpKit/Searcher.swift#L312-L316) | 3.2.3 |
| 5 | **P0** | Per-row `best` & `meaning()` | `best` Dictionary hashes all 1M rows (42.2 ms vs 0.7 ms threshold-filtered); `meaning()` allocates two 8 MiB `[Double]` arrays per query (8.2 ms vs 1.4 ms single-pass). [Searcher.swift:125-130](../Sources/DigUpKit/Searcher.swift#L125-L130), [Searcher.swift:333-348](../Sources/DigUpKit/Searcher.swift#L333-L348) | 3.2.3 |
| 6 | **P0** | Cancellation gap | Keyword-only `Task` in `SearchPanel` is never stored or cancelled, and `meaningTask?.cancel()` cannot abort synchronous `searcher.search()` queued on serial `searchQueue`. Rapid typing piles up full scans. [SearchPanel.swift:171-215](../Sources/DigUpApp/SearchPanel.swift#L171-L215) | 3.2.3 |
| 7 | **P0** | Idle memory retention | Vectors (1.05–1.5 GiB at 720k–1M) remain pinned for `encoderIdleSeconds = 600` (10 min), with zero `DispatchSource.makeMemoryPressureSource` handler. [AppSettings.swift:83](../Sources/DigUpApp/AppSettings.swift#L83), [Engine.swift:1092-1095](../Sources/DigUpApp/Engine.swift#L1092-L1095) | 3.2.2 / 3.2.4 |
| 8 | **P1** | Unbounded `Thumbnails` cache | `Thumbnails.cache` (`NSCache`) sets no `totalCostLimit` or `countLimit` (unlike `Previews.cache` at 48 MiB). [Thumbnails.swift:9](../Sources/DigUpApp/Thumbnails.swift#L9), [Previews.swift:17](../Sources/DigUpApp/Previews.swift#L17) | 3.2.2 |
| 9 | **P1** | SQLite `mmap_size` cap | `PRAGMA mmap_size = 1 GiB` is exceeded around ~380k–400k text-rich vectors (1.32 GiB at 500k, 2.64 GiB at 1M). [Database.swift:41](../Sources/DigUpKit/Database.swift#L41) | 3.2.2 |
| 10 | **P1** | Missing partial index & `reserveCapacity` | No index on `segments(id) WHERE vec IS NOT NULL` (`COUNT(*)` takes 472.8 ms at 1M). `rowSegment`/`rowFile`/`rowModality`/`rowSetsScale` grow without `reserveCapacity(rows)` during `reload()`. [IndexStore.swift:135](../Sources/DigUpKit/IndexStore.swift#L135), [Searcher.swift:76-84](../Sources/DigUpKit/Searcher.swift#L76-L84) | 3.2.2 |
| 11 | **P1** | `CloudThumbnails.scan()` plan flip | At 500k–1M rows, SQLite switches to `files_state` + temp B-tree sort for every 256-row page. [CloudThumbnails.swift:134-142](../Sources/DigUpKit/Platform/Apple/CloudThumbnails.swift#L134-L142) | 3.2.2 |
| 12 | **P1** | `fileKind` retained when idle | `fileKind: [Int64: FileKind]` stays in memory even with `loadVectors: false` or after `releaseVectors()`. [Searcher.swift:41-42](../Sources/DigUpKit/Searcher.swift#L41-L42), [Searcher.swift:92-104](../Sources/DigUpKit/Searcher.swift#L92-L104) | 3.2.2 |
| 13 | **P1** | Helper memory during large sync/run | `Indexer.sync()` loads all existing `FileRecord`s, `candidates`, `byPath`, `byInode`, and `seen` simultaneously; `Indexer.run()` loads the full `pending` queue. [Indexer.swift:415-430](../Sources/DigUpKit/Indexer.swift#L415-L430), [Indexer.swift:483](../Sources/DigUpKit/Indexer.swift#L483) | 3.2.2 |
| 14 | **P2** | `Engine.prewarm()` blocks keyword search | Opening the panel runs `searcher.reload()` on the same serial `searchQueue` as keystroke keyword searches (blocking typing for 0.63–1.68 s on cold open). [Engine.swift:999-1014](../Sources/DigUpApp/Engine.swift#L999-L1014) | 3.2.3 |
| 15 | **P2** | Statement churn & `fileExists` stats | Every `db.query` compiles and finalizes SQLite statements (~80–120 compiles per search for hit hydration, plus `IN (...)` per pattern). `Engine.search` calls `FileManager.fileExists` for up to 120 hits on `searchQueue`. [Database.swift:56-60](../Sources/DigUpKit/Database.swift#L56-L60), [Engine.swift:891-895](../Sources/DigUpApp/Engine.swift#L891-L895) | 3.2.3 |
| 16 | **P2** | Vector cache eviction policy | `QueryVectorCache` uses FIFO rather than LRU; `SearchService` clears the entire cache at 256 entries. [Engine.swift:1116-1135](../Sources/DigUpApp/Engine.swift#L1116-L1135), [SearchService.swift:293](../Sources/digup/SearchService.swift#L293) | 3.2.3 |

## Updated priority order for Phase 3.2.2–3.2.5

**HNSW is not warranted yet.** Exact brute-force vector search over 1,000,000 vectors already projects down to **~23 ms** (from 190.6 ms) with just three localized, exact-recall changes: parallelizing `score()`, single-pass zero-alloc `meaning()`, and threshold-filtering `best`.

1. **Phase 3.2.2 — Memory, SQLite & Reload:** ✅ Done (results below)
2. **Phase 3.2.3 — Search Latency:** ✅ Done (results below)
3. **Phase 3.2.4 — Smart Resource Management:** ✅ Done (details below)
4. **Phase 3.2.5 — Performance Modes (`Light` / `Balanced` / `Performance`):** ✅ Done (`pr/3.2.5a-performance-mode`, `pr/3.2.5b-performance-mode-ui`)
5. **Phase 3.2.6 — 1M-Vector Stress Test:** ✅ Done (results below)

## Phase 3.2.2 results (December 25, 2026)

Raw JSON output: `build.noindex/bench/phase-3.2.2.json` (`--iters 10 --skip-micro`).

### Changes implemented

- **`Searcher`:** Added `reloadIfChanged()` backed by `(PRAGMA data_version, sqlite3_total_changes64)`, added `reserveCapacity(rows)`, pushed `modality` and `setsScale` projection into SQL to eliminate ~3M per-row Swift `String` conversions at 1M vectors, and released `fileKind` during `loadVectors: false` / `releaseVectors()` with a per-query lazy SQL lookup fallback.
- **`Engine` & `AppSettings`:** Added independent `vectorIdleSeconds` (default `min(encoderIdleSeconds, 120)` = 120 s) so 1.05–1.5 GiB vector matrices don't stay pinned for 10 min, installed `DispatchSource.makeMemoryPressureSource` (`.warning` clears caches and releases vectors; `.critical` also stops the warm encoder), and switched background indexing refreshes to `reloadIfChanged()` with adaptive cadence (`max(2 s | 10 s for >= 100k, lastReload * 10)`).
- **`Thumbnails`:** Capped `Thumbnails.cache` at `countLimit = 400` and `totalCostLimit = 32 MiB` with real `bytesPerRow * height` costs.
- **`Database` & `IndexStore`:** Raised `PRAGMA mmap_size` to 4 GiB on 64-bit platforms and added partial index `segments_vec ON segments(id) WHERE vec IS NOT NULL` (schema `user_version` remains 5; `IndexService` calls `ensureVectorIndex()` once for older v5 databases).
- **`CloudThumbnails`:** Added unary `+` on `state` and `kind` in `scan()` to prevent SQLite's `files_state` + temp B-tree sort flip at 500k–1M rows.
- **`Indexer`:** Paged `Indexer.run()` in 512-row chunks when `only ids == nil` to bound helper queue memory during huge backfills.

### Before vs after

| Metric | 10k | 100k | 500k | 1M |
| --- | ---: | ---: | ---: | ---: |
| `COUNT(*) ... vec IS NOT NULL` (ms) | 1.6 → **0.2** | 18.4 → **2.1** | 136.7 → **11.1** | 472.8 → **22.6** (**20.9×**) |
| `Searcher.reload()` p50 (ms) | 9.5 → **6.9** | 100.4 → **74.6** | 634.3 → **496.3** | 1,684.4 → **1,213.4** (**-28%**) |
| `Searcher.reload()` max (ms) | 11.0 → **8.9** | 120.2 → **93.2** | 749.1 → **541.0** | 1,969.2 → **1,530.6** (**-22%**) |
| `kw-idle` `phys_footprint` Δ (MiB) | +0.1 → **+0.0** | +1.6 → **+0.0** | +5.1 → **+0.0** | +0.5 → **+0.0** |
| `loaded` `phys_footprint` Δ (MiB) | +15.1 → +15.0 | +151.5 → +148.8 | +757.4 → **+741.7** | +1,483.5 → +1,481.1 |
| DB size overhead from `segments_vec` | +0.1 MiB | +1.3 MiB | +6.6 MiB (+0.5%) | +13.0 MiB (+0.5%) |

- **`EXPLAIN QUERY PLAN` confirmed at all four scales (10k–1M):**
  - `COUNT(*) WHERE vec IS NOT NULL` → `SCAN segments USING INDEX segments_vec`
  - `CloudThumbnails.scan()` → `SEARCH files USING INTEGER PRIMARY KEY (rowid>?)` (no temp B-tree sort)
- **Verification:** `DigUpKitTests` **153 / 153**, `LlamaRuntimeTests` **7 / 7**, `./build.sh`, and `scripts/check-truffly.sh` passed.
- Search latency (`multi`, `common`, `semOnly`, `2xWin`) is intentionally unchanged and queued for **Phase 3.2.3**.

## Phase 3.2.3 results (December 25, 2026)

Raw JSON output: `build.noindex/bench/phase-3.2.3.json` (`--iters 15 --skip-micro`).

### Changes implemented

- **Parallel vector scoring (`VectorStorage`, `Searcher`):** Added per-worker scratch blocks inside the anonymous `mmap` region (`min(8, max(2, activeProcessorCount / 2))` workers when `rows >= 32,768`; untouched pages stay unallocated until queried) and ran `vImageConvert_Planar16FtoPlanarF` + `vDSP_mmul` in parallel via `DispatchQueue.concurrentPerform`. Exact `float16 -> float32` math and ranking preserved.
- **Single-pass `meaningScale` & threshold-filtered `best` (`Searcher`):** Replaced the two `[Double]` allocations (16 MiB per query at 1M) with single-pass Welford per-modality statistics, hashed only rows passing `zGate` into `best`, and added `fillBest()` over `segments_file` for the <= 100 keyword-matched files whose best segment sat below `zGate` (preserving `max(z, 0)` fusion scores identically).
- **FTS5 subquery, coverage & batched hydration (`Searcher`):**
  - Ranked and computed `snippet()` inside the FTS5 subquery before joining `segments`, avoiding random B-tree lookups across hundreds of thousands of non-top postings (empirical 500k test: 350.4 ms -> 189.5 ms). Note: `ORDER BY bm25(fts, 3.0, 1.0)` beat `ORDER BY rank` (186.5 ms vs 263.0 ms at 500k), so explicit `bm25` was kept.
  - Skipped redundant coverage queries for single-term queries (`patterns.count == 1`).
  - For multi-term queries, evaluated exact per-file coverage inside an in-memory SQLite FTS5 table using the identical `IndexStore.tokenizer` (falling back to a segments-driven `CROSS JOIN` when candidate files exceed 4,000 segments). Empirical 500k test: 416.9 ms -> 7.0 ms with identical Porter-stemming results.
  - Batched final hit `files` and `segments` metadata lookups into 2 `IN (...)` queries instead of `2 * limit` prepares.
- **Single-pass `SearchWindow` counts (`Searcher`, `Engine`, `SearchWindow`):** Added `searchWithCounts(...)` so filtered searches compute both per-kind strong counts and filtered top `limit` hits in a single vector + FTS5 scan.
- **Non-blocking `prewarm()`, coalescing & LRU cache (`Engine`, `SearchPanel`, `SearchService`):**
  - Loaded `VectorSnapshot` on a dedicated `preloadQueue` connection and swapped it onto `searchQueue` with `loadGeneration` fencing so `prewarm()` never blocks keystroke keyword search.
  - Stored and cancelled `wordsTask` in `SearchPanel` alongside `meaningTask`, and added separate keyword/meaning request coalescing (`isCancelled`) inside `Engine` and `Searcher`.
  - Upgraded `QueryVectorCache` and `SearchService.vectorCache` from FIFO/clear-all to LRU eviction (limit 256).

### Before vs after (p50 ms)

| Metric | 10k | 100k | 500k | 1M | 1M speedup |
| --- | ---: | ---: | ---: | ---: | ---: |
| Keyword: rare ID | 0.1 → **0.1** | 0.3 → **0.1** | 0.5 → **0.2** | 2.2 → **0.7** | **3.1×** |
| Keyword: common word (`report`) | 23.4 → **19.9** | 85.3 → **50.8** | 458.7 → **209.5** | 1,422.6 → **645.6** | **2.2×** |
| Keyword: prefix (`quart`) | 23.9 → **20.6** | 91.1 → **55.8** | 475.3 → **215.0** | 1,424.3 → **520.0** | **2.7×** |
| Keyword: 3 common words | 37.4 → 47.8 | 162.2 → **107.9** | 878.1 → **358.8** | 2,554.7 → **792.7** | **3.2×** |
| Keyword: Chinese (`報表`) | 5.0 → **3.8** | 23.5 → **18.8** | 73.0 → **39.3** | 179.8 → **75.6** | **2.4×** |
| Hybrid: semantic-only (no FTS) | 2.4 → **1.1** | 18.9 → **4.5** | 90.9 → **14.2** | 190.6 → **29.0** | **6.6×** |
| Hybrid: rare ID | 2.6 → **1.3** | 19.0 → **5.8** | 91.2 → **15.2** | 187.7 → **28.6** | **6.6×** |
| Hybrid: common multi (`limit: 40`) | 38.6 → 49.5 | 176.8 → **112.1** | 973.0 → **365.0** | 2,711.3 → **768.4** | **3.5×** |
| Hybrid: kind filter (`limit: 120`) | 40.8 → 56.6 | 177.1 → **124.2** | 961.9 → **363.9** | 2,704.8 → **803.4** | **3.4×** |
| `SearchWindow` filtered (`searchWithCounts`) | 82.3 → **57.1** | 359.6 → **124.7** | 1,918.9 → **377.1** | 5,662.3 → **802.7** | **7.1×** |

- **Exact 1M-vector semantic search is now 29.0 ms** (500k: **14.2 ms**, 100k: **4.5 ms**), confirming HNSW is unnecessary for Apple Silicon libraries at this scale.
- At **10k**, creating the per-query `:memory:` FTS5 table adds ~10 ms overhead on the 3-word synthetic query (`37.4 -> 47.8 ms`), while paying back 54–1,762 ms at 100k–1M.
- Remaining latency on the worst-case synthetic 3-common-word query at 1M (~739 ms of 768 ms) is purely SQLite FTS5 BM25 ranking over > 55% of the entire 1.25M-row corpus; typical real-world terms with lower posting density will finish far below the 200 ms target.
- **Verification:** `DigUpKitTests` **154 / 154** (including `searchWithCountsMatchesSeparateSearchesAndExactCoverage`), `LlamaRuntimeTests` **7 / 7**, `./build.sh`, and `scripts/check-truffly.sh` passed.

## Phase 3.2.4 results (December 25, 2026)

### Changes implemented

- **`ResourcePolicy` (`DigUpKit/ResourcePolicy.swift`):** Added a pure, cross-platform, unit-testable policy mapping `ResourceSignals` (Low Power Mode, thermal level, AC/battery, `indexOnBattery`, memory pressure level, active search) to `ResourceDecision` (`backfillBlocker`, cooperative `throttleMs`, `stopHelper`). Zero monitoring of other applications.
  - Active search (`SearchPanel` open or 2 s pulse after any `Engine` search): `250 ms` inter-batch backfill delay.
  - Thermal `.fair`: `100 ms` delay; `.serious` / `.critical`: pauses backfill (`"Mac is warm"`).
  - Battery with `indexOnBattery == true`: `150 ms` delay; with `indexOnBattery == false`: pauses backfill (`"on battery"`).
  - Low Power Mode: pauses backfill (`"Low Power Mode"`).
  - Memory pressure `.warning`: clears caches, releases loaded vectors, pauses backfill (`"high memory pressure"`, which also stops cloud thumbnail backfill via `AppController`), and sets `250 ms` delay.
  - Memory pressure `.critical`: additionally stops the warm query encoder and exits the indexing helper process to immediately reclaim memory, resuming when `.normal` arrives.
- **Cooperative helper pacing (`Indexer`, `IndexService`, `digup` CLI):** Added `batchDelayMs` (sliced in <= 50 ms sleeps checking `shouldStop()`), startup flag `--throttle-ms N`, and live stdin command `throttle <ms>`.
- **Signal wiring (`PowerPolicy`, `Engine`, `AppController`, `SearchPanel`):** Forwarded full `ResourceSignals` from `PowerPolicy`, expanded `DispatchSourceMemoryPressure` to `[.normal, .warning, .critical]`, and connected `SearchPanel.show()/hide()` plus 2 s search pulses to `Engine`.

### Verification

- `DigUpKitTests` **156 / 156** (including new `ResourcePolicyTests`), `LlamaRuntimeTests` **7 / 7**, `./build.sh`, `scripts/check-truffly.sh`, and isolated `index-service --throttle-ms` protocol smoke test passed.

## Phase 3.2.6 results — 1M-vector stress test (December 25, 2026)

Re-run at any time:

```bash
scripts/stress-million.sh --vectors 1000000 --cycles 10 --soak 100 --out build.noindex/bench/phase-3.2.6-stress.json
```

Raw JSON output: `build.noindex/bench/phase-3.2.6-stress.json` (`1,000,000` vectors, `545,811` files, `1,745,811` segments, `2,652.5 MiB` SQLite DB, populated in `20.7 s`).

| Stress check | Result |
| --- | --- |
| 10× `loadSnapshot` → search → `releaseVectors` | Reclaimed **1,489.5 MiB** on every cycle; `released` plateaued `54.3 → 61.7 MiB` (`+4.27 MiB` from cycle 2 to cycle 10); load p50 **1,174 ms** (max 1,278 ms) |
| Background preload overlap | **1,243 keyword queries** ran concurrently during the **1,299 ms** snapshot load: p50 **1.01 ms**, max **3.07 ms** |
| 100-query mixed soak | `sem` p50 **28.9 ms** / p99 **31.8 ms** · `rare` p50 **28.9 ms** · `common` p50 **610.1 ms** · `multi` p50 **775.8 ms** · `win` (`searchWithCounts`) p50 **809.1 ms** |
| Soak memory stability (query 10 → 100) | `1,557.2 → 1,559.5 MiB` (**Δ +2.4 MiB**) |
| Consistency & cancellation | `rareFound = true` · `searchWithCountsOK = true` · `cancelLatency = 0.000 ms` |
| Concurrent writer (200 live vectors, 20 txns) + active reader | **0 writer errors** · reader p50 **37.5 ms** / max **61.4 ms** · `reloadIfChanged()` reached exact **1,000,200** vectors |
| Full `CloudThumbnails.scan()` pagination | **465,811 rows across 1,820 pages in 147.4 ms** (~0.08 ms/page) |
| `PRAGMA quick_check` | **`ok`** |

- Note: In the first stress run, keeping `let snap` in loop scope prevented deallocation during `releaseVectors()`. Scoping `snap` inside `do { ... }` and adding an explicit `>= 1,000 MiB` reclamation assertion confirmed `munmap` returns **1,489.5 MiB** immediately on every cycle.
