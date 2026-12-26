#!/bin/bash
# Explicit distribution channels require Developer ID and notarization.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# == 1 ]] || { echo 'Usage: scripts/release.sh development|beta|stable' >&2; exit 1; }
CHANNEL=$1
source scripts/macos-version.sh
[[ -z "${APPCAST:-}" && -z "${BUNDLE_ID:-}" ]] || { echo 'Updater and bundle overrides are disabled' >&2; exit 1; }
unset CHECK_APP
if [[ "$CHANNEL" == development ]]; then
  export RELEASE=0 SIGN_ID=-
else
  [[ "${SIGN_ID:-}" == "Developer ID Application: "?* && -n "${NOTARY_PROFILE:-}" ]] || {
    echo 'Developer ID Application and NOTARY_PROFILE required' >&2
    exit 1
  }
  export RELEASE=1
fi
APP=build.noindex/Truffly.app
OUT="build.noindex/release/$CHANNEL"
mkdir -p "$OUT"
work=$(mktemp -d "$OUT/.package.XXXXXX")
mount="$PWD/$work/mounted"
attached=0
cleanup() {
  if [[ "$attached" == 1 ]]; then hdiutil detach "$mount" || return 1; fi
  rm -rf "$work"
}
trap cleanup EXIT
stage="$work/stage"
mkdir "$stage"
uv run --no-project --with ds-store==1.3.1 python scripts/dmg-layout.py "$stage"
./build.sh
scripts/check-truffly.sh

notarize() {
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$2"
  xcrun stapler validate "$2"
}
if [[ "$RELEASE" == 1 ]]; then
  ditto -c -k --keepParent "$APP" "$work/Truffly.zip"
  notarize "$work/Truffly.zip" "$APP"
  spctl --assess --type execute --verbose=2 "$APP"
fi
ditto "$APP" "$stage/Truffly.app"
ln -s /Applications "$stage/Applications"
name="Truffly-$DISPLAY_VERSION.dmg"
dmg="$work/$name"
hdiutil create -quiet -volname Truffly -srcfolder "$stage" -fs HFS+ -format ULFO "$dmg"
if [[ "$RELEASE" == 1 ]]; then
  codesign --force --sign "$SIGN_ID" --timestamp "$dmg"
  notarize "$dmg" "$dmg"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
fi
hdiutil verify -quiet "$dmg"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$dmg"
attached=1
[[ -f "$mount/.DS_Store" && "$(readlink "$mount/Applications")" == /Applications ]]
CHECK_APP="$mount/Truffly.app" scripts/check-truffly.sh
hdiutil detach -quiet "$mount"
attached=0
(cd "$work" && shasum -a 256 "$name" > "$name.sha256" && shasum -a 256 -c "$name.sha256")
mv "$dmg" "$dmg.sha256" "$OUT/"
echo "Verified $OUT/$name (build $BUILD_NUMBER)"
