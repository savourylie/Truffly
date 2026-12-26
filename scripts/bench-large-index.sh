#!/bin/bash
# Compiles and runs the isolated large-index benchmark harness against the release DigUpKit module.
# Never touches real DigUp or Truffly indexes.
#
# Usage:
#   scripts/bench-large-index.sh [--scales 10000,100000,500000,1000000] [--iters 15] [--out path.json] [--keep]
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# Ensure release DigUpKit.o and swiftmodule exist and are up to date.
swift build -c release --product DigUpKit

BUILD_DIR="build.noindex/bench"
mkdir -p "$BUILD_DIR"
BIN="$BUILD_DIR/large-index-bench"

swiftc -O -swift-version 6 \
  -target arm64-apple-macosx14.0 \
  -I .build/release \
  .build/release/DigUpKit.o \
  scripts/bench/LargeIndexBench.swift \
  -lsqlite3 \
  -o "$BIN"

exec "$BIN" "$@"
