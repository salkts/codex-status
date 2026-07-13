#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Codex Status.app"

if [[ ! -d "$APP" ]]; then
  echo "missing app: $APP" >&2
  exit 1
fi

plutil -lint "$APP/Contents/Info.plist"
test -d "$APP/Contents/Frameworks/Sparkle.framework"
test -n "$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist")"
test -n "$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$APP/Contents/Info.plist")"
codesign --verify --deep --strict --verbose=2 "$APP"

for DMG in "$ROOT"/dist/*.dmg; do
  [[ -f "$DMG" ]] || continue
  hdiutil verify "$DMG"
  codesign --verify --verbose=2 "$DMG" || true
done

echo "Release verification completed."
