#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for script in build.sh scripts/{release,macos-version,check-truffly,release-preflight,test-macos-release}.sh; do
  bash -n "$script"
done
plutil -lint Resources/Info.plist
unset VERSION BUILD_NUMBER BETA_NUMBER SIGN_ID NOTARY_PROFILE APPCAST BUNDLE_ID
metadata() {
  env "$@" bash -eu -c 'source scripts/macos-version.sh; echo "$DISPLAY_VERSION ($BUILD_NUMBER)"'
}
reject() {
  if "$@" >/dev/null 2>&1; then echo "Unexpected success: $*" >&2; exit 1; fi
}
version=$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)
build=$(plutil -extract CFBundleVersion raw Resources/Info.plist)
beta=$(plutil -extract TrufflyBetaNumber raw Resources/Info.plist)
[[ "$(metadata CHANNEL=development)" == "$version-dev.$build ($build)" ]]
[[ "$(metadata CHANNEL=beta)" == "$version-beta.$beta ($build)" ]]
[[ "$(metadata CHANNEL=stable)" == "$version ($build)" ]]
[[ "$(metadata CHANNEL=beta VERSION=2.4.0 BETA_NUMBER=3 BUILD_NUMBER=42)" == '2.4.0-beta.3 (42)' ]]
reject metadata CHANNEL=nightly
reject metadata CHANNEL=beta BETA_NUMBER=0
reject metadata CHANNEL=stable VERSION=1.2.3-beta.1
reject metadata CHANNEL=development BUILD_NUMBER=../1
reject scripts/release.sh
reject scripts/release.sh beta
reject scripts/release.sh stable
reject env APPCAST=disabled scripts/release.sh development
echo 'Release metadata and guard checks passed'
