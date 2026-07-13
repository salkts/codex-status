#!/usr/bin/env bash
set -euo pipefail

APP="${1:?usage: sign-app.sh APP SIGNING_IDENTITY}"
IDENTITY="${2:?usage: sign-app.sh APP SIGNING_IDENTITY}"
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
SIGN_FLAGS=(--force --options runtime --timestamp --sign "$IDENTITY")

if [[ -d "$FRAMEWORK" ]]; then
  DOWNLOADER="$FRAMEWORK/Versions/B/XPCServices/Downloader.xpc"
  INSTALLER="$FRAMEWORK/Versions/B/XPCServices/Installer.xpc"
  AUTOUPDATE="$FRAMEWORK/Versions/B/Autoupdate"
  UPDATER="$FRAMEWORK/Versions/B/Updater.app"

  [[ ! -d "$INSTALLER" ]] || codesign "${SIGN_FLAGS[@]}" "$INSTALLER"
  [[ ! -d "$DOWNLOADER" ]] || codesign "${SIGN_FLAGS[@]}" --preserve-metadata=entitlements "$DOWNLOADER"
  [[ ! -f "$AUTOUPDATE" ]] || codesign "${SIGN_FLAGS[@]}" "$AUTOUPDATE"
  [[ ! -d "$UPDATER" ]] || codesign "${SIGN_FLAGS[@]}" "$UPDATER"
  codesign "${SIGN_FLAGS[@]}" "$FRAMEWORK"
fi

codesign "${SIGN_FLAGS[@]}" "$APP"
