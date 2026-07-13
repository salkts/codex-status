#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="2.9.4"
SHA256="ce89daf967db1e1893ed3ebd67575ed82d3902563e3191ca92aaec9164fbdef9"
VENDOR_DIR="$ROOT/vendor/Sparkle"
FRAMEWORK="$VENDOR_DIR/Sparkle.framework"

if [[ -d "$FRAMEWORK" && -x "$VENDOR_DIR/bin/generate_appcast" ]]; then
  exit 0
fi

ARCHIVE="$(mktemp -t sparkle).tar.xz"
EXTRACT_DIR="$(mktemp -d -t sparkle)"
trap 'rm -f "$ARCHIVE"; rm -rf "$EXTRACT_DIR"' EXIT

curl --fail --location --silent --show-error \
  "https://github.com/sparkle-project/Sparkle/releases/download/${VERSION}/Sparkle-${VERSION}.tar.xz" \
  --output "$ARCHIVE"

ACTUAL_SHA256="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
if [[ "$ACTUAL_SHA256" != "$SHA256" ]]; then
  echo "Sparkle checksum mismatch: expected $SHA256, got $ACTUAL_SHA256" >&2
  exit 1
fi

tar -xJf "$ARCHIVE" -C "$EXTRACT_DIR"
rm -rf "$VENDOR_DIR"
mkdir -p "$VENDOR_DIR/bin"
cp -R "$EXTRACT_DIR/Sparkle.framework" "$FRAMEWORK"
cp "$EXTRACT_DIR/bin/generate_appcast" "$VENDOR_DIR/bin/"
cp "$EXTRACT_DIR/bin/generate_keys" "$VENDOR_DIR/bin/"
cp "$EXTRACT_DIR/bin/sign_update" "$VENDOR_DIR/bin/"
cp "$EXTRACT_DIR/LICENSE" "$VENDOR_DIR/LICENSE"

echo "Fetched Sparkle $VERSION into $VENDOR_DIR"
