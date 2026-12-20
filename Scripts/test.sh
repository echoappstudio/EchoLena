#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/.build"
# The tests use this scratch preferences suite; cfprefsd leaves an empty file behind.
trap 'defaults delete com.echoapps.echolena.coretests >/dev/null 2>&1 || true; rm -f "$HOME/Library/Preferences/com.echoapps.echolena.coretests.plist"' EXIT

xcrun swiftc \
  -warnings-as-errors \
  "$ROOT/Sources/EchoLenaCore.swift" \
  "$ROOT/Sources/HistoryVault.swift" \
  "$ROOT/Sources/Signature.swift" \
  "$ROOT/Tests/EchoLenaCoreTests.swift" \
  "$ROOT/Tests/SignatureTests.swift" \
  -o "$ROOT/.build/EchoLenaCoreTests"

"$ROOT/.build/EchoLenaCoreTests"
