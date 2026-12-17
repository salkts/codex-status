#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$ROOT/build"
SWIFTC_ARGS=(-Osize -whole-module-optimization -framework Cocoa)
if [[ "${BUNDLE_IDENTIFIER:-}" == "com.sal.codex-status.updater-test" || "${AUTO_UPDATE_TEST:-0}" == "1" ]]; then
  BUILD_DIR="${UPDATE_TEST_BUILD_DIR:?Missing temporary updater test build directory}"
  SWIFTC_ARGS+=(-D UPDATE_TEST)
fi
APP="$BUILD_DIR/Codex Status.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"

rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES"

if [[ "${WITH_SPARKLE:-1}" == "1" && -z "${SPARKLE_FRAMEWORK:-}" ]]; then
  "$ROOT/scripts/fetch-sparkle.sh"
  SPARKLE_FRAMEWORK="$ROOT/vendor/Sparkle/Sparkle.framework"
fi

if [[ -n "${SPARKLE_FRAMEWORK:-}" && -d "$SPARKLE_FRAMEWORK" ]]; then
  SWIFTC_ARGS+=(
    -F "$(dirname "$SPARKLE_FRAMEWORK")"
    -framework Sparkle
    -Xlinker -rpath
    -Xlinker "@executable_path/../Frameworks"
  )
fi

if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  SWIFT_SDK="$(xcrun --sdk macosx --show-sdk-path)"
  ARM_BINARY="$BUILD_DIR/CodexStatus-arm64"
  INTEL_BINARY="$BUILD_DIR/CodexStatus-x86_64"
  swiftc "${SWIFTC_ARGS[@]}" -sdk "$SWIFT_SDK" -target arm64-apple-macos12.0 "$ROOT"/Sources/*.swift -o "$ARM_BINARY"
  swiftc "${SWIFTC_ARGS[@]}" -sdk "$SWIFT_SDK" -target x86_64-apple-macos12.0 "$ROOT"/Sources/*.swift -o "$INTEL_BINARY"
  lipo -create "$ARM_BINARY" "$INTEL_BINARY" -output "$MACOS/CodexStatus"
  rm -f "$ARM_BINARY" "$INTEL_BINARY"
else
  swiftc "${SWIFTC_ARGS[@]}" "$ROOT"/Sources/*.swift -o "$MACOS/CodexStatus"
fi

cp "$ROOT/Info.plist" "$CONTENTS/Info.plist"
DEFAULT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CONTENTS/Info.plist")"
DEFAULT_BUILD_NUMBER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$CONTENTS/Info.plist")"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION:-$DEFAULT_VERSION}" "$CONTENTS/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER:-$DEFAULT_BUILD_NUMBER}" "$CONTENTS/Info.plist"
if [[ -n "${BUNDLE_IDENTIFIER:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_IDENTIFIER" "$CONTENTS/Info.plist"
fi
if [[ -n "${DISPLAY_NAME:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $DISPLAY_NAME" "$CONTENTS/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleName $DISPLAY_NAME" "$CONTENTS/Info.plist"
fi
if [[ -n "${FEED_URL:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :SUFeedURL $FEED_URL" "$CONTENTS/Info.plist"
fi
if [[ -n "${SPARKLE_PUBLIC_KEY:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $SPARKLE_PUBLIC_KEY" "$CONTENTS/Info.plist"
fi
if [[ "${ALLOW_LOCAL_HTTP:-0}" == "1" ]]; then
  /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" "$CONTENTS/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$CONTENTS/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Set :NSAppTransportSecurity:NSAllowsLocalNetworking true" "$CONTENTS/Info.plist"
fi
if [[ "${AUTO_UPDATE_TEST:-0}" == "1" ]]; then
  /usr/libexec/PlistBuddy -c "Add :CodexStatusAutoUpdateTest bool true" "$CONTENTS/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Set :CodexStatusAutoUpdateTest true" "$CONTENTS/Info.plist"
fi
GIT_COMMIT="$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || true)"
if [[ -n "$GIT_COMMIT" ]]; then
  /usr/libexec/PlistBuddy -c "Delete :CodexStatusGitCommit" "$CONTENTS/Info.plist" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :CodexStatusGitCommit string $GIT_COMMIT" "$CONTENTS/Info.plist"
fi
cp "$ROOT/Assets/AppIcon.icns" "$RESOURCES/AppIcon.icns"
cp "$ROOT/Assets/codexTemplate.png" "$RESOURCES/codexTemplate.png"
cp "$ROOT/Assets/codexStartupLogo.png" "$RESOURCES/codexStartupLogo.png"
if [[ -f "$ROOT/Assets/codexOutlineLogo.svg" ]]; then
  cp "$ROOT/Assets/codexOutlineLogo.svg" "$RESOURCES/codexOutlineLogo.svg"
fi

if [[ -n "${SPARKLE_FRAMEWORK:-}" && -d "$SPARKLE_FRAMEWORK" ]]; then
  mkdir -p "$CONTENTS/Frameworks"
  cp -R "$SPARKLE_FRAMEWORK" "$CONTENTS/Frameworks/Sparkle.framework"
fi

if [[ "${CODESIGN:-1}" != "0" ]]; then
  if [[ -n "${CODE_SIGN_IDENTITY:-}" && "$CODE_SIGN_IDENTITY" != "-" ]]; then
    "$ROOT/scripts/sign-app.sh" "$APP" "$CODE_SIGN_IDENTITY"
  else
    codesign --force --deep --sign - "$APP" >/dev/null
  fi
fi

echo "Built: $APP"
