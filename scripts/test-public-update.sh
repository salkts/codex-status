#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXPECTED_VERSION="${1:?usage: test-public-update.sh EXPECTED_VERSION EXPECTED_BUILD}"
EXPECTED_BUILD="${2:?usage: test-public-update.sh EXPECTED_VERSION EXPECTED_BUILD}"
# The downloaded release always uses the real bundle ID and activity store.
# Never give a previous release access to a developer's working profile.
if [[ -e "$HOME/Library/Application Support/Codex Status/usage-store.json" ]] || pgrep -x CodexStatus >/dev/null; then
  echo "Run this test in a clean macOS account. Use test-one-click-update.sh for an isolated local test." >&2
  exit 1
fi
TEST_ROOT="$(mktemp -d -t codex-status-public-update-test)"
INSTALLED="$TEST_ROOT/installed"
APP="$INSTALLED/Codex Status.app"

cleanup() {
  pkill -f "$INSTALLED/.*/CodexStatus" 2>/dev/null || true
  rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

mkdir -p "$INSTALLED"
UPDATE_TEST_BUILD_DIR="$TEST_ROOT/build" AUTO_UPDATE_TEST=1 VERSION=0.1.0 BUILD_NUMBER=1 "$ROOT/build.sh" >/dev/null
cp -R "$TEST_ROOT/build/Codex Status.app" "$APP"
open -na "$APP"

for _ in $(seq 1 90); do
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || true)"
  BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist" 2>/dev/null || true)"
  if [[ "$VERSION" == "$EXPECTED_VERSION" && "$BUILD" == "$EXPECTED_BUILD" ]] && \
     pgrep -f "$INSTALLED/.*/CodexStatus" >/dev/null; then
    codesign --verify --deep --strict "$APP"
    echo "Public update verified: 0.1.0 (1) -> $VERSION ($BUILD), replacement and relaunch succeeded."
    exit 0
  fi
  sleep 1
done

echo "Timed out waiting for the public update to install and relaunch." >&2
exit 1
