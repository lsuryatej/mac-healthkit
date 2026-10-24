#!/usr/bin/env bash
# power.sh — sleep, wake and sleep-blocker collectors (source this file)
# Needs db.sh sourced first.
#
# mhk_wakes_import       once a day: new DarkWake/Wake/Sleep lines from
#                        `pmset -g log` (~4 s CPU, niced) + battery power settings
# mhk_assertions_sample  every logger run: who is holding the Mac awake (~10 ms)
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0

MHK_STATE_DIR="${MHK_STATE_DIR:-$MHK_DATA_DIR/state}"

# Assertion types that keep the Mac or its display from sleeping. UserIsActive
# and internal powerd bookkeeping are left out: they follow real use.
_MHK_BLOCKER_TYPES="PreventUserIdleSystemSleep|PreventSystemSleep|NoIdleSleepAssertion|PreventUserIdleDisplaySleep|NoDisplaySleepAssertion"

# Inputs are overridable so tests can feed fixed logs.
_mhk_pmset_log()        { if [ -n "${MHK_PMSET_LOG_FILE:-}" ]; then cat "$MHK_PMSET_LOG_FILE"; else nice -n 19 pmset -g log 2>/dev/null; fi; }
_mhk_pmset_assertions() { if [ -n "${MHK_PMSET_ASSERTIONS_FILE:-}" ]; then cat "$MHK_PMSET_ASSERTIONS_FILE"; else pmset -g assertions 2>/dev/null; fi; }

mhk_wakes_import() {   # mhk_wakes_import [--force]
  local stamp="$MHK_STATE_DIR/wakes_last_import" since tmp
  mkdir -p "$MHK_STATE_DIR"
  if [ "${1:-}" != "--force" ] && [ -f "$stamp" ] && [ $(( $(date '+%s') - $(stat -f%m "$stamp") )) -lt 86400 ]; then
    return 0
  fi
  since=$(mhk_sql "SELECT coalesce(max(ts), '') FROM wakes;" 2>/dev/null)
  tmp=$(mktemp "${TMPDIR:-/tmp}/mhk_wakes.XXXXXX")
  # Line shape: "2026-10-17 08:07:04 +0530 DarkWake   \tDarkWake from ... : due to <reason> Using BATT (Charge:100%) 21 secs"
  _mhk_pmset_log | awk -v since="$since" -v OFS='\t' '
    # "Wake Requests" lines (apps scheduling future wakes) share field 4; skip them.
    ($4 == "DarkWake" || $4 == "Wake" || $4 == "Sleep") && $5 != "Requests" {
      ts = $1 " " $2
      if (ts <= since) next
      kind = ($4 == "DarkWake") ? "dark" : tolower($4)
      text = $0; sub(/^[^\t]*\t/, "", text)
      reason = ""
      if (match(text, /due to .* Using/)) { reason = substr(text, RSTART + 7, RLENGTH - 13) }
      else if (match(text, /due to .*/))  { reason = substr(text, RSTART + 7) }
      gsub(/^[[:space:]\047]+|[[:space:]\047:]+$/, "", reason); sub(/\047:.*/, "", reason)
      batt = (text ~ /Using (BATT|Batt)/) ? 1 : (text ~ /Using AC/) ? 0 : ""
      charge = ""; if (match(text, /Charge:[0-9]+/)) charge = substr(text, RSTART + 7, RLENGTH - 7)
      secs = "";   if (match(text, /[0-9]+ secs/))  { secs = substr(text, RSTART, RLENGTH); sub(/ secs/, "", secs) }
      gsub(/\t/, " ", reason)
      print ts, kind, reason, batt, charge, secs
    }' > "$tmp"
  mhk_sql <<SQL
CREATE TEMP TABLE _w (ts, kind, reason, on_battery, charge, secs);
.mode tabs
.import "$tmp" _w
INSERT OR IGNORE INTO wakes SELECT ts, kind, nullif(reason, ''),
  CAST(nullif(on_battery, '') AS INTEGER), CAST(nullif(charge, '') AS INTEGER), CAST(nullif(secs, '') AS INTEGER) FROM _w;
SQL
  rm -f "$tmp"
  # Battery-power settings that decide how often the Mac wakes itself.
  local settings
  settings=$(pmset -g custom 2>/dev/null | awk '/^Battery Power:/ { b = 1; next } /^[A-Z]/ { b = 0 } b && $2 ~ /^[0-9]+$/ { printf "%s%s=%s", sep, $1, $2; sep = " " }')
  mhk_sql "INSERT OR REPLACE INTO meta VALUES ('pmset_battery', $(mhk_sqlstr "$settings"));"
  touch "$stamp"
}

# Power sample from an AppleSmartBattery ioreg dump the caller already has (no extra
# command). Amperage is reported as an unsigned 64-bit two's-complement number
# (18446744073709551150 = -466 mA); bc does the exact conversion.
mhk_power_sample() {   # mhk_power_sample "YYYY-MM-DD HH:MM:SS" "$BATTERY_RAW"
  local ts="$1" raw="$2" amp
  [ -n "$raw" ] || return 0
  amp=$(printf '%s' "$raw" | grep -oE '"Amperage" = [0-9]+' | grep -oE '[0-9]+$' | head -1)
  if [ "${#amp}" -ge 19 ]; then amp=$(echo "$amp - 18446744073709551616" | bc 2>/dev/null); fi
  printf '%s' "$raw" | awk -v ts="$ts" -v amp="${amp:-}" '
    function num(key,    r) {
      if (match(all, "\"" key "\"[[:space:]]*=[[:space:]]*[0-9]+")) { r = substr(all, RSTART, RLENGTH); sub(/.*=[[:space:]]*/, "", r); return r }
      return "NULL"
    }
    function yes(key) {
      if (match(all, "\"" key "\"[[:space:]]*=[[:space:]]*(Yes|No)")) return (substr(all, RSTART, RLENGTH) ~ /Yes$/) ? 1 : 0
      return "NULL"
    }
    { all = all $0 " " }
    END {
      volt = num("Voltage"); sys = num("SystemLoad"); watts = num("Watts")
      bmw = (amp != "" && volt != "NULL") ? sprintf("%.0f", amp * volt / 1000) : "NULL"
      printf "INSERT OR IGNORE INTO power_samples VALUES (\047%s\047, %s, %s, %s, %s, %s, %s, %s, %s, %s);\n",
        ts, sys, bmw, volt, (amp == "" ? "NULL" : amp), yes("ExternalConnected"), yes("IsCharging"),
        watts, num("NotChargingReason"), num("AppleRawMaxCapacity")
    }' | mhk_sql
}

mhk_assertions_sample() {   # mhk_assertions_sample "YYYY-MM-DD HH:MM:SS"
  local ts="$1"
  _mhk_pmset_assertions | awk -v ts="$ts" -v types="$_MHK_BLOCKER_TYPES" '
    function flush() {
      if (!have) return
      gsub(/\047/, "\047\047", proc); gsub(/\047/, "\047\047", name); gsub(/\047/, "\047\047", forp)
      printf "INSERT OR IGNORE INTO assertions VALUES (\047%s\047, %d, \047%s\047, \047%s\047, \047%s\047, %s, %d);\n",
        ts, pid, proc, type, name, (forp == "" ? "NULL" : "\047" forp "\047"), held
      have = 0
    }
    /Listed by owning process/ { on = 1; next }
    /^Kernel Assertions/ { flush(); on = 0 }
    !on { next }
    /^[[:space:]]+pid [0-9]+\(/ {
      flush()
      # pid 10587(Claude): [0x...] 00:01:05 NoIdleSleepAssertion named: "Electron"
      line = $0; sub(/^[[:space:]]+pid /, "", line)
      pid = line + 0
      proc = line; sub(/^[0-9]+\(/, "", proc); sub(/\):.*/, "", proc)
      rest = line; sub(/^[^]]*\][[:space:]]*/, "", rest)
      split(rest, f, " "); hms = f[1]; type = f[2]
      n = split(hms, t, ":"); held = (n == 3) ? t[1] * 3600 + t[2] * 60 + t[3] : 0
      name = rest; if (sub(/.*named: "/, "", name)) sub(/"[[:space:]]*$/, "", name); else name = ""
      forp = ""
      if (type ~ "^(" types ")$" && !(proc == "powerd" && name ~ /display is on/)) have = 1
      next
    }
    /Created for PID: [0-9]+/ && have { match($0, /PID: [0-9]+/); forpid = substr($0, RSTART + 5, RLENGTH - 5)
      cmd = "ps -o comm= -p " forpid; cmd | getline forp; close(cmd); n = split(forp, pp, "/"); forp = pp[n] }
    END { flush() }' | { printf 'BEGIN;\n'; cat; printf 'COMMIT;\n'; } | mhk_sql
}
