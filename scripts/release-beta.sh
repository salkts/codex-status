#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_VERSION="${1:?usage: release-beta.sh BASE_VERSION BUILD_NUMBER BETA_NUMBER}"
BUILD_NUMBER="${2:?usage: release-beta.sh BASE_VERSION BUILD_NUMBER BETA_NUMBER}"
BETA_NUMBER="${3:?usage: release-beta.sh BASE_VERSION BUILD_NUMBER BETA_NUMBER}"
DISPLAY_VERSION="${BASE_VERSION}-beta.${BETA_NUMBER}"
TAG="v$DISPLAY_VERSION"
DIST="$ROOT/dist"
APP="$ROOT/build/Codex Status.app"
ARCHIVE_NAME="Codex-Status-${DISPLAY_VERSION}.zip"
DMG_NAME="Codex-Status-${DISPLAY_VERSION}.dmg"
ARCHIVE="$DIST/$ARCHIVE_NAME"
DMG="$DIST/$DMG_NAME"
CHECKSUMS="$DIST/SHA256SUMS.txt"
APPCAST="$ROOT/appcast.xml"
GENERATED_APPCAST="$DIST/appcast.xml"
SPARKLE_PRIVATE_KEY="${SPARKLE_PRIVATE_KEY:-$HOME/Library/Application Support/Codex Status Release/sparkle-ed25519-key}"
PUBLISH="${PUBLISH:-0}"

SOURCE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/Info.plist")"
SOURCE_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT/Info.plist")"
if [[ "$BASE_VERSION" != "$SOURCE_VERSION" || "$BUILD_NUMBER" != "$SOURCE_BUILD" ]]; then
  echo "Beta arguments must match Info.plist ($SOURCE_VERSION build $SOURCE_BUILD)." >&2
  exit 1
fi

for command in codesign curl git hdiutil lipo openssl shasum swiftc xmllint; do
  command -v "$command" >/dev/null || {
    echo "Missing required command: $command" >&2
    exit 1
  }
done

if [[ ! -f "$SPARKLE_PRIVATE_KEY" ]]; then
  echo "Missing Sparkle signing key: $SPARKLE_PRIVATE_KEY" >&2
  exit 1
fi
KEY_MODE="$(stat -f '%Lp' "$SPARKLE_PRIVATE_KEY")"
if (( (8#$KEY_MODE & 8#077) != 0 )); then
  echo "Sparkle signing key must not be accessible by group or others." >&2
  exit 1
fi

if [[ -n "$(git -C "$ROOT" status --porcelain)" ]]; then
  echo "Beta release requires a clean worktree." >&2
  exit 1
fi

if [[ "$PUBLISH" == "1" ]]; then
  command -v gh >/dev/null || {
    echo "Publishing requires the GitHub CLI (gh)." >&2
    exit 1
  }
  gh auth status >/dev/null
  [[ "$(git -C "$ROOT" branch --show-current)" == "main" ]] || {
    echo "Publishing must run from main." >&2
    exit 1
  }
  git -C "$ROOT" fetch --quiet origin main
  [[ "$(git -C "$ROOT" rev-parse HEAD)" == "$(git -C "$ROOT" rev-parse origin/main)" ]] || {
    echo "Local main must exactly match origin/main before publishing." >&2
    exit 1
  }
  if gh release view "$TAG" --repo salkts/codex-status >/dev/null 2>&1; then
    echo "GitHub release already exists: $TAG" >&2
    exit 1
  fi
fi

"$ROOT/scripts/fetch-sparkle.sh"
rm -rf "$DIST"
mkdir -p "$DIST"

VERSION="$DISPLAY_VERSION" BUILD_NUMBER="$BUILD_NUMBER" UNIVERSAL=1 "$ROOT/build.sh"

codesign --verify --deep --strict --verbose=2 "$APP"
SIGNING_DETAILS="$(codesign -dv --verbose=4 "$APP" 2>&1)"
grep -Fq 'Signature=adhoc' <<<"$SIGNING_DETAILS" || {
  echo "Beta app must be ad-hoc signed, not Developer ID signed." >&2
  exit 1
}
ARCHITECTURES="$(lipo -archs "$APP/Contents/MacOS/CodexStatus")"
[[ "$ARCHITECTURES" == *arm64* && "$ARCHITECTURES" == *x86_64* ]] || {
  echo "Beta app is not universal: $ARCHITECTURES" >&2
  exit 1
}

ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"

STAGE="$DIST/dmg-root"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Codex Status Beta" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
hdiutil verify "$DMG"

(
  cd "$DIST"
  shasum -a 256 "$ARCHIVE_NAME" "$DMG_NAME" > "$(basename "$CHECKSUMS")"
)

APPCAST_DIR="$(mktemp -d -t codex-status-beta-appcast)"
VERIFY_DIR="$(mktemp -d -t codex-status-beta-verify)"
trap 'rm -rf "$APPCAST_DIR" "$VERIFY_DIR"' EXIT
cp "$ARCHIVE" "$APPCAST_DIR/"
cp "$APPCAST" "$GENERATED_APPCAST"
"$ROOT/vendor/Sparkle/bin/generate_appcast" \
  --ed-key-file "$SPARKLE_PRIVATE_KEY" \
  --download-url-prefix "https://github.com/salkts/codex-status/releases/download/$TAG/" \
  --link "https://github.com/salkts/codex-status/releases/tag/$TAG" \
  --maximum-versions 1 \
  --maximum-deltas 0 \
  -o "$GENERATED_APPCAST" \
  "$APPCAST_DIR"

SIGNATURE="$(xmllint --xpath 'string(//*[local-name()="enclosure"]/@*[local-name()="edSignature"])' "$GENERATED_APPCAST")"
if [[ -z "$SIGNATURE" ]]; then
  echo "Generated beta appcast is missing the Sparkle EdDSA signature." >&2
  exit 1
fi
"$ROOT/vendor/Sparkle/bin/sign_update" --ed-key-file "$SPARKLE_PRIVATE_KEY" --verify "$ARCHIVE" "$SIGNATURE"

echo "Unsigned beta artifacts are ready:"
echo "  $ARCHIVE"
echo "  $DMG"
echo "  $CHECKSUMS"
echo "  $GENERATED_APPCAST"

if [[ "$PUBLISH" != "1" ]]; then
  echo
  echo "Artifacts were not published. Re-run with PUBLISH=1 after reviewing them."
  exit 0
fi

NOTES="$DIST/release-notes.md"
cat > "$NOTES" <<EOF
## Unsigned beta

This beta is **not notarized by Apple**. Its Sparkle update archive is signed
with the project's Ed25519 release key, but macOS cannot identify the developer
on first launch.

### Install

1. Download \`$DMG_NAME\` from this release.
2. Drag **Codex Status** to **Applications**.
3. In Applications, Control-click **Codex Status** and choose **Open**.
4. If macOS still blocks it, open **System Settings > Privacy & Security** and
   choose **Open Anyway** for Codex Status.

Only download this beta from the official \`salkts/codex-status\` release page.
After this bootstrap install, future updates offered inside Codex Status are
verified with Sparkle's Ed25519 signature.

A later Developer ID release will replace this beta once Apple enrollment is
complete. That release must use a build number greater than \`$BUILD_NUMBER\`.
EOF

gh release create "$TAG" "$ARCHIVE" "$DMG" "$CHECKSUMS" \
  --repo salkts/codex-status \
  --target "$(git -C "$ROOT" rev-parse HEAD)" \
  --title "Codex Status $DISPLAY_VERSION" \
  --notes-file "$NOTES" \
  --prerelease

cp "$GENERATED_APPCAST" "$APPCAST"
git -C "$ROOT" add appcast.xml
if [[ "$(git -C "$ROOT" diff --cached --name-only)" != "appcast.xml" ]]; then
  echo "Refusing to publish an appcast commit containing other files." >&2
  exit 1
fi
git -C "$ROOT" commit -m "Publish appcast for $TAG"
git -C "$ROOT" push origin main

ASSET_BASE="https://github.com/salkts/codex-status/releases/download/$TAG"
curl --retry 5 --retry-delay 2 --retry-all-errors --fail --location --silent --show-error \
  --output "$VERIFY_DIR/$ARCHIVE_NAME" "$ASSET_BASE/$ARCHIVE_NAME"
curl --retry 5 --retry-delay 2 --retry-all-errors --fail --location --silent --show-error \
  --output "$VERIFY_DIR/$DMG_NAME" "$ASSET_BASE/$DMG_NAME"
curl --retry 5 --retry-delay 2 --retry-all-errors --fail --location --silent --show-error \
  --output "$VERIFY_DIR/appcast.xml" \
  "https://raw.githubusercontent.com/salkts/codex-status/main/appcast.xml?build=$BUILD_NUMBER"

(
  cd "$VERIFY_DIR"
  cp "$CHECKSUMS" SHA256SUMS.txt
  shasum -a 256 -c SHA256SUMS.txt
)
REMOTE_SIGNATURE="$(xmllint --xpath 'string(//*[local-name()="enclosure"]/@*[local-name()="edSignature"])' "$VERIFY_DIR/appcast.xml")"
"$ROOT/vendor/Sparkle/bin/sign_update" --ed-key-file "$SPARKLE_PRIVATE_KEY" --verify \
  "$VERIFY_DIR/$ARCHIVE_NAME" "$REMOTE_SIGNATURE"

echo "Published and remotely verified unsigned beta $TAG."
