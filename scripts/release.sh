#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:?usage: release.sh VERSION BUILD_NUMBER}"
BUILD_NUMBER="${2:?usage: release.sh VERSION BUILD_NUMBER}"
TAG="v$VERSION"
IDENTITY="${DEVELOPER_ID_APPLICATION:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
DIST="$ROOT/dist"
APP="$ROOT/build/Codex Status.app"
ARCHIVE_NAME="Codex-Status-${VERSION}.zip"
ARCHIVE="$DIST/$ARCHIVE_NAME"
DMG="$DIST/Codex-Status-${VERSION}.dmg"
APPCAST="$ROOT/appcast.xml"
GENERATED_APPCAST="$DIST/appcast.xml"
SPARKLE_PRIVATE_KEY="${SPARKLE_PRIVATE_KEY:-$HOME/Library/Application Support/Codex Status Release/sparkle-ed25519-key}"
PUBLISH="${PUBLISH:-0}"

SOURCE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Info.plist")"
SOURCE_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT/Info.plist")"
if [[ "$VERSION" != "$SOURCE_VERSION" || "$BUILD_NUMBER" != "$SOURCE_BUILD" ]]; then
  echo "Release arguments must match Info.plist ($SOURCE_VERSION build $SOURCE_BUILD)." >&2
  exit 1
fi

PUBLISH="$PUBLISH" "$ROOT/scripts/release-preflight.sh"

if [[ "$PUBLISH" == "1" ]] && gh release view "$TAG" --repo salkts/codex-status >/dev/null 2>&1; then
  echo "GitHub release already exists: $TAG" >&2
  exit 1
fi

"$ROOT/scripts/fetch-sparkle.sh"
rm -rf "$DIST"
mkdir -p "$DIST"

VERSION="$VERSION" BUILD_NUMBER="$BUILD_NUMBER" UNIVERSAL=1 \
  CODE_SIGN_IDENTITY="$IDENTITY" "$ROOT/build.sh"

codesign --verify --deep --strict --verbose=2 "$APP"
ARCHITECTURES="$(lipo -archs "$APP/Contents/MacOS/CodexStatus")"
[[ "$ARCHITECTURES" == *arm64* && "$ARCHITECTURES" == *x86_64* ]] || {
  echo "Release app is not universal: $ARCHITECTURES" >&2
  exit 1
}
ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST/notarization.zip"
xcrun notarytool submit "$DIST/notarization.zip" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
rm -f "$DIST/notarization.zip"

ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"

STAGE="$DIST/dmg-root"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Codex Status" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
codesign --force --timestamp --sign "$IDENTITY" "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"

APPCAST_DIR="$(mktemp -d -t codex-status-appcast)"
trap 'rm -rf "$APPCAST_DIR"' EXIT
cp "$ARCHIVE" "$APPCAST_DIR/"
cp "$APPCAST" "$GENERATED_APPCAST"
"$ROOT/vendor/Sparkle/bin/generate_appcast" \
  --ed-key-file "$SPARKLE_PRIVATE_KEY" \
  --download-url-prefix "https://github.com/salkts/codex-status/releases/download/$TAG/" \
  --link "https://github.com/salkts/codex-status" \
  --maximum-versions 1 \
  --maximum-deltas 0 \
  -o "$GENERATED_APPCAST" \
  "$APPCAST_DIR"

SIGNATURE="$(xmllint --xpath 'string(//*[local-name()="enclosure"]/@*[local-name()="edSignature"])' "$GENERATED_APPCAST")"
if [[ -z "$SIGNATURE" ]]; then
  echo "Generated appcast is missing the Sparkle EdDSA signature." >&2
  exit 1
fi
"$ROOT/vendor/Sparkle/bin/sign_update" --ed-key-file "$SPARKLE_PRIVATE_KEY" --verify "$ARCHIVE" "$SIGNATURE"
spctl --assess --type execute --verbose=2 "$APP"
xcrun stapler validate "$APP"
xcrun stapler validate "$DMG"

echo "Release artifacts are ready:"
echo "  $ARCHIVE"
echo "  $DMG"
echo "  $GENERATED_APPCAST"

if [[ "$PUBLISH" != "1" ]]; then
  echo
  echo "Artifacts were not published. Re-run with PUBLISH=1 after reviewing them."
  exit 0
fi

gh release create "$TAG" "$ARCHIVE" "$DMG" \
  --repo salkts/codex-status \
  --target "$(git -C "$ROOT" rev-parse HEAD)" \
  --title "Codex Status $VERSION" \
  --generate-notes

cp "$GENERATED_APPCAST" "$APPCAST"
git -C "$ROOT" add appcast.xml
if [[ "$(git -C "$ROOT" diff --cached --name-only)" != "appcast.xml" ]]; then
  echo "Refusing to publish an appcast commit containing other files." >&2
  exit 1
fi
git -C "$ROOT" commit -m "Publish appcast for $TAG"
git -C "$ROOT" push origin main

ASSET_BASE="https://github.com/salkts/codex-status/releases/download/$TAG"
curl --retry 5 --retry-delay 2 --retry-all-errors --fail --location --silent --show-error --output /dev/null "$ASSET_BASE/$ARCHIVE_NAME"
curl --retry 5 --retry-delay 2 --retry-all-errors --fail --location --silent --show-error --output /dev/null "$ASSET_BASE/$(basename "$DMG")"
curl --retry 5 --retry-delay 2 --retry-all-errors --fail --location --silent --show-error --output /dev/null \
  "https://raw.githubusercontent.com/salkts/codex-status/main/appcast.xml?version=$BUILD_NUMBER"

echo "Published $TAG and its signed Sparkle appcast."
