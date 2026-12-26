# Truffly release readiness

Assessment on 2026-12-26 against main at a12f58a. This review covers the native macOS package and the 97 open Dependabot alerts at that revision. It does not certify the absence of other vulnerabilities. In particular, GitHub's lockfile alerts do not cover every component of the pinned native llama.cpp build.

## Dependency review

The 97 alerts represented 96 advisory IDs. The Python reference worker accounted for 88 alerts, including six critical alerts. The Tauri shell accounted for nine, including one critical alert. Neither ships in the native Mac app. The helper uses llama.cpp. The Python reference worker can still be selected for developer evaluations.

- Updated the worker to Transformers 5.25.0, Pillow 13.0.0, filelock 4.7.0, certifi 2026.11.20 and opentelemetry-api 1.46.2. Verified a locked install and offline imports, not model parity.
- Updated cookie to 0.18.4. Removed the legacy shell's DigUp update feed, installer and updater dependency. This removes zip and rustls from the shell lockfile, including the [critical zip advisory](https://github.com/advisories/GHSA-m665-v7pm-7grj). Manual distribution only. The legacy shell still uses DigUp identity and must not be published as Truffly.
- Comparing the resolved versions with the original GitHub advisory ranges leaves two medium alerts. Verify the actual count on the default branch after merge. Keep both alerts open.

| Remaining advisory | Exposure and next action |
| --- | --- |
| [Pillow ImageMath](https://github.com/advisories/GHSA-rr9w-vmjp-9cg9) | Version 13.0.0 is affected. GitHub listed no patched version. No direct ImageMath call found in the worker. Use trusted evaluation fixtures and update when patched. |
| [GLib VariantStrIter](https://github.com/advisories/GHSA-wrw7-89jp-8q8g) | Linux GTK 0.18 and Tauri pull in glib 0.18.5. No direct VariantStrIter call found in the shell. Migrate the GTK dependency chain to glib 0.20 or later before Linux distribution. |

## macOS release checks

For current commands and channel policy, see [macOS packaging](macos-packaging.md). The following records the earlier review.

- Run `./build.sh`, `scripts/check-truffly.sh` and `swift test --no-parallel`. Pass a local model directory to the check script for an isolated index and search test.
- The local ad hoc package must pass development checks and fail `RELEASE=1 scripts/check-truffly.sh`. Release mode requires a timestamp and matching Developer ID Application teams on both executables. The check verifies the bundle identity, hardened runtime, acknowledgements and absence of legacy update settings and unexpected payloads.
- GitHub reported no open secret scanning alerts at review time. Push protection and Dependabot security updates were enabled. Required main checks were macos, linux and shell.
- Before distribution, review native dependency updates, rerun the default-branch alert review, then use scripts/release.sh with a Developer ID and notary profile. Validate the signed DMG on a clean Mac including offline Gatekeeper launch, permission denial, uninstall and coexistence with DigUp. No production signing, notarization or publication was performed in this review.
