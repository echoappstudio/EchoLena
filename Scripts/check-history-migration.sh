#!/bin/bash
# Runs the saved-history conversion against a COPY of the real history. The real preferences
# file is only read (defaults export), and the check uses a scratch Keychain item.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
cleanup() {
  defaults delete com.echoapps.echolena.migration-check >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/com.echoapps.echolena.migration-check.plist"
  rm -rf "$TMP"
}
trap cleanup EXIT

HISTORY_B64=""
if defaults export com.echoapps.echolena "$TMP/echolena.plist" 2>/dev/null \
   && plutil -extract EchoLenaHistoryV1 raw -o - "$TMP/echolena.plist" > "$TMP/history.b64" 2>/dev/null \
   && [[ -s "$TMP/history.b64" ]]; then
  HISTORY_B64="$(cat "$TMP/history.b64")"
  echo "Using a copy of the saved history (read-only export of com.echoapps.echolena)."
else
  # No saved history on this Mac: a made-up one with the same shape.
  HISTORY_B64="$(printf '%s' '[{"id":"7B1E4E0A-3C54-4A52-9B52-0B7A55E4C0A1","text":"Synthetic pinned item","isPinned":true,"createdAt":700000000,"sourceApp":"com.apple.Safari"},{"id":"0B3F6A9C-2D71-4E8A-9C41-6E2B8D0F5A17","text":"Synthetic recent item","isPinned":false,"createdAt":700000100}]' | base64)"
  echo "No saved history found; using synthetic history instead."
fi

mkdir -p "$ROOT/.build"
xcrun swiftc \
  -warnings-as-errors \
  "$ROOT/Sources/EchoLenaCore.swift" \
  "$ROOT/Sources/HistoryVault.swift" \
  "$ROOT/Scripts/HistoryMigrationCheck.swift" \
  -o "$ROOT/.build/HistoryMigrationCheck"

"$ROOT/.build/HistoryMigrationCheck" "$HISTORY_B64"
