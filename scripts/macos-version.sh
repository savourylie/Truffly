# Source from the repository root. Keep the Apple version numeric across channels.
CHANNEL=${CHANNEL-development}
VERSION=${VERSION-$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)}
BUILD_NUMBER=${BUILD_NUMBER-$(plutil -extract CFBundleVersion raw Resources/Info.plist)}
if ! [[ "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ && "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]; then
  echo 'Expected a numeric X.Y.Z version and a positive build number' >&2
  exit 1
fi
case "$CHANNEL" in
  development) DISPLAY_VERSION="$VERSION-dev.$BUILD_NUMBER" ;;
  beta)
    BETA_NUMBER=${BETA_NUMBER-$(plutil -extract TrufflyBetaNumber raw Resources/Info.plist)}
    [[ "$BETA_NUMBER" =~ ^[1-9][0-9]*$ ]] || { echo 'Invalid beta number' >&2; exit 1; }
    DISPLAY_VERSION="$VERSION-beta.$BETA_NUMBER" ;;
  stable) DISPLAY_VERSION="$VERSION" ;;
  *) echo 'Expected development, beta or stable' >&2; exit 1 ;;
esac
export VERSION BUILD_NUMBER CHANNEL DISPLAY_VERSION
