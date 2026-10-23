#!/usr/bin/env bash
# mac_ui.sh — Build the dashboard and open it
# Runs mac_export.sh, inlines the JSON into ui/dashboard.html and writes one
# self-contained file (no network, no dependencies) to ~/.mac-healthkit/dashboard.html.
# Usage: mac_ui.sh [--no-open] [--out FILE]
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -euo pipefail
trap '' PIPE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/db.sh
source "$SCRIPT_DIR/lib/db.sh"

TEMPLATE="$REPO_ROOT/ui/dashboard.html"
OUT="$MHK_DATA_DIR/dashboard.html"
OPEN=1
while [ $# -gt 0 ]; do
  case "$1" in
    --no-open) OPEN=0; shift ;;
    --out) OUT="${2:?--out needs a file}"; shift 2 ;;
    -h|--help) sed -n '2,5p' "$0" | sed 's/^# //'; exit 0 ;;
    *) echo "mac_ui: unknown option '$1'" >&2; exit 1 ;;
  esac
done

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/mhk_ui.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

if [ -f "$MHK_DB" ]; then
  bash "$SCRIPT_DIR/mac_export.sh" --out "$TMP_DIR/data.json"
else
  echo "null" > "$TMP_DIR/data.json"   # the page shows its own "no data yet" state
fi

# Inline the data. "</" is escaped so a process name can never close the <script>.
awk -v data="$TMP_DIR/data.json" '
  index($0, "/*__MHK_DATA__*/null") {
    json = ""; while ((getline line < data) > 0) json = json line
    gsub(/<\//, "<\\/", json)
    i = index($0, "/*__MHK_DATA__*/null")
    print substr($0, 1, i - 1) json substr($0, i + length("/*__MHK_DATA__*/null"))
    next
  }
  { print }' "$TEMPLATE" > "$TMP_DIR/dashboard.html"

mkdir -p "$(dirname "$OUT")"
mv "$TMP_DIR/dashboard.html" "$OUT"

if [ "$OPEN" -eq 1 ]; then
  open "$OUT" 2>/dev/null || echo "Dashboard: $OUT"
else
  echo "$OUT"
fi
