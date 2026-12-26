#!/bin/bash
# Compiles and runs the deterministic synthetic multilingual / CJK keyword/FTS5 + SearchText evaluation.
# Never touches ~/Library/Application Support/DigUp or ~/Library/Application Support/Truffly,
# never accesses cloud files, and requires no model download.
#
# Usage:
#   scripts/eval-multilingual.sh [--corpus scripts/eval/multilingual_corpus.json] [--out build.noindex/eval/report.json]
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "$(uname -s)" == "Darwin" && -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

# Build DigUpKit in release mode so DigUpKit.o and DigUpKit.swiftmodule are up to date.
swift build -c release --product DigUpKit

BUILD_DIR="build.noindex/eval"
mkdir -p "$BUILD_DIR"
BIN="$BUILD_DIR/multilingual-eval"

# Match the host platform/architecture flags needed to link DigUpKit.o cleanly.
if [[ "$(uname -s)" == "Darwin" ]]; then
  ARCH="$(uname -m)"
  swiftc -O -swift-version 6 \
    -target "${ARCH}-apple-macosx14.0" \
    -I .build/release \
    .build/release/DigUpKit.o \
    scripts/eval/MultilingualEval.swift \
    -lsqlite3 \
    -o "$BIN"
else
  # On Linux, link against the SPM-built DigUpKit archive/objects via swiftc.
  LIB_DIR=".build/release"
  LINK_OBJS=("$LIB_DIR/DigUpKit.o")
  for extra in "$LIB_DIR"/CSQLite.build/*.o "$LIB_DIR"/CStb.build/*.o "$LIB_DIR"/CMiniz.build/*.o; do
    [[ -f "$extra" ]] && LINK_OBJS+=("$extra")
  done
  swiftc -O -swift-version 6 \
    -I "$LIB_DIR" \
    "${LINK_OBJS[@]}" \
    scripts/eval/MultilingualEval.swift \
    -lm -lpthread -ldl \
    -o "$BIN"
fi

exec "$BIN" "$@"
