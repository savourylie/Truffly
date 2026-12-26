<!-- Thanks for contributing to Truffly! For new features, schema changes, or cloud/privacy changes, link the issue first. -->

Issue: #

## What changed and why

## Layer(s) touched

- [ ] `Sources/DigUpKit` (search engine / storage / resource policy)
- [ ] `Sources/LlamaRuntime` (embedding runtime)
- [ ] `Sources/digup` (CLI / helper protocol)
- [ ] `Sources/DigUpApp` (macOS app UI)
- [ ] `scripts/` or `docs/`

## Verification

- [ ] `swift test` passed
- [ ] `./build.sh` and `scripts/check-truffly.sh` passed (if app/helper changed)
- [ ] `cargo test` in `shell/src-tauri` passed (if `shell/` changed)
- [ ] Schema compatibility: existing `user_version = 5` indexes still open without forced re-indexing
- [ ] Privacy: no telemetry, tracking, or unexpected network requests added

## Evidence (include when applicable)

- **Search quality** (`evals/` before and after):
- **Performance / memory** (`scripts/bench-large-index.sh` before and after on the same machine):
- **UI changes** (before/after screenshots):
