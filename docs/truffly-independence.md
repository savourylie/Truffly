# Truffly independence plan

This plan started on December 25, 2026 from local/cloud-integrated (`bac411d`) and upstream main (`dc2651a`). The verification record below documents progress against the original plan.

The first release should let people run DigUp and Truffly side by side, compare results on their own files and return to DigUp at any time. Focus releases on macOS while retaining the other platforms’ source code. Keep the search engine and internal Swift module names stable for performance comparisons and upstream fixes.

## Local verification on December 25, 2026

- The private repository at savourylie/Truffly preserves the integration history on main. The local tag `truffly-baseline-bac411d` marks the starting point. Publishing workflows are disabled and CI remains active. A full history and license review is still pending before public release.
- The macOS alpha uses version 0.1.0, build 1, bundle ID `io.github.savourylie.Truffly` and shortcut ⌥⇧⌘Space. The development script uses its own defaults suite and `.dev/truffly`. Use `BUNDLE_ID=io.github.savourylie.Truffly.dev ./build.sh` for a separate development identity. The original icon was retained until the branding phase.
- Upstream passed 118 tests, the integration branch passed 149 and Truffly passed 150. A clean source export built and signed successfully with an ad hoc signature using the existing Vendor/llama static library. Third-party libraries were not rebuilt.
- Both apps ran simultaneously with isolated settings and model copies. Each indexed two files, registered a distinct shortcut and quit normally. Truffly had no update menu item. The CLI defaulted to Truffly/index.noindex. Upstream, the local release build and Truffly all ranked cat.txt first for “sleeping cat”. Indexing two documents took about five seconds per run. These samples do not measure large-index performance.
- Run `./build.sh`, then `scripts/check-truffly.sh`. Pass a model directory to include a search test. Installation, removal, login items and denied permissions still need verification.

## 1. Preserve the work and establish a release branch

- [ ] Check the working tree and Vendor/llama.cpp. Tag the full integration commit locally. Review all 11 additional commits and the history for private paths, fixtures and credentials before publishing.
- [ ] On the same Mac, follow .github/workflows/ci.yml to build llama, run `swift build -c release` and `swift test`. Record existing failures, search results on identical samples, indexing time and disk use for both baselines.
- [ ] Create savourylie/Truffly with the integration history on main. Keep the existing fork for contributions and ARahim3/DigUp as upstream. Push only selected branches. Exclude old tags, releases and private branches. Check workflows before the first push.
- [ ] Keep macOS CI. Disable or adapt publishing in homebrew.yml, packages.yml and website.yml. Check issue templates and security reporting links. Rebuild from a fresh checkout to verify vendor dependencies.

## 2. Run both apps safely

| Area | Implementation | Acceptance test |
| --- | --- | --- |
| Identity | Update Resources/Info.plist, build.sh, scripts/dev-run.sh and DebugHooks.swift. Match the executable to Truffly.app and its plist. Confirm the proposed bundle ID and .dev suffix before production signing. | Starting, quitting or relaunching a development build leaves the other app running. |
| Storage | Use ~/Library/Application Support/Truffly in AppSettings.swift and DigUpKit/Platform/Portable.swift. Check ModelFiles.installed, CLI, worker, logs and environment variables. | GUI and CLI share the new index. Each app has separate preferences and writable data. |
| System integration | Separate defaults, login items, debug clipboard and folder permissions. Offer a replacement if Cmd+Shift+Space is taken. | Show conflicts and allow folder selection again after access is denied. |
| Updates | Remove SUFeedURL and SUPublicEDKey before launch. Disable Sparkle startup and manual checks in Updates.swift. | Launch offline and confirm no requests to the upstream update feed when online. |

### Migration

Start with fresh settings. Ask users to choose folders and exclusions before scanning. Explain disk use and cloud downloads. Start with local files. Leave the old writable database, permissions and models untouched. A future importer should copy only selected settings and verify model versions and checksums. DigUp must retain its data after Truffly is removed.

## 3. Private alpha 0.1.0-alpha.1

- [ ] Update icons, menus, onboarding, permission prompts, settings, About, errors, CLI help and README. Preserve LICENSE and credit DigUp in About and README. Review scripts/notices.py and redistribution terms for models and bundled binaries.
- [ ] Compare results on fixed local samples. Cover Chinese input composition, text and image search, file edits and deletion, and incremental indexing after restart. Investigate latency or memory regressions.
- [ ] Test cloud behavior with disposable files under slow connections, disconnections, individual failures, cancellation and restart. Verify thumbnail recovery and download cancellation. Preserve edited and previously local files. Keep unverified automatic handling disabled.
- [ ] With DigUp closed, compare checksums of its settings and index before and after testing. Test concurrent use and removal. Stop distribution on failure and preserve the previous build and logs.

## 4. Public beta 0.1.0-beta.1

- [ ] Confirm the name, publishing account and support channel. Update app paths, DMG paths and version sources in scripts/release.sh. Sign with a dedicated Developer ID, notarize and staple. Verify download and Gatekeeper launch in a clean account.
- [ ] Start with manual DMG downloads. Track automatic updates separately. Generate dedicated Sparkle keys and protect the private key in the signing environment. Rebuild appcast.xml and change the download origins in scripts/appcast.py and scripts/update-feed.py. Exclude DigUp releases.
- [ ] Before enabling updates, test upgrades between consecutive builds, rejection of invalid signatures, retries after outages and preference retention. Keep the previous signed installer. Rebuild incompatible indexes in separate directories when rolling back.
- [ ] Review upstream and dependencies monthly. Assess security fixes as they arrive. Select applicable changes individually and run regression tests. Revisit Homebrew, Windows, Linux and internal module names after the first stable release.

## First pull request

Limit the first change to baseline tests, publishing isolation, app identity, storage, removal of upstream updates and coexistence tests. Use a temporary icon. Keep search algorithms, index formats and cloud download behavior unchanged. Both apps should build separate indexes on the same Mac, and DigUp should continue to work after Truffly is removed.
