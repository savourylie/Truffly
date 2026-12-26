#!/bin/bash
# Compiles and runs the isolated 1,000,000-vector stress test against release DigUpKit.
# Never touches real DigUp or Truffly indexes.
#
# Usage:
#   scripts/stress-million.sh [--vectors 1000000] [--cycles 10] [--soak 100] [--out path.json]
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

swift build -c release --product DigUpKit

BUILD_DIR="build.noindex/bench"
mkdir -p "$BUILD_DIR"
BIN="$BUILD_DIR/million-vector-stress"

swiftc -O -swift-version 6 \
  -target arm64-apple-macosx14.0 \
  -I .build/release \
  .build/release/DigUpKit.o \
  scripts/bench/MillionVectorStress.swift \
  -lsqlite3 \
  -o "$BIN"

exec "$BIN" "$@"
