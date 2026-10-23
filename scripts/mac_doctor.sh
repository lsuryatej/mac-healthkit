#!/usr/bin/env bash
# mac_doctor.sh — Self-check for the mac-healthkit pipeline
# Nothing watches the watchers: this toolkit once ran for 71 days with a stale
# CSV header, a corrupt GPU column, and a watcher erroring every 10 minutes —
# all invisible. This script makes that class of failure loud.
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -uo pipefail   # no -e: every check must run even if one fails
trap '' PIPE

DATA_DIR="$HOME/.mac-healthkit"
LOG_FILE="$DATA_DIR/logs/health.csv"
EVENTS_FILE="$DATA_DIR/logs/events.csv"
SNAP_DIR="$DATA_DIR/snapshots"
REPORTS_DIR="$DATA_DIR/reports"

if [ -t 1 ]; then
  GREEN='\033[0;32m'; YELLOW='\033[0;33m'; RED='\033[0;31m'
  DGRAY='\033[2;37m'; BWHITE='\033[1;37m'; PURPLE='\033[1;38;5;135m'; RESET='\033[0m'
else
  GREEN=''; YELLOW=''; RED=''; DGRAY=''; BWHITE=''; PURPLE=''; RESET=''
fi

PROBLEMS=0
ok()   { printf "  ${GREEN}✓${RESET}  %s\n" "$1"; }
warn() { printf "  ${YELLOW}▲${RESET}  %s\n" "$1"; PROBLEMS=$(( PROBLEMS + 1 )); }
fail() { printf "  ${RED}✕${RESET}  %s\n" "$1";   PROBLEMS=$(( PROBLEMS + 1 )); }

printf "\n${PURPLE}  mac-healthkit doctor${RESET}  ${DGRAY}$(date '+%a %b %-d  ·  %H:%M')${RESET}\n\n"

# ── [1] launchd agents loaded ─────────────────────────────────────────────────
for label in com.machealthkit.logger com.machealthkit.watch com.machealthkit.report com.machealthkit.leak; do
  if launchctl list 2>/dev/null | grep -q "$label"; then
    ok "launchd agent loaded: $label"
  else
    if [ "$label" = "com.machealthkit.report" ] || [ "$label" = "com.machealthkit.leak" ]; then
      warn "Agent not loaded: $label — weekly reports won't auto-generate. Re-run install/install.sh"
    else
      fail "Agent not loaded: $label — re-run install/install.sh"
    fi
  fi
done

# ── [2] Log freshness ─────────────────────────────────────────────────────────
if [ -f "$LOG_FILE" ]; then
  _last_mtime=$(stat -f%m "$LOG_FILE" 2>/dev/null || echo 0)
  _age_min=$(( ( $(date '+%s') - _last_mtime ) / 60 ))
  if [ "$_age_min" -le 15 ]; then
    ok "Health log is fresh (last write ${_age_min} min ago)"
  elif [ "$_age_min" -le 120 ]; then
    warn "Health log last written ${_age_min} min ago — logger may have stalled (or Mac just woke)"
  else
    fail "Health log last written ${_age_min} min ago — logger is not running"
  fi
else
  fail "No health log at $LOG_FILE — logger has never run"
fi

# ── [3] Header matches data rows ──────────────────────────────────────────────
if [ -f "$LOG_FILE" ]; then
  _hdr_cols=$(head -1 "$LOG_FILE" | awk -F',' '{print NF}')
  _row_cols=$(tail -1 "$LOG_FILE" | awk -F',' '{print NF}')
  if [ "$_hdr_cols" = "$_row_cols" ]; then
    ok "CSV schema consistent (${_row_cols} columns, header matches data)"
  else
    warn "CSV header has ${_hdr_cols} columns but rows have ${_row_cols} — the logger will self-heal this on its next run"
  fi

  # ── [4] Spot-check the latest row for garbage values ───────────────────────
  _last_row=$(tail -1 "$LOG_FILE")
  _gpu=$(echo "$_last_row" | awk -F',' '{print $13}')
  _health=$(echo "$_last_row" | awk -F',' '{print $16}')
  if echo "$_gpu" | grep -qE '^[0-9]+$|^N/A$'; then
    ok "GPU column is clean (latest: ${_gpu})"
  else
    fail "GPU column contains garbage: '${_gpu}' — logger extraction is broken"
  fi
  case "$_health" in
    N/A) ok "Battery health column: N/A (acceptable)" ;;
    *)
      if awk -v h="$_health" 'BEGIN{exit !(h+0>=50 && h+0<=100)}'; then
        ok "Battery health column is plausible (latest: ${_health}%)"
      else
        fail "Battery health column is implausible: '${_health}' — unit mismatch in logger"
      fi ;;
  esac
fi

# ── [5] Error logs ────────────────────────────────────────────────────────────
for errlog in /tmp/com.machealthkit.logger.err /tmp/com.machealthkit.watch.err /tmp/com.machealthkit.report.err /tmp/com.machealthkit.leak.err; do
  [ -f "$errlog" ] || continue
  _sz=$(stat -f%z "$errlog" 2>/dev/null || echo 0)
  if [ "$_sz" -lt 10240 ]; then
    ok "Error log quiet: $(basename "$errlog") (${_sz} bytes)"
  else
    fail "Error log growing: $errlog is ${_sz} bytes — something errors on every run. Check: tail $errlog"
  fi
done

# ── [6] Disk snapshots ────────────────────────────────────────────────────────
_latest_snap=$(ls -1t "$SNAP_DIR"/disk_*.txt 2>/dev/null | head -1 || true)
if [ -n "${_latest_snap:-}" ]; then
  _snap_age=$(( ( $(date '+%s') - $(stat -f%m "$_latest_snap") ) / 86400 ))
  if [ "$_snap_age" -le 8 ]; then
    ok "Disk snapshot is current (${_snap_age} days old)"
  else
    warn "Latest disk snapshot is ${_snap_age} days old — auto-snapshot should run within a logger cycle"
  fi
else
  warn "No disk snapshots yet — the logger takes one automatically each week"
fi

# ── [7] Weekly report delivery ────────────────────────────────────────────────
_latest_report=$(ls -1t "$REPORTS_DIR"/weekly_*.txt 2>/dev/null | head -1 || true)
if [ -n "${_latest_report:-}" ]; then
  _rep_age=$(( ( $(date '+%s') - $(stat -f%m "$_latest_report") ) / 86400 ))
  if [ "$_rep_age" -le 8 ]; then
    ok "Latest weekly report: $(basename "$_latest_report") (${_rep_age} days old)"
  else
    warn "Latest weekly report is ${_rep_age} days old — the report agent may not be running"
  fi
else
  warn "No auto-generated reports yet — first one arrives Sunday 7 pm"
fi

# ── [8] mhk command ───────────────────────────────────────────────────────────
if command -v mhk >/dev/null 2>&1; then
  ok "mhk command is installed ($(command -v mhk))"
else
  if [ -x "$HOME/.local/bin/mhk" ]; then
    warn "mhk is installed at ~/.local/bin/mhk but that folder is not on your PATH — add: export PATH=\"\$HOME/.local/bin:\$PATH\" to ~/.zshrc"
  else
    warn "mhk command not found — re-run: bash install/install.sh (no sudo needed)"
  fi
fi

# ── [9] SQLite store (v2) ─────────────────────────────────────────────────────
# shellcheck source=lib/db.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/db.sh"
if [ ! -f "$MHK_DB" ]; then
  warn "No database yet — import your history once with: mhk migrate"
elif ! _db_ver=$(mhk_sql "SELECT value FROM meta WHERE key='db_schema_version';" 2>/dev/null); then
  fail "Database at $MHK_DB can't be read — move it aside and run: mhk migrate"
else
  _db_rows=$(mhk_sql "SELECT count(*) FROM samples;")
  _db_last=$(mhk_sql "SELECT max(ts) FROM samples;")
  _csv_last=$(tail -1 "$LOG_FILE" 2>/dev/null | cut -d',' -f1 | tr -d '"')
  if [ -n "$_csv_last" ] && [ "$_db_last" != "$_csv_last" ]; then
    warn "Database is behind the CSV (DB latest ${_db_last:-none}, CSV latest $_csv_last) — run: mhk migrate"
  else
    ok "Database in sync (schema v${_db_ver}, ${_db_rows} samples, latest ${_db_last})"
  fi
fi

# ── Verdict ───────────────────────────────────────────────────────────────────
echo ""
if [ "$PROBLEMS" -eq 0 ]; then
  printf "  ${GREEN}All checks passed — the pipeline is healthy.${RESET}\n\n"
  exit 0
else
  printf "  ${YELLOW}${PROBLEMS} issue(s) found — see above.${RESET}\n\n"
  exit 1
fi
