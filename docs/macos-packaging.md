# Truffly macOS packaging

Run from the repository root on a Mac with full Xcode, the native build prerequisites and uv. The layout helper uses ds-store 1.3.1 in an isolated uv environment. The first run may download build dependencies. Finder automation is unnecessary.

## Local rehearsal

Run `scripts/release-preflight.sh` before requesting distribution approval. Supply an absolute local model directory as the sole argument for an additional isolated index and search smoke test. The command checks metadata and channel guards, builds an ad hoc app and a development DMG, checks the mounted copy, verifies SHA-256, confirms the release signature check rejects the ad hoc app, then runs Swift tests serially. It ignores local signing preferences. Inspect skipped model tests separately.

Use `scripts/test-macos-release.sh` for a quick guard check or `scripts/release.sh development` for just the local package. Standalone `./build.sh` still honors local signing preferences. Avoid concurrent package jobs in one checkout because they share the staging app.

## Version policy

Edit the numeric short version, build and beta sequence in `Resources/Info.plist`. Increment the build for each distributed binary across channels. Increment the beta sequence for each beta of the same version. The resolver accepts VERSION, BUILD_NUMBER and BETA_NUMBER overrides for a single invocation. Use the same environment for separate build and check commands. The packaged plist contains TrufflyDisplayVersion and TrufflyChannel alongside the numeric Apple fields. The source-only TrufflyBetaNumber is removed.

| Channel | Display version with current defaults | Signing |
| --- | --- | --- |
| development | 0.1.0-dev.2 | Ad hoc app, unsigned image |
| beta | 0.1.0-beta.1 | Developer ID and notarization |
| stable | 0.1.0 | Developer ID and notarization |

The beta tag would be `v0.1.0-beta.1`. All channels share the same bundle identifier. Use a separate test machine or account for install testing.

## Distribution gate

Only after independent authorization, a release operator can run `scripts/release.sh beta` or `scripts/release.sh stable` with SIGN_ID and NOTARY_PROFILE already configured. Both submit the app and DMG to Apple, staple and validate both tickets, and assess Gatekeeper. There is no automatic promotion, upload to GitHub, tag creation or update feed generation.

Each successful run writes `Truffly-<display-version>.dmg` and its `.dmg.sha256` sidecar in `build.noindex/release/<channel>/`. Rebuilding the same display version replaces that pair. From the beta directory run `shasum -a 256 -c Truffly-0.1.0-beta.1.dmg.sha256`. Compare against a trusted checksum. Check Finder layout and drag installation, offline launch, permissions, uninstall and coexistence with DigUp on a clean Mac before distribution.
