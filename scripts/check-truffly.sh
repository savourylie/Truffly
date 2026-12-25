#!/bin/bash
# Run after ./build.sh. Optional argument: local model directory for an isolated search smoke test.
set -euo pipefail
cd "$(dirname "$0")/.."
app=build.noindex/Truffly.app
plist="$app/Contents/Info.plist"
helper="$app/Contents/Helpers/truffly"
codesign --verify --strict --deep "$app"
[[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == io.github.savourylie.Truffly ]]
[[ "$(plutil -extract CFBundleExecutable raw "$plist")" == Truffly ]]
[[ -x "$helper" && -x "$app/Contents/MacOS/Truffly" ]]
if plutil -p "$plist" | grep -E 'SUFeedURL|SUPublicEDKey' || otool -L "$app/Contents/MacOS/Truffly" | grep Sparkle; then
  echo 'Unexpected upstream updater' >&2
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
