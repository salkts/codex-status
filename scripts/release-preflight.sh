#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDENTITY="${DEVELOPER_ID_APPLICATION:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
SPARKLE_PRIVATE_KEY="${SPARKLE_PRIVATE_KEY:-$HOME/Library/Application Support/Codex Status Release/sparkle-ed25519-key}"
PUBLISH="${PUBLISH:-0}"

if [[ -z "$IDENTITY" || -z "$NOTARY_PROFILE" ]]; then
  echo "Set DEVELOPER_ID_APPLICATION and NOTARY_PROFILE." >&2
  exit 1
fi

for command in codesign curl git hdiutil security shasum swiftc xcrun xmllint; do
  command -v "$command" >/dev/null || {
    echo "Missing required command: $command" >&2
    exit 1
  }
done

if ! security find-identity -v -p codesigning | grep -Fq "\"$IDENTITY\""; then
  echo "Developer ID identity is not installed or not trusted: $IDENTITY" >&2
  exit 1
fi

if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
  echo "Notarization Keychain profile is unavailable: $NOTARY_PROFILE" >&2
  exit 1
fi

if [[ ! -f "$SPARKLE_PRIVATE_KEY" ]]; then
  echo "Missing Sparkle signing key: $SPARKLE_PRIVATE_KEY" >&2
  exit 1
fi

KEY_MODE="$(stat -f '%Lp' "$SPARKLE_PRIVATE_KEY")"
if (( (8#$KEY_MODE & 8#077) != 0 )); then
  echo "Sparkle signing key must not be accessible by group or others: $SPARKLE_PRIVATE_KEY" >&2
  exit 1
fi

if [[ -n "$(git -C "$ROOT" status --porcelain)" ]]; then
  echo "Release requires a clean worktree." >&2
  exit 1
fi

if [[ "$PUBLISH" == "1" ]]; then
  command -v gh >/dev/null || {
    echo "Publishing requires the GitHub CLI (gh)." >&2
    exit 1
  }
  gh auth status >/dev/null

  BRANCH="$(git -C "$ROOT" branch --show-current)"
  if [[ "$BRANCH" != "main" ]]; then
    echo "Publishing must run from main, not $BRANCH." >&2
    exit 1
  fi

  git -C "$ROOT" fetch --quiet origin main
  if [[ "$(git -C "$ROOT" rev-parse HEAD)" != "$(git -C "$ROOT" rev-parse origin/main)" ]]; then
    echo "Local main must exactly match origin/main before publishing." >&2
    exit 1
  fi
fi

echo "Release preflight passed."
