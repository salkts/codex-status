#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
TEMP="$(mktemp -d)"
trap 'rm -rf "$TEMP"' EXIT

sources=()
for source in Sources/*.swift; do
  [[ "$source" == Sources/main.swift ]] || sources+=("$source")
done

swiftc -target "$(uname -m)-apple-macosx12.0" -warnings-as-errors -Osize -whole-module-optimization \
  "${sources[@]}" Tests/*.swift -o "$TEMP/tests"
"$TEMP/tests"
