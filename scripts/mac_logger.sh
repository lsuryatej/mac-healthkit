#!/usr/bin/env bash
# mac_logger.sh — Silent background health logger for launchd
# Appends one CSV row to ~/.mac-healthkit/logs/health.csv every run.
# Part of mac-healthkit: https://github.com/yourusername/mac-healthkit
# License: GPL-3.0
set -euo pipefail
trap '' PIPE   # prevent SIGPIPE (exit 141) from | head -1 chains

LOG_DIR="$HOME/.mac-healthkit/logs"
LOG_FILE="$LOG_DIR/health.csv"
MAX_SIZE_BYTES=$((50 * 1024 * 1024))  # 50 MB

# ── Ensure log directory exists ───────────────────────────────────────────────
mkdir -p "$LOG_DIR"

# ── Rotate if oversized ───────────────────────────────────────────────────────
if [ -f "$LOG_FILE" ]; then
  file_size=$(stat -f%z "$LOG_FILE" 2>/dev/null || echo 0)
  if [ "$file_size" -gt "$MAX_SIZE_BYTES" ]; then
    mv "$LOG_FILE" "${LOG_FILE}.1"
  fi
fi

# ── Write CSV header if file is new; self-heal a stale one ───────────────────
# Schema v3 (21 columns). Columns are only ever appended, so old rows stay
# readable — reports detect schema per-row by field count.
CSV_HEADER="timestamp,load_1m,load_5m,load_15m,mem_free_pct,swap_used_mb,swap_out_total,compressed_pages,top_cpu_proc,top_cpu_pct,top_mem_proc,top_mem_mb,gpu_util_pct,thermal_level,battery_pct,battery_health_pct,cpu_power_mw,disk_free_gb,power_source,mem_pressure_level,battery_cycle_count"
if [ ! -f "$LOG_FILE" ]; then
  echo "$CSV_HEADER" > "$LOG_FILE"
else
  # The logger once shipped an upgrade that widened rows but never rewrote the
  # header, which silently disabled report sections for months. Never again:
  # if line 1 is a header and doesn't match the current schema, rewrite it.
  _first_line=$(head -1 "$LOG_FILE")
  if [ "${_first_line:0:9}" = "timestamp" ] && [ "$_first_line" != "$CSV_HEADER" ]; then
    _tmp_hdr=$(mktemp /tmp/mhk_hdr.XXXXXX)
    { echo "$CSV_HEADER"; tail -n +2 "$LOG_FILE"; } > "$_tmp_hdr" && mv "$_tmp_hdr" "$LOG_FILE"
  fi
fi

# ── Timestamp ─────────────────────────────────────────────────────────────────
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

# ── Load averages ─────────────────────────────────────────────────────────────
LOAD_RAW=$(sysctl -n vm.loadavg 2>/dev/null || true)
if [ -n "$LOAD_RAW" ]; then
  LOAD_1M=$(echo  "$LOAD_RAW" | awk '{print $2}')
  LOAD_5M=$(echo  "$LOAD_RAW" | awk '{print $3}')
  LOAD_15M=$(echo "$LOAD_RAW" | awk '{print $4}')
else
  LOAD_LINE=$(uptime)
  LOAD_1M=$(echo  "$LOAD_LINE" | sed 's/.*load averages*: //' | awk '{print $1}' | tr -d ',')
  LOAD_5M=$(echo  "$LOAD_LINE" | sed 's/.*load averages*: //' | awk '{print $2}' | tr -d ',')
  LOAD_15M=$(echo "$LOAD_LINE" | sed 's/.*load averages*: //' | awk '{print $3}' | tr -d ',')
fi

# ── Memory — memory_pressure is authoritative ─────────────────────────────────
MEM_PRESSURE_OUT=$(memory_pressure 2>/dev/null || true)
mem_free_pct=$(echo "$MEM_PRESSURE_OUT" \
  | awk '/System-wide memory free percentage/{gsub(/%/,"",$NF); print $NF+0}')
: "${mem_free_pct:=0}"
swap_out_total=$(echo "$MEM_PRESSURE_OUT" | awk '/^Swapouts:/{print $NF+0}')
: "${swap_out_total:=0}"

# Actual swap space used
SWAP_USAGE=$(sysctl -n vm.swapusage 2>/dev/null || true)
swap_used_mb=$(echo "$SWAP_USAGE" \
  | awk '{for(i=1;i<=NF;i++) if($i=="used") print int($(i+2)+0)}')
: "${swap_used_mb:=0}"

# Compressed pages count
VM_STAT=$(vm_stat 2>/dev/null || true)
compressed_pages=$(echo "$VM_STAT" \
  | awk '/Pages occupied by compressor:/{gsub(/\./,"",$NF); print $NF+0}')
: "${compressed_pages:=0}"

# ── Top CPU and top memory process (one ps pass, no sort) ─────────────────────
# Two `ps | sort | head` pipelines were the logger's single biggest cost.
IFS=$'\t' read -r TOP_CPU_PCT TOP_CPU_CMD TOP_MEM_MB TOP_MEM_CMD < <(ps -axco "pid,pcpu,rss,comm" 2>/dev/null | awk '
  NR > 1 {
    name = $4; for (i = 5; i <= NF; i++) name = name " " $i   # names can contain spaces
    gsub(/[,"]/, "", name)                                    # but must not break the CSV
    if ($2 + 0 > cpu) { cpu = $2 + 0; cname = name }
    if ($3 + 0 > rss) { rss = $3 + 0; mname = name }
  }
  END { printf "%s\t%s\t%.0f\t%s\n", cpu, cname, rss / 1024, mname }') || true

# ── GPU utilization (ioreg, no root) ─────────────────────────────────────────
# ioreg packs all properties onto one line on Apple Silicon, so awk $NF grabs
# the trailing dictionary instead of the value. Extract the exact key=number.
gpu_util_pct=$(ioreg -r -c IOAccelerator 2>/dev/null \
  | grep -oE '"Device Utilization %"[[:space:]]*=[[:space:]]*[0-9]+' \
  | grep -oE '[0-9]+$' | head -1)
: "${gpu_util_pct:=N/A}"

# ── Thermal level (no root) ───────────────────────────────────────────────────
thermal_level=$(sysctl -n kern.thermalevel 2>/dev/null || echo 0)

# ── Battery (ioreg, no root) ──────────────────────────────────────────────────
BATTERY_RAW=$(ioreg -r -c AppleSmartBattery -n AppleSmartBattery 2>/dev/null || true)
if [ -n "$BATTERY_RAW" ]; then
  _batt_int() { ( echo "$BATTERY_RAW" \
    | grep -oE "\"${1}\"[[:space:]]*=[[:space:]]*[0-9]+" | grep -oE '[0-9]+$' | head -1 ) || true; }
  batt_cycles=$(_batt_int "CycleCount")
  batt_soc=$(_batt_int "StateOfCharge")
  batt_current=$(_batt_int "CurrentCapacity")
  batt_max=$(_batt_int "MaxCapacity")
  batt_nominal=$(_batt_int "NominalChargeCapacity")
  batt_raw_max=$(_batt_int "AppleRawMaxCapacity")
  batt_design=$(_batt_int "DesignCapacity")

  # Charge %: StateOfCharge is a direct percentage on Apple Silicon
  if [ -n "${batt_soc:-}" ] && [ "${batt_soc:-0}" -gt 0 ]; then
    battery_pct="$batt_soc"
  elif [ -n "${batt_max:-}" ] && [ "${batt_max:-0}" -gt 0 ]; then
    battery_pct=$(awk -v c="${batt_current:-0}" -v m="$batt_max" \
      'BEGIN{printf "%.0f", (c/m)*100}')
  else
    battery_pct="N/A"
  fi

  # Health %: MaxCapacity is normalised to 100 on Apple Silicon while
  # DesignCapacity is mAh — dividing them produces garbage. Use the mAh keys:
  # NominalChargeCapacity (what macOS Settings reports), falling back to
  # AppleRawMaxCapacity. Both sides must be > 100 (i.e. actually in mAh).
  _batt_cap="${batt_nominal:-0}"
  [ "${_batt_cap:-0}" -le 100 ] && _batt_cap="${batt_raw_max:-0}"
  if [ "${_batt_cap:-0}" -gt 100 ] && [ "${batt_design:-0}" -gt 100 ]; then
    battery_health_pct=$(awk -v m="$_batt_cap" -v d="$batt_design" \
      'BEGIN{printf "%.1f", (m/d)*100}')
  else
    battery_health_pct="N/A"
  fi
else
  battery_pct="N/A"; battery_health_pct="N/A"
fi

# ── CPU power (skip silently — requires sudo) ─────────────────────────────────
cpu_power_mw="N/A"

# ── Disk free (GB on the volume holding $HOME) ───────────────────────────────
disk_free_gb=$(df -k "$HOME" 2>/dev/null | awk 'NR==2{printf "%.1f", $4/1048576}')
: "${disk_free_gb:=N/A}"

# ── Power source ──────────────────────────────────────────────────────────────
if pmset -g ps 2>/dev/null | head -1 | grep -q "AC Power"; then
  power_source="ac"
else
  power_source="battery"
fi

# ── Memory pressure level (1=normal, 2=warn, 4=critical) ─────────────────────
# The signal Activity Monitor's pressure graph uses — far more honest than
# free-% (which stayed >30% through a 40 GB swap event).
mem_pressure_level=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || echo "N/A")

# ── Append CSV row (schema v3, 21 columns) ────────────────────────────────────
printf '"%s",%s,%s,%s,%s,%s,%s,%s,"%s",%s,"%s",%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
  "$TIMESTAMP" \
  "${LOAD_1M:-0}" \
  "${LOAD_5M:-0}" \
  "${LOAD_15M:-0}" \
  "${mem_free_pct:-0}" \
  "${swap_used_mb:-0}" \
  "${swap_out_total:-0}" \
  "${compressed_pages:-0}" \
  "${TOP_CPU_CMD:-unknown}" \
  "${TOP_CPU_PCT:-0}" \
  "${TOP_MEM_CMD:-unknown}" \
  "${TOP_MEM_MB:-0}" \
  "${gpu_util_pct}" \
  "${thermal_level:-0}" \
  "${battery_pct}" \
  "${battery_health_pct}" \
  "${cpu_power_mw}" \
  "${disk_free_gb}" \
  "${power_source}" \
  "${mem_pressure_level}" \
  "${batt_cycles:-N/A}" \
  >> "$LOG_FILE"

# ── Also write the sample to SQLite (v2 store) ────────────────────────────────
# The CSV stays the source of truth during the transition; a database hiccup
# must never cost a CSV row, so failures here are swallowed.
# shellcheck source=lib/db.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/db.sh"
{
  mhk_db_init   # idempotent (~5 ms); also adds tables from newer schema versions
  _ps=$power_source; case "$_ps" in ac|battery) ;; *) _ps="" ;; esac
  mhk_sql "INSERT OR IGNORE INTO samples VALUES (
    $(mhk_sqlstr "$TIMESTAMP"),
    $(mhk_sqlnum "${LOAD_1M:-}"), $(mhk_sqlnum "${LOAD_5M:-}"), $(mhk_sqlnum "${LOAD_15M:-}"),
    $(mhk_sqlnum "$mem_free_pct"), $(mhk_sqlnum "$swap_used_mb"), $(mhk_sqlnum "$swap_out_total"),
    $(mhk_sqlnum "$compressed_pages"),
    $(mhk_sqlstr "${TOP_CPU_CMD:-}"), $(mhk_sqlnum "${TOP_CPU_PCT:-}"),
    $(mhk_sqlstr "${TOP_MEM_CMD:-}"), $(mhk_sqlnum "${TOP_MEM_MB:-}"),
    $(mhk_sqlnum "$gpu_util_pct"), $(mhk_sqlnum "${thermal_level:-}"),
    $(mhk_sqlnum "$battery_pct"), $(mhk_sqlnum "$battery_health_pct"),
    $(mhk_sqlnum "$disk_free_gb"), $(mhk_sqlstr "$_ps"),
    $(mhk_sqlnum "$mem_pressure_level"), $(mhk_sqlnum "${batt_cycles:-}"),
    'logger');"
} 2>/dev/null || true

# ── Per-app roll-up (helpers counted under their app: "Browser Helper" → Dia) ─
# ~0.06 s. Keeps the 5 busiest apps by CPU, by memory and by energy. A gap
# longer than two intervals (sleep) leaves CPU/energy empty for that sample.
# shellcheck source=lib/procs.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/procs.sh"
{
  _apps_state="$MHK_STATE_DIR/apps_prev.tsv"
  mkdir -p "$MHK_STATE_DIR"
  mhk_snapshot | mhk_app_rollup "$_apps_state" "$_apps_state.new" 660 > "$_apps_state.rollup"
  mv "$_apps_state.new" "$_apps_state"
  _r="$_apps_state.rollup"
  { awk -F'\t' '$3 != "-" && $3 > 0' "$_r" | sort -t$'\t' -k3,3 -gr | head -5
    sort -t$'\t' -k4,4 -gr "$_r" | head -5
    awk -F'\t' '$5 != "-" && $5 > 0' "$_r" | sort -t$'\t' -k5,5 -gr | head -5
  } | sort -u | awk -F'\t' -v ts="$TIMESTAMP" '
    function lit(v) { return (v == "-" || v == "") ? "NULL" : v }
    BEGIN { print "BEGIN;" }
    {
      name = $1; gsub(/\047/, "\047\047", name)
      printf "INSERT OR IGNORE INTO app_samples VALUES (\047%s\047, \047%s\047, %s, %s, %s, %s, %s);\n",
        ts, name, $2, lit($3), lit($4), lit($5), lit($6)
    }
    END { print "COMMIT;" }' | mhk_sql
} 2>/dev/null || true

# ── Sleep blockers + power draw (every run, ~0.03 s), wake history (daily, ~4 s niced) ──
# shellcheck source=lib/power.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/power.sh"
mhk_assertions_sample "$TIMESTAMP" 2>/dev/null || true
mhk_power_sample "$TIMESTAMP" "${BATTERY_RAW:-}" 2>/dev/null || true
mhk_wakes_import 2>/dev/null || true

# ── Weekly hidden-drains scan (~20 s CPU once a week, niced) ──────────────────
# Own niced process (launchd runs /bin/bash 3.2, which has no $BASHPID to renice).
if [ ! -f "$MHK_STATE_DIR/scan_last" ] || [ $(( $(date '+%s') - $(stat -f%m "$MHK_STATE_DIR/scan_last") )) -ge 604800 ]; then
  MHK_DB="$MHK_DB" MHK_DATA_DIR="$MHK_DATA_DIR" nice -n 19 /bin/bash -c \
    'source "$1/lib/db.sh"; source "$1/lib/scan.sh"; mhk_weekly_scan' _ "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null || true
fi

# ── Keep the dashboard fresh (every 3 h, only once `mhk ui` has created it) ──
# ~0.6 s CPU per rebuild, niced; `mhk ui` always rebuilds on open, so this only
# keeps a bookmarked copy from going stale.
DASHBOARD="$MHK_DATA_DIR/dashboard.html"
if [ -f "$DASHBOARD" ] && [ $(( $(date '+%s') - $(stat -f%m "$DASHBOARD" 2>/dev/null || echo 0) )) -ge 10800 ]; then
  nice -n 19 bash "$(dirname "${BASH_SOURCE[0]}")/mac_ui.sh" --no-open >/dev/null 2>&1 || true
fi

# ── Weekly disk snapshot (automatic) ──────────────────────────────────────────
# mac_disk_diff.sh needs at least two snapshots to be useful, but it only runs
# when invoked by hand. Take one snapshot per week here so the diff always has
# fresh data. Runs inline (launchd kills backgrounded children on exit) but
# niced, and only once every 7 days.
SNAP_DIR="$HOME/.mac-healthkit/snapshots"
mkdir -p "$SNAP_DIR"
_latest_snap=$(ls -1t "$SNAP_DIR"/disk_*.txt 2>/dev/null | head -1 || true)
_snap_age_days=999
if [ -n "${_latest_snap:-}" ]; then
  _snap_mtime=$(stat -f%m "$_latest_snap" 2>/dev/null || echo 0)
  _snap_age_days=$(( ( $(date '+%s') - _snap_mtime ) / 86400 ))
fi
if [ "$_snap_age_days" -ge 7 ]; then
  nice -n 19 du -sh "$HOME/Library"/*/ 2>/dev/null | sort -rh \
    > "$SNAP_DIR/disk_$(date '+%Y-%m-%d').txt" || true
fi
