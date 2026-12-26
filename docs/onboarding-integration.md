# Native onboarding integration

Get Started starts the existing model download and folder estimates. Start Indexing applies the selection. Open Search passes an empty query to the search window. Each example passes its visible text through the same completion path. Closing the window with the red button keeps the existing setup behavior.

The UI reads ModelFiles.totalBytes, ModelDownload.phase, AppModel.statusLine and both unreadableRoots arrays. No engine changes are included. The status line can prioritize download state over idle index counts. The core team should confirm when changed macOS permissions are detected and whether estimates can refresh without relaunching. The UI currently advises reopening Truffly. Model readiness does not guarantee that any file has searchable content.

## Verification

Run from the repository root on macOS with Swift 6.

```sh
swift build --target DigUpApp
out=$(mktemp -d)
swiftc -swift-version 6 Sources/DigUpApp/FirstSearch.swift Tests/OnboardingUI/main.swift -o "$out/check"
"$out/check"
```

The UI check extracts text from offscreen SwiftUI PDF renders at onboarding width. It covers model availability and denied access independently. It does not operate system prompts or run the engine.

For integration testing, use a fresh macOS test account and a fixture folder with a receipt document. With VoiceOver and keyboard navigation, check step headings, folder selection, disabled continuation with no selection, and the privacy settings link after denial. Interrupt the model download and check automatic retry and Retry Now. Verify a failed download offers Try Again and Use Files. Select a filename example before model readiness and confirm the query opens in Search. Repeat after indexing with a descriptive example and verify a matching result. In a separate run, use Return on Open Search and verify the empty field has focus.
