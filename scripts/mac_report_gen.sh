#!/usr/bin/env bash
# mac_report_gen.sh — Scheduled weekly report generator (runs via launchd)
# Composes doctor check + 7-day trend report + disk growth diff into one
# plain-text file, saves it under ~/.mac-healthkit/reports/, notifies, and
# opens it. The whole point: the user never has to remember to run anything.
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -uo pipefail
trap '' PIPE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA_DIR="$HOME/.mac-healthkit"
REPORTS_DIR="$DATA_DIR/reports"
CONFIG_FILE="$DATA_DIR/config"
KEEP_REPORTS=12

mkdir -p "$REPORTS_DIR"

OUT="$REPORTS_DIR/weekly_$(date '+%Y-%m-%d').txt"

# Strip ANSI colour codes — the report scripts emit terminal colours, but this
# output is read in TextEdit / Quick Look.
strip_ansi() { sed $'s/\x1b\\[[0-9;]*m//g'; }

{
  echo "════════════════════════════════════════════════════════════════════"
  echo "  mac-healthkit · Weekly Mac Report · $(date '+%A, %B %-d %Y · %H:%M')"
  echo "════════════════════════════════════════════════════════════════════"
  echo ""
  echo "──── PIPELINE SELF-CHECK ────────────────────────────────────────────"
  bash "$SCRIPT_DIR/mac_doctor.sh" 2>&1 | strip_ansi
  echo ""
  echo "──── THE WEEK IN NUMBERS (last 7 days) ──────────────────────────────"
  bash "$SCRIPT_DIR/mac_weekly_report.sh" --days 7 2>&1 | strip_ansi
  echo ""
  echo "──── DISK GROWTH ────────────────────────────────────────────────────"
  NO_COLOR=1 bash "$SCRIPT_DIR/mac_disk_diff.sh" 2>&1 | strip_ansi
  echo ""
  echo "──────────────────────────────────────────────────────────────────"
  echo "  Run 'mhk' in Terminal any time for a live check."
  echo "  This report was generated automatically (Sundays, 7 pm)."
} > "$OUT"

# ── Prune old reports ─────────────────────────────────────────────────────────
ls -1t "$REPORTS_DIR"/weekly_*.txt 2>/dev/null | tail -n +$(( KEEP_REPORTS + 1 )) \
  | while IFS= read -r old; do rm -f "$old"; done

# ── Deliver ───────────────────────────────────────────────────────────────────
# auto_open=0 in ~/.mac-healthkit/config disables the TextEdit pop-up.
AUTO_OPEN=$(grep -E '^auto_open=' "$CONFIG_FILE" 2>/dev/null | tail -1 | cut -d= -f2)
: "${AUTO_OPEN:=1}"

osascript -e "display notification \"Your weekly Mac report is ready.\" with title \"mac-healthkit\" subtitle \"$(basename "$OUT")\"" \
  2>/dev/null || true

if [ "$AUTO_OPEN" = "1" ]; then
  open "$OUT" 2>/dev/null || true
fi
