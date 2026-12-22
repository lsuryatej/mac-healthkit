#!/usr/bin/env bash
# mac_report_gen.sh — Scheduled weekly report generator (runs via launchd)
# Writes the verdict-first report (mac_report.sh) to ~/.mac-healthkit/reports/,
# notifies you with the verdict, and opens it. The point: nobody has to remember
# to run anything.
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -uo pipefail
trap '' PIPE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"
REPORTS_DIR="$MHK_DATA_DIR/reports"
KEEP_REPORTS=12

mkdir -p "$REPORTS_DIR"
OUT="$REPORTS_DIR/weekly_$(date '+%Y-%m-%d').txt"

# Write to a temp file first so a failed run never leaves a half-written report.
if ! bash "$SCRIPT_DIR/mac_report.sh" > "$OUT.tmp" 2> "$OUT.err"; then
  {
    echo "mac-healthkit · Weekly Mac report · $(date '+%A, %B %-d %Y')"
    echo ""
    echo "The report could not be built:"
    sed 's/^/  /' "$OUT.err"
    echo ""
    echo "Run 'mhk doctor' to see what is wrong."
  } > "$OUT.tmp"
fi
mv "$OUT.tmp" "$OUT"; rm -f "$OUT.err"

# ── Prune old reports ─────────────────────────────────────────────────────────
ls -1t "$REPORTS_DIR"/weekly_*.txt 2>/dev/null | tail -n +$(( KEEP_REPORTS + 1 )) \
  | while IFS= read -r old; do rm -f "$old"; done

# ── Deliver ───────────────────────────────────────────────────────────────────
# The notification carries the verdict itself, so it is often all you need.
# report_notification=0 / auto_open=0 in ~/.mac-healthkit/config turn these off.
if [ "$(mhk_config_get report_notification 1)" = "1" ]; then
  VERDICT=$(bash "$SCRIPT_DIR/mac_report.sh" --verdict 2>/dev/null | tr -d '"\\' | cut -c1-150)
  osascript -e "display notification \"${VERDICT:-Your weekly Mac report is ready.}\" with title \"Weekly Mac report\" subtitle \"mac-healthkit\"" \
    2>/dev/null || true
fi

if [ "$(mhk_config_get auto_open 1)" = "1" ]; then
  open "$OUT" 2>/dev/null || true
fi
