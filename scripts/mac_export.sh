#!/usr/bin/env bash
# mac_export.sh — Everything the dashboard needs, as one JSON document
# Runs scripts/lib/analysis.sql in a single sqlite3 session (~0.2 s CPU) and
# writes each section to a temp file, then stitches them into one object.
# Usage: mac_export.sh [--out FILE]      (default: stdout)
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -euo pipefail
trap '' PIPE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/db.sh
source "$SCRIPT_DIR/lib/db.sh"

OUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="${2:?--out needs a file}"; shift 2 ;;
    --json) shift ;;   # the only format; accepted for clarity
    -h|--help) sed -n '2,5p' "$0" | sed 's/^# //'; exit 0 ;;
    *) echo "mac_export: unknown option '$1'" >&2; exit 1 ;;
  esac
done

if [ ! -f "$MHK_DB" ]; then
  echo "mac_export: no database at $MHK_DB — run: mhk migrate" >&2
  exit 1
fi
mhk_db_init
mhk_sql "INSERT OR REPLACE INTO meta VALUES ('ncpu', '$(sysctl -n hw.ncpu 2>/dev/null || echo 8)');"
# Mirror the tab-naming setting so the dashboard can say whether it's on.
_tabs=$(awk -F= '$1 == "tab_attribution" { v = $2 } END { print v + 0 }' "$MHK_DATA_DIR/config" 2>/dev/null || echo 0)
mhk_sql "INSERT OR REPLACE INTO meta VALUES ('tab_attribution', '${_tabs:-0}');"

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/mhk_export.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

# section name | shape (object = first row, array = all rows) | query
SECTIONS=(
  "params|object|SELECT ncpu, spec_wear_per_cycle, disk_floor_gb, latest_ts FROM a_params LIMIT 1"
  "coverage|object|SELECT * FROM a_coverage LIMIT 1"
  "verdict|object|SELECT verdict AS text FROM a_verdict LIMIT 1"
  "status|array|SELECT * FROM a_status"
  "monthly|array|SELECT * FROM a_monthly"
  "daily|array|SELECT * FROM a_daily"
  "battery_wear|object|SELECT * FROM a_battery_wear LIMIT 1"
  "battery_weeks|array|SELECT * FROM a_battery_weeks"
  "battery_habits|array|SELECT * FROM a_battery_habits"
  "disk_forecast|object|SELECT * FROM a_disk_forecast LIMIT 1"
  "disk_growth|array|SELECT * FROM a_disk_growth"
  "spikes|array|SELECT * FROM a_spikes"
  "nights|array|SELECT * FROM a_nights WHERE day > date((SELECT today FROM a_params), '-60 days')"
  "hourly|array|SELECT * FROM a_hourly"
  "top_procs|array|SELECT * FROM a_top_procs"
  "incidents|array|SELECT * FROM a_incidents"
  "gaps|array|SELECT * FROM a_gaps"
  "recent|object|SELECT * FROM a_recent LIMIT 1"
  "apps|array|SELECT * FROM a_apps_monthly WHERE month >= (SELECT substr(date(max(ts), '-1 month'), 1, 7) FROM main.app_samples) AND (cpu_rank <= 12 OR mem_peak_mb >= 1024)"
  "apps_coverage|object|SELECT * FROM a_apps_coverage LIMIT 1"
  "leaks|array|SELECT * FROM main.leaks WHERE ts >= datetime((SELECT latest_ts FROM a_params), '-60 days') ORDER BY ts DESC LIMIT 50"
  "wakes_daily|array|SELECT * FROM a_wakes_daily"
  "wake_reasons|array|SELECT * FROM a_wake_reasons"
  "sleep_drain|object|SELECT * FROM a_sleep_drain LIMIT 1"
  "blockers|array|SELECT * FROM a_blockers LIMIT 12"
  "drains|array|SELECT * FROM a_drains"
  "power_settings|object|SELECT * FROM a_power_settings LIMIT 1"
  "battery_power|object|SELECT * FROM a_battery_power LIMIT 1"
  "drain_monthly|array|SELECT * FROM a_drain_monthly"
  "charger|object|SELECT * FROM a_charger LIMIT 1"
  "app_power|array|SELECT * FROM a_app_power LIMIT 10"
  "chromium|array|SELECT * FROM a_chromium"
  "agents_new|array|SELECT * FROM a_agents_new"
  "devdirs|array|SELECT * FROM a_devdirs WHERE indexed_files > 0 LIMIT 50"
  "hidden_disk|array|SELECT * FROM a_hidden_disk"
  "settings|object|SELECT (SELECT value FROM main.meta WHERE key = 'tab_attribution') AS tab_attribution, (SELECT count(*) FROM main.leaks) AS leaks_ever LIMIT 1"
)

# One sqlite3 session: read the analysis once, write each section to its own file.
{
  echo ".read '$SCRIPT_DIR/lib/analysis.sql'"
  echo ".mode json"
  for s in "${SECTIONS[@]}"; do
    name=${s%%|*}; query=${s##*|}
    echo ".output '$TMP_DIR/$name.json'"
    echo "$query;"
  done
  echo ".output stdout"
} | sqlite3 -batch -readonly -cmd '.timeout 5000' "$MHK_DB"

# Stitch. sqlite prints nothing for an empty result, so fill in [] / null.
{
  printf '{"schema":1,"generated_at":"%s"' "$(date '+%Y-%m-%d %H:%M:%S')"
  for s in "${SECTIONS[@]}"; do
    name=${s%%|*}; rest=${s#*|}; shape=${rest%%|*}
    body=$(cat "$TMP_DIR/$name.json")
    if [ -z "$body" ]; then
      [ "$shape" = object ] && body=null || body='[]'
    elif [ "$shape" = object ]; then
      body=${body#\[}; body=${body%\]}   # single row (queries use LIMIT 1): unwrap [ {...} ]
    fi
    printf ',"%s":%s' "$name" "$body"
  done
  printf '}\n'
} > "$TMP_DIR/out.json"

if [ -n "$OUT" ]; then
  mv "$TMP_DIR/out.json" "$OUT"
else
  cat "$TMP_DIR/out.json"
fi
