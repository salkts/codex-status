#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_ROOT="$(mktemp -d -t codex-status-update-test)"
KEY_FILE="$TEST_ROOT/sparkle-ed25519-key"
SERVER="$TEST_ROOT/server"
INSTALLED="$TEST_ROOT/installed"
PORT="$(python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)"
SERVER_PID=""
TEST_BUNDLE_IDENTIFIER="com.sal.codex-status.updater-test"

cleanup() {
  [[ -z "$SERVER_PID" ]] || kill "$SERVER_PID" 2>/dev/null || true
  pkill -f "$INSTALLED/.*/CodexStatus" 2>/dev/null || true
  defaults delete "$TEST_BUNDLE_IDENTIFIER" 2>/dev/null || true
  rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

mkdir -p "$SERVER" "$INSTALLED"
defaults delete "$TEST_BUNDLE_IDENTIFIER" 2>/dev/null || true
openssl rand 32 | base64 > "$KEY_FILE"
chmod 600 "$KEY_FILE"
printf '302e020100300506032b657004220420' | xxd -r -p > "$TEST_ROOT/private.der"
base64 -D < "$KEY_FILE" >> "$TEST_ROOT/private.der"
openssl pkey -in "$TEST_ROOT/private.der" -inform DER -pubout -outform DER -out "$TEST_ROOT/public.der"
SPARKLE_PUBLIC_KEY="$(tail -c 32 "$TEST_ROOT/public.der" | base64)"

COMMON=(
  UPDATE_TEST_BUILD_DIR="$TEST_ROOT/build"
  BUNDLE_IDENTIFIER="$TEST_BUNDLE_IDENTIFIER"
  DISPLAY_NAME="Codex Status Update Test"
  FEED_URL="http://127.0.0.1:$PORT/appcast.xml"
  SPARKLE_PUBLIC_KEY="$SPARKLE_PUBLIC_KEY"
  ALLOW_LOCAL_HTTP=1
)

env "${COMMON[@]}" VERSION=0.2.0 BUILD_NUMBER=2 "$ROOT/build.sh" >/dev/null
cp -R "$TEST_ROOT/build/Codex Status.app" "$TEST_ROOT/Codex Status Update Test.app"
ditto -c -k --sequesterRsrc --keepParent \
  "$TEST_ROOT/Codex Status Update Test.app" \
  "$SERVER/Codex-Status-0.2.0.zip"
rm -rf "$TEST_ROOT/Codex Status Update Test.app"

"$ROOT/vendor/Sparkle/bin/generate_appcast" \
  --ed-key-file "$KEY_FILE" \
  --download-url-prefix "http://127.0.0.1:$PORT/" \
  --maximum-versions 1 \
  --maximum-deltas 0 \
  -o "$SERVER/appcast.xml" \
  "$SERVER" >/dev/null

SIGNATURE="$(xmllint --xpath 'string(//*[local-name()="enclosure"]/@*[local-name()="edSignature"])' "$SERVER/appcast.xml")"
if [[ -z "$SIGNATURE" ]]; then
  echo "Test appcast is missing its Sparkle signature." >&2
  exit 1
fi
"$ROOT/vendor/Sparkle/bin/sign_update" --ed-key-file "$KEY_FILE" --verify \
  "$SERVER/Codex-Status-0.2.0.zip" "$SIGNATURE" >/dev/null
cp "$SERVER/Codex-Status-0.2.0.zip" "$TEST_ROOT/tampered.zip"
printf 'tampered' >> "$TEST_ROOT/tampered.zip"
if "$ROOT/vendor/Sparkle/bin/sign_update" --ed-key-file "$KEY_FILE" --verify \
  "$TEST_ROOT/tampered.zip" "$SIGNATURE" >/dev/null 2>&1; then
  echo "Sparkle accepted a tampered update archive." >&2
  exit 1
fi

env "${COMMON[@]}" AUTO_UPDATE_TEST=1 VERSION=0.1.0 BUILD_NUMBER=1 "$ROOT/build.sh" >/dev/null
cp -R "$TEST_ROOT/build/Codex Status.app" "$INSTALLED/Codex Status Update Test.app"
codesign --force --deep --sign - "$INSTALLED/Codex Status Update Test.app" >/dev/null

python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$SERVER" >"$TEST_ROOT/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 50); do
  if curl --fail --silent --output /dev/null "http://127.0.0.1:$PORT/appcast.xml"; then
    break
  fi
  sleep 0.1
done
curl --fail --silent --output /dev/null "http://127.0.0.1:$PORT/appcast.xml"
open -na "$INSTALLED/Codex Status Update Test.app"

for _ in $(seq 1 45); do
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALLED/Codex Status Update Test.app/Contents/Info.plist" 2>/dev/null || true)"
  PENDING_UPDATE="$(defaults read "$TEST_BUNDLE_IDENTIFIER" pendingInstalledUpdateBuild 2>/dev/null || true)"
  if [[ "$VERSION" == "0.2.0" ]] && pgrep -f "$INSTALLED/.*/CodexStatus" >/dev/null; then
    [[ -z "$PENDING_UPDATE" ]] || { sleep 0.1; continue; }
    codesign --verify --deep --strict "$INSTALLED/Codex Status Update Test.app"
    echo "One-click update verified: 0.1.0 -> 0.2.0, replacement and relaunch succeeded."
    exit 0
  fi
  sleep 1
done

cat "$TEST_ROOT/server.log" >&2
echo "Timed out waiting for the updated app to relaunch." >&2
exit 1
