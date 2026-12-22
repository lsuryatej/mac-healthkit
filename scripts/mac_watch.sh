#!/usr/bin/env bash
# mac_watch.sh — Passive background alerter via macOS notifications
# Runs every 15 minutes via launchd and records incidents (runaway memory is the
# leak detector's job, every 2 min). Sends native notifications only when
# watch_notifications=1 in ~/.mac-healthkit/config (`mhk notify watch on`).
# Part of mac-healthkit: https://github.com/yourusername/mac-healthkit
# License: GPL-3.0
set -euo pipefail

STATE_DIR="$HOME/.mac-healthkit"
STATE_FILE="$STATE_DIR/watch_state.txt"
EVENTS_FILE="$STATE_DIR/logs/events.csv"
DEBOUNCE_MINUTES=30
# shellcheck source=lib/db.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/db.sh"
# shellcheck source=lib/config.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/config.sh"
# Off by default: live alerts are what Vorssaint and iStat Menus are for. The
# watcher still records every incident for the dashboard (`mhk notify watch on`).
WATCH_NOTIFY=$(mhk_config_get watch_notifications 0)

mkdir -p "$STATE_DIR" "$STATE_DIR/logs"
touch "$STATE_FILE"
[ -f "$EVENTS_FILE" ] || echo "timestamp,type,detail" > "$EVENTS_FILE"

# ── Helpers ───────────────────────────────────────────────────────────────────
float_gt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 > b+0)}'; }
float_lt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 < b+0)}'; }

now_epoch() { date '+%s'; }

# Returns 0 (true) if this key has NOT been alerted within the debounce window
debounce_check() {
  local key="$1"
  local now; now=$(now_epoch)
  local cutoff=$(( now - DEBOUNCE_MINUTES * 60 ))
  local last_alert
  last_alert=$(grep "^${key}=" "$STATE_FILE" 2>/dev/null | cut -d= -f2 || echo 0)
  [ "${last_alert:-0}" -lt "$cutoff" ]
}

debounce_record() {
  local key="$1"
  local now; now=$(now_epoch)
  grep -v "^${key}=" "$STATE_FILE" > "${STATE_FILE}.tmp" 2>/dev/null || true
  echo "${key}=${now}" >> "${STATE_FILE}.tmp"
  mv "${STATE_FILE}.tmp" "$STATE_FILE"
}

send_notification() {
  local title="$1"
  local message="$2"
  [ "$WATCH_NOTIFY" = "1" ] || return 0
  osascript -e "display notification \"${message}\" with title \"${title}\" subtitle \"mac-healthkit\"" \
    2>/dev/null || true
}

# Persist every fired alert so the weekly report can show an incident history.
# Notifications evaporate; this is the paper trail.
log_event() {
  local type="$1" detail="$2" ts
  ts=$(date '+%Y-%m-%d %H:%M:%S')
  # Strip quotes/commas so the CSV stays parseable
  detail=$(echo "$detail" | tr -d '",' )
  printf '"%s",%s,"%s"\n' "$ts" "$type" "$detail" >> "$EVENTS_FILE"
  # Mirror into SQLite (v2 store); never let it break the watcher
  { [ -f "$MHK_DB" ] || mhk_db_init
    mhk_sql "INSERT OR IGNORE INTO events VALUES ($(mhk_sqlstr "$ts"), $(mhk_sqlstr "$type"), coalesce($(mhk_sqlstr "$detail"), ''));"
  } 2>/dev/null || true
}

# ── [1] Load average > 6 ─────────────────────────────────────────────────────
LOAD_RAW=$(sysctl -n vm.loadavg 2>/dev/null || true)
LOAD_1M=$(echo "$LOAD_RAW" | awk '{print $2}')
[ -z "${LOAD_1M:-}" ] && LOAD_1M=$(uptime | sed 's/.*load averages*: //' | awk '{print $1}' | tr -d ',')

if float_gt "${LOAD_1M:-0}" "6"; then
  KEY="load_high"
  if debounce_check "$KEY"; then
    TOP_PROC=$(ps -axco "pid,pcpu,comm" 2>/dev/null | awk 'NR>1' | sort -rk2 | head -1 \
      | awk '{printf "%s (%.0f%%)", $3, $2}')
    send_notification "⚠️ High CPU Load" "Load: ${LOAD_1M} — top: ${TOP_PROC}. Run mhk for details."
    log_event "load_high" "load ${LOAD_1M} top ${TOP_PROC}"
    debounce_record "$KEY"
  fi
fi

# ── [2] Memory free < 15% ─────────────────────────────────────────────────────
free_pct=$(memory_pressure 2>/dev/null \
  | awk '/System-wide memory free percentage/{gsub(/%/,"",$NF); print $NF+0}')
: "${free_pct:=100}"

if float_lt "${free_pct}" "15"; then
  KEY="mem_low"
  if debounce_check "$KEY"; then
    TOP_MEM=$(ps -axco "rss,comm" 2>/dev/null | awk 'NR>1' | sort -rn | head -1 \
      | awk '{printf "%s (%dMB)", $2, int($1/1024)}')
    send_notification "⚠️ Low Memory" "Only ${free_pct}% free. Top: ${TOP_MEM}. Run: sudo purge"
    log_event "mem_low" "${free_pct}% free top ${TOP_MEM}"
    debounce_record "$KEY"
  fi
fi

# ── [3] Thermal throttling ────────────────────────────────────────────────────
THERMAL_LEVEL=$(sysctl -n kern.thermalevel 2>/dev/null || echo 0)
if [ "${THERMAL_LEVEL}" -gt 20 ]; then
  KEY="thermal_throttle"
  if debounce_check "$KEY"; then
    TOP_CPU=$(ps -axco "pcpu,comm" 2>/dev/null | awk 'NR>1' | sort -rn | head -1 \
      | awk '{printf "%s (%.0f%%)", $2, $1}')
    send_notification "🌡️ Thermal Throttling" \
      "Mac is throttling (level ${THERMAL_LEVEL}). Top CPU: ${TOP_CPU}. Check ventilation."
    log_event "thermal" "level ${THERMAL_LEVEL} top ${TOP_CPU}"
    debounce_record "$KEY"
  fi
fi

# ── [4] Battery low (on battery, < 10%) ──────────────────────────────────────
BATTERY_RAW=$(ioreg -r -c AppleSmartBattery -n AppleSmartBattery 2>/dev/null || true)
if [ -n "$BATTERY_RAW" ]; then
  # ioreg packs all battery properties onto one line on Apple Silicon, so
  # awk $NF returns the whole trailing dictionary. Extract exact key=value.
  _batt_int() { ( echo "$BATTERY_RAW" \
    | grep -oE "\"${1}\"[[:space:]]*=[[:space:]]*[0-9]+" \
    | grep -oE '[0-9]+$' | head -1 ) || true; }
  _batt_str() { ( echo "$BATTERY_RAW" \
    | grep -oE "\"${1}\"[[:space:]]*=[[:space:]]*[A-Za-z]+" \
    | grep -oE '[A-Za-z]+$' | head -1 ) || true; }
  batt_soc=$(_batt_int "StateOfCharge")
  batt_current=$(_batt_int "CurrentCapacity")
  batt_max=$(_batt_int "MaxCapacity")
  is_charging=$(_batt_str "IsCharging")
  ext_conn=$(_batt_str "ExternalConnected")

  if [ -n "${batt_soc:-}" ] && [ "${batt_soc:-0}" -gt 0 ]; then
    batt_pct="$batt_soc"
  elif [ -n "${batt_max:-}" ] && [ "${batt_max:-0}" -gt 0 ]; then
    batt_pct=$(awk -v c="${batt_current:-0}" -v m="$batt_max" \
      'BEGIN{printf "%.0f", (c/m)*100}')
  else
    batt_pct=""
  fi
  if [ -n "${batt_pct:-}" ]; then
    # Only alert if on battery (not charging, not plugged in)
    if [ "${is_charging:-}" != "Yes" ] && [ "${is_charging:-}" != "1" ] \
       && [ "${ext_conn:-}" != "Yes" ] && [ "${ext_conn:-}" != "1" ]; then
      if [ "${batt_pct:-100}" -lt 10 ]; then
        KEY="battery_low"
        if debounce_check "$KEY"; then
          send_notification "🔋 Battery Low" \
            "${batt_pct}% remaining. Plug in soon."
          log_event "battery_low" "${batt_pct}% remaining"
          debounce_record "$KEY"
        fi
      fi
    fi
  fi
fi

# ── [5] Any single process > 3 GB RAM ────────────────────────────────────────
while IFS= read -r proc_line; do
  proc_rss_kb=$(echo "$proc_line" | awk '{print $3+0}')
  proc_cmd=$(echo    "$proc_line" | awk '{print $4}')
  proc_mb=$(( proc_rss_kb / 1024 ))

  if [ "$proc_rss_kb" -gt 3145728 ]; then  # 3 GB in KB
    KEY="proc_mem_${proc_cmd}"
    if debounce_check "$KEY"; then
      send_notification "🐘 Memory Hog: ${proc_cmd}" \
        "${proc_mb} MB used. Fix: killall \"${proc_cmd}\""
      log_event "mem_hog" "${proc_cmd} ${proc_mb}MB"
      debounce_record "$KEY"
    fi
  fi
done < <(ps -axco "pid,pcpu,rss,comm" 2>/dev/null | awk 'NR>1' | sort -rk3 | head -20)

# ── [6] Heavy WebKit tabs > 800 MB (rolled up) ───────────────────────────────
# One debounce key for all heavy tabs: tab processes respawn with new PIDs, so
# per-PID keys re-alerted on every respawn and made this the noisiest alert.
HEAVY_TAB_STATS=$(ps -axco "pid,pcpu,rss,comm" 2>/dev/null \
  | awk 'NR>1 && ($4 ~ /WebContent/ || $4 ~ /WebKit\.WebContent/) && $3 > 819200 {
      n++; total+=$3; if($3>max)max=$3
    } END{if(n>0) printf "%d %d %d", n, int(total/1024), int(max/1024)}')

if [ -n "${HEAVY_TAB_STATS:-}" ]; then
  HEAVY_TAB_COUNT=$(echo "$HEAVY_TAB_STATS" | awk '{print $1}')
  HEAVY_TAB_TOTAL=$(echo "$HEAVY_TAB_STATS" | awk '{print $2}')
  HEAVY_TAB_MAX=$(echo   "$HEAVY_TAB_STATS" | awk '{print $3}')
  KEY="webkit_heavy"
  if debounce_check "$KEY"; then
    if [ "$HEAVY_TAB_COUNT" -eq 1 ]; then
      send_notification "🌐 Heavy Browser Tab" \
        "A browser tab is using ${HEAVY_TAB_MAX} MB. Close some tabs."
    else
      send_notification "🌐 Heavy Browser Tabs" \
        "${HEAVY_TAB_COUNT} tabs over 800 MB (${HEAVY_TAB_TOTAL} MB total). Close some tabs."
    fi
    log_event "heavy_tabs" "${HEAVY_TAB_COUNT} tabs ${HEAVY_TAB_TOTAL}MB total"
    debounce_record "$KEY"
  fi
fi

# ── Clean up debounce state older than 24 hours ───────────────────────────────
CUTOFF_24H=$(( $(now_epoch) - 86400 ))
awk -F= -v c="$CUTOFF_24H" '$2+0 > c' "$STATE_FILE" > "${STATE_FILE}.tmp" 2>/dev/null || true
mv "${STATE_FILE}.tmp" "$STATE_FILE"
