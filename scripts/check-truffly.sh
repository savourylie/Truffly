#!/bin/bash
# Run after ./build.sh. Optional argument: local model directory for an isolated search smoke test.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/macos-version.sh
app="${CHECK_APP:-build.noindex/Truffly.app}"
plist="$app/Contents/Info.plist"
helper="$app/Contents/Helpers/truffly"
[[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" == "$VERSION" ]]
[[ "$(plutil -extract CFBundleVersion raw "$plist")" == "$BUILD_NUMBER" ]]
[[ "$(plutil -extract TrufflyChannel raw "$plist")" == "$CHANNEL" ]]
[[ "$(plutil -extract TrufflyDisplayVersion raw "$plist")" == "$DISPLAY_VERSION" ]]
codesign --verify --strict --deep "$app"
[[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == io.github.savourylie.Truffly ]]
[[ "$(plutil -extract CFBundleExecutable raw "$plist")" == Truffly ]]
[[ -x "$helper" && -x "$app/Contents/MacOS/Truffly" ]]
if plutil -p "$plist" | grep -E 'SUFeedURL|SUPublicEDKey' || otool -L "$app/Contents/MacOS/Truffly" | grep Sparkle; then
  echo 'Unexpected upstream updater' >&2
  exit 1
fi
cmp Resources/Acknowledgements.txt "$app/Contents/Resources/Acknowledgements.txt"
for binary in "$app/Contents/MacOS/Truffly" "$helper"; do
  details=$(codesign -dv --verbose=4 "$binary" 2>&1)
  grep -q 'flags=.*runtime' <<<"$details"
  if [[ "${RELEASE:-0}" == 1 ]]; then
    grep -q '^Authority=Developer ID Application:' <<<"$details" || {
      echo "Developer ID Application signature required for $binary" >&2
      exit 1
    }
    grep -q '^Timestamp=' <<<"$details"
    team=$(sed -n 's/^TeamIdentifier=//p' <<<"$details")
    [[ -n "$team" && "$team" != 'not set' && "$team" == "${app_team:-$team}" ]]
    app_team="$team"
  fi
done
# Only the two native executables belong in the macOS distribution.
unexpected=$(find "$app/Contents" \
  \( -type l -o \( -type f \( -perm -100 -o -perm -010 -o -perm -001 -o -name '*.py' -o -name '*.gguf' -o -name '*.sqlite*' \) \) \) \
  ! -path "$helper" ! -path "$app/Contents/MacOS/Truffly" -print)
if [[ -n "$unexpected" ]]; then
  echo "Unexpected bundle content: $unexpected" >&2
  exit 1
fi
[[ $# -gt 0 ]] || exit 0
export TRUFFLY_MODELS="$1"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
mkdir "$scratch/sample"
echo 'The orange cat is sleeping under a wooden table.' > "$scratch/sample/cat.txt"
echo 'An airplane flies across snowy mountains.' > "$scratch/sample/plane.txt"
"$helper" index "$scratch/sample" --index "$scratch/index"
"$helper" search sleeping cat --index "$scratch/index" | tee "$scratch/results"
grep -E '1\. +doc +cat\.txt' "$scratch/results"
