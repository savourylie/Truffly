# Contributing to Truffly

Thanks for your interest in Truffly! Truffly is an independent, local-first macOS AI file search app derived from
[DigUp](https://github.com/ARahim3/DigUp) (MIT license). Releases currently focus on macOS while keeping the shared
search engine portable across platforms.

## Open an issue first

For new features, architecture changes, or anything touching storage schemas, cloud behavior, or privacy, please open an
issue before writing code. That helps align on direction early and avoid duplicate work.

Small, clear fixes — bugs, tests, compiler warnings, benchmark improvements, multilingual eval cases, or documentation
— can go straight to a pull request.

## Pull requests

Keep each PR focused on a single fix, feature, or refactor:

- **Separate layers when possible:** keep engine changes (`Sources/DigUpKit`), helper protocol changes
  (`Sources/digup`), macOS UI changes (`Sources/DigUpApp`), and docs/scripts in distinct PRs so reviews stay small.
- **Keep `Sources/DigUpKit` Truffly-agnostic when practical:** avoiding branding or app-identity assumptions in the
  engine makes it easier to compare performance and share fixes with upstream DigUp.
- **Preserve index compatibility:** do not bump `IndexStore` `user_version` (currently `5`) or force re-indexing
  without prior agreement in an issue.
- **Local-first only:** changes that introduce telemetry, tracking, or outbound cloud services (other than optional
  user-enabled model downloads) are out of scope.
- **Never commit personal data:** keep real paths, file names, logs, and local eval fixtures (`evals/*.local.json`) out
  of commits.

### Checks to run

```bash
swift test
./build.sh
scripts/check-truffly.sh
```

- If you change search ranking or query behavior, run `evals/` before and after and include both results.
- If you change performance, caching, or memory behavior, run `scripts/bench-large-index.sh` before and after on the
  same machine and include the numbers (see `docs/performance-baseline.md`).
- If you change `Sources/DigUpApp` UI, include before/after screenshots.
- If you touch `shell/` (legacy/portable Tauri shell), run `cargo test` in `shell/src-tauri`.

## Where things are

- `Sources/DigUpKit` — shared Swift search engine: crawler, extractors, SQLite/FTS5 index store, `Searcher`,
  `Indexer`, `ResourcePolicy`. Platform-specific pieces live under `Platform/Apple` and `Platform/Portable`.
- `Sources/LlamaRuntime` — EmbeddingGemma 2 runtime built on `llama.cpp`.
- `Sources/digup` — developer CLI and helper process (`index-service`, `search-service`, `worker`, `download-model`).
- `Sources/DigUpApp` — native macOS SwiftUI + AppKit app (menubar, global hotkey panel, search window, settings).
- `scripts/bench-large-index.sh` — isolated synthetic benchmark harness (10k to 1M vectors; never touches real indexes).
- `docs/` — architecture, independence plan, and performance baselines.
- `shell/` — portable Tauri shell source retained from DigUp (not currently shipped by Truffly).

## Updating portable engine dependencies

`scripts/fetch-vendor.sh` verifies SQLite, miniz, PDFium (each supported platform), and stb downloads against the
reviewed SHA-256 pins in `scripts/vendor-checksums.json` before extraction or installation. When changing a version,
review its upstream release and update the corresponding hashes in the same commit. Never obtain an expected hash from
the same untrusted download at build time.

## Reporting a bug

Include your Mac model (chip and memory), macOS version, Truffly version, what you did or searched for, and what you
expected instead. Useful logs live in:

- Mac: `~/Library/Application Support/Truffly/index.noindex` (`app.log`, `indexer.log`, `worker.log`, `worker-query.log`)

Logs can contain file names and search queries, so review them before pasting.

For security vulnerabilities, please use "Report a vulnerability" on the repository's Security tab instead of opening a
public issue.
