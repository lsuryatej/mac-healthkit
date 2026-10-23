#!/usr/bin/env bash
# procs.sh — process snapshots attributed to apps (source this file, don't run it)
#
# mhk_snapshot prints one line per process:
#   key  pid  footprint_bytes  cpu_ns  energy  wakeups  app  name  path
# key is "pid:start" so a recycled PID never inherits another process's history.
# app is the outermost .app bundle the executable lives in ("Browser Helper
# (Renderer)" inside Dia.app → "Dia"); bare executables keep their own name.
#
# Fast path: helpers/mhk-probe (compiled once with the system C compiler) gives
# phys_footprint, exact CPU time, wakeups and billed energy in ~5 ms. Without a
# compiler it falls back to ps (RSS instead of footprint, no energy/wakeups).
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0

MHK_DATA_DIR="${MHK_DATA_DIR:-$HOME/.mac-healthkit}"
MHK_PROBE="$MHK_DATA_DIR/bin/mhk-probe"
MHK_STATE_DIR="$MHK_DATA_DIR/state"
_MHK_PROCS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_MHK_PROBE_SRC="$_MHK_PROCS_DIR/../../helpers/mhk-probe.c"

# Build the probe if it's missing or older than its source. A failed build is
# remembered for a day so a Mac without a compiler doesn't retry every 5 minutes.
mhk_probe_ensure() {
  [ -x "$MHK_PROBE" ] && [ ! "$_MHK_PROBE_SRC" -nt "$MHK_PROBE" ] && return 0
  local failed="$MHK_STATE_DIR/probe_build_failed"
  if [ -f "$failed" ] && [ $(( $(date '+%s') - $(stat -f%m "$failed") )) -lt 86400 ]; then return 1; fi
  mkdir -p "$(dirname "$MHK_PROBE")" "$MHK_STATE_DIR"
  # xcrun --find avoids triggering the "install developer tools" dialog when CLT is absent
  if xcrun --find cc >/dev/null 2>&1 && cc -O2 -o "$MHK_PROBE.tmp" "$_MHK_PROBE_SRC" 2>/dev/null; then
    mv "$MHK_PROBE.tmp" "$MHK_PROBE"; rm -f "$failed"; return 0
  fi
  rm -f "$MHK_PROBE.tmp"; touch "$failed"; return 1
}

# awk program shared by both paths: turns a path into an app name.
_MHK_APP_AWK='
function app_of(path,    i, seg, n, parts) {
  if (path == "") return ""
  i = index(path, ".app/")
  if (i == 0 && path ~ /\.app$/) i = length(path) - 3
  if (i > 0) { seg = substr(path, 1, i - 1); n = split(seg, parts, "/"); return parts[n] }
  if (path ~ /com\.apple\.WebKit\./) return "WebKit (Safari, Mail, web views)"
  n = split(path, parts, "/"); return parts[n]
}
function name_of(path,    n, parts) { n = split(path, parts, "/"); return parts[n] }
'

mhk_snapshot() {
  local now; now=$(date '+%s')
  if mhk_probe_ensure; then
    # Probe for everything it can read; ps fills CPU time for processes owned by
    # other users (WindowServer, root daemons), which the probe can't see.
    { ps -axo pid=,time= | awk '{print "PS\t" $1 "\t" $2}'; "$MHK_PROBE"; } | awk -F'\t' -v OFS='\t' "$_MHK_APP_AWK"'
      function ps_secs(t,   d, a, n, s) {   # [[dd-]hh:]mm:ss.cc
        d = 0; if (index(t, "-")) { d = substr(t, 1, index(t, "-") - 1); t = substr(t, index(t, "-") + 1) }
        n = split(t, a, ":"); s = a[n] + 0
        if (n >= 2) s += a[n - 1] * 60
        if (n >= 3) s += a[n - 2] * 3600
        return s + d * 86400
      }
      $1 == "PS" { pscpu[$2] = ps_secs($3); next }
      {
        pid = $1; cpu = $5
        if (cpu == "-" && (pid in pscpu)) cpu = sprintf("%.0f", pscpu[pid] * 1e9)
        print pid ":" $3, pid, $4, cpu, $6, $7, app_of($8), name_of($8), $8
      }'
  else
    ps -axo pid=,etime=,rss=,time=,comm= | awk -v OFS='\t' -v now="$now" "$_MHK_APP_AWK"'
      function secs(t,   d, a, n, s) {
        d = 0; if (index(t, "-")) { d = substr(t, 1, index(t, "-") - 1); t = substr(t, index(t, "-") + 1) }
        n = split(t, a, ":"); s = a[n] + 0
        if (n >= 2) s += a[n - 1] * 60
        if (n >= 3) s += a[n - 2] * 3600
        return s + d * 86400
      }
      {
        pid = $1; start = now - int(secs($2)); rss = $3 * 1024; cpu = sprintf("%.0f", secs($4) * 1e9)
        path = $0; sub(/^[[:space:]]*[0-9]+[[:space:]]+[^[:space:]]+[[:space:]]+[0-9]+[[:space:]]+[^[:space:]]+[[:space:]]+/, "", path)
        # etime-derived start drifts by a second between runs; round so the key stays stable
        print pid ":" int(start / 10) * 10, pid, rss, cpu, "-", "-", app_of(path), name_of(path), path
      }'
  fi
}

# Per-app roll-up between the previous snapshot and now.
#   mhk_app_rollup PREV_STATE NEW_STATE MAX_GAP_SEC  < snapshot
# Prints: app  procs  cpu_pct  mem_mb  energy_per_s  wakeups_per_s
# (cpu/energy/wakeups are "-" when there's no usable previous snapshot, e.g.
# first run or the Mac slept longer than MAX_GAP_SEC). Writes NEW_STATE.
mhk_app_rollup() {
  local prev="$1" new="$2" max_gap="$3" now; now=$(date '+%s')
  mkdir -p "$(dirname "$prev")" "$(dirname "$new")"
  [ -f "$prev" ] || : > "$prev"
  awk -F'\t' -v OFS='\t' -v now="$now" -v max_gap="$max_gap" -v prevfile="$prev" -v newstate="$new" '
    FILENAME == prevfile {              # previous state: "#epoch" line, then key cpu energy wakeups
      if ($1 ~ /^#/) prev_t = substr($1, 2) + 0
      else { pc[$1] = $2; pe[$1] = $3; pw[$1] = $4 }
      next
    }
    !started {
      started = 1
      dt = now - prev_t
      valid = (prev_t > 0 && dt >= 30 && dt <= max_gap)
      printf "#%d\n", now > newstate
    }
    {
      key = $1; app = $7; if (app == "") app = "unknown"
      split(key, kk, ":"); start = kk[2] + 0
      procs[app]++
      if ($3 != "-") { mem[app] += $3; memknown[app] = 1 }
      print key, $4, $5, $6 > newstate
      if (!valid) next
      # A process seen last time contributes its delta; one born since then
      # contributes everything it has used; anything else contributes nothing.
      if (key in pc) {
        dc = ($4 != "-" && pc[key] != "-") ? $4 - pc[key] : 0
        de = ($5 != "-" && pe[key] != "-") ? $5 - pe[key] : 0
        dw = ($6 != "-" && pw[key] != "-") ? $6 - pw[key] : 0
      } else if (start >= prev_t) {
        dc = ($4 != "-") ? $4 : 0; de = ($5 != "-") ? $5 : 0; dw = ($6 != "-") ? $6 : 0
      } else { dc = 0; de = 0; dw = 0 }
      if (dc > 0) cpu[app] += dc
      if (de > 0) en[app] += de
      if (dw > 0) wk[app] += dw
    }
    END {
      for (a in procs) {
        m = (a in memknown) ? sprintf("%.0f", mem[a] / 1048576) : "-"   # processes of other users are unreadable
        if (valid) print a, procs[a], sprintf("%.1f", cpu[a] / 1e9 / dt * 100), m,
                         sprintf("%.0f", en[a] / dt), sprintf("%.1f", wk[a] / dt)
        else       print a, procs[a], "-", m, "-", "-"
      }
    }
  ' "$prev" -
}
