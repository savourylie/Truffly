#!/bin/bash
# Safe local rehearsal. Never select a distribution identity or contact a notary.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -le 1 ]] || { echo 'Usage: scripts/release-preflight.sh [model-directory]' >&2; exit 1; }
unset CHECK_APP SIGN_ID NOTARY_PROFILE
export CHANNEL=development RELEASE=0
source scripts/macos-version.sh
scripts/test-macos-release.sh
scripts/release.sh development
if RELEASE=1 scripts/check-truffly.sh >build.noindex/release/rejection.log 2>&1; then
  echo 'Ad hoc app passed distribution checks' >&2
  exit 1
fi
grep -q 'Developer ID Application signature required' build.noindex/release/rejection.log
if [[ $# == 1 ]]; then scripts/check-truffly.sh "$1"; fi
swift test --no-parallel
echo "Local preflight passed for $DISPLAY_VERSION"
