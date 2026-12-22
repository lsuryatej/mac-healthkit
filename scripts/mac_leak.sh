#!/usr/bin/env bash
# mac_leak.sh — Catch runaway memory early, and say which app (and tab) it is
# Runs every 2 minutes via launchd. Tracks each large process's memory over the
# last ~45 minutes and flags steady growth long before it reaches 15 GB:
#   growing: ≥ 1.5 GB now, up ≥ 1 GB within 30 min, still rising
#   huge:    ≥ 6 GB regardless of trend
# A process is flagged again only after it grows another 2 GB.
# Memory is phys_footprint via helpers/mhk-probe (falls back to ps RSS).
# Cost: one snapshot + awk, ~0.05 s per run.
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -euo pipefail
trap '' PIPE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/db.sh
source "$SCRIPT_DIR/lib/db.sh"
# shellcheck source=lib/procs.sh
source "$SCRIPT_DIR/lib/procs.sh"
# shellcheck source=lib/tabs.sh
source "$SCRIPT_DIR/lib/tabs.sh"

STATE="$MHK_STATE_DIR/leak.tsv"
EVENTS_FILE="$MHK_DATA_DIR/logs/events.csv"
mkdir -p "$MHK_STATE_DIR" "$MHK_DATA_DIR/logs"
[ -f "$STATE" ] || : > "$STATE"

# Thresholds (MB / seconds); overridable for testing.
TRACK_MB="${MHK_LEAK_TRACK_MB:-512}"
GROW_NOW_MB="${MHK_LEAK_GROW_NOW_MB:-1536}"
GROW_BY_MB="${MHK_LEAK_GROW_BY_MB:-1024}"
HUGE_MB="${MHK_LEAK_HUGE_MB:-6144}"
REFLAG_MB="${MHK_LEAK_REFLAG_MB:-2048}"
NOW="${MHK_LEAK_NOW:-$(date '+%s')}"

# A pending `mhk tabs test` request is answered from here, so the one-time
# macOS Automation prompt is attributed to this agent (the thing that will
# later need it), not to Terminal.
mhk_tabs_answer_test_request || true

# State line: key  pid  app  name  last_flag_mb  series ("epoch:mb;epoch:mb;...")
snapshot() { if [ -n "${MHK_SNAPSHOT_FILE:-}" ]; then cat "$MHK_SNAPSHOT_FILE"; else mhk_snapshot; fi; }   # file: tests only
FLAGS=$(snapshot | awk -F'\t' -v OFS='\t' -v now="$NOW" -v statef="$STATE" -v newf="$STATE.new" \
  -v track="$TRACK_MB" -v grow_now="$GROW_NOW_MB" -v grow_by="$GROW_BY_MB" -v huge="$HUGE_MB" -v reflag="$REFLAG_MB" '
  BEGIN {
    while ((getline line < statef) > 0) {
      split(line, f, "\t"); series[f[1]] = f[6]; lastflag[f[1]] = f[5]
    }
  }
  $3 == "-" { next }
  {
    key = $1; mb = int($3 / 1048576)
    if (mb < track && !(key in series)) next
    if (mb < track / 2) next                     # shrank back to normal: forget it
    # append, keep the last 45 minutes
    s = (key in series ? series[key] ";" : "") now ":" mb
    n = split(s, pts, ";"); keep = ""; oldest = now; min30 = mb; ago10 = -1
    for (i = 1; i <= n; i++) {
      split(pts[i], tv, ":"); t = tv[1] + 0; v = tv[2] + 0
      if (t < now - 2700) continue
      keep = keep (keep == "" ? "" : ";") pts[i]
      if (t < oldest) oldest = t
      if (t >= now - 1800 && v < min30) min30 = v
      if (t <= now - 540) ago10 = v               # last reading at least ~10 min old
    }
    lf = (key in lastflag) ? lastflag[key] + 0 : 0
    span = now - oldest
    kind = ""
    if (mb >= huge && (lf == 0 || mb >= lf + reflag)) kind = "huge"
    else if (mb >= grow_now && span >= 1200 && mb - min30 >= grow_by && ago10 >= 0 && mb > ago10 \
             && (lf == 0 || mb >= lf + reflag)) kind = "growing"
    if (kind != "") {
      lf = mb
      print kind, $2, $7, $8, mb, mb - min30, int(span / 60), key
    }
    print key, $2, $7, $8, lf, keep > newf
  }')
mv "$STATE.new" "$STATE" 2>/dev/null || : > "$STATE"

[ -n "$FLAGS" ] || exit 0

mhk_db_init 2>/dev/null || true
[ -f "$EVENTS_FILE" ] || echo "timestamp,type,detail" > "$EVENTS_FILE"
TS=$(date -r "$NOW" '+%Y-%m-%d %H:%M:%S')

fmt_gb() { awk -v m="$1" 'BEGIN { printf (m >= 1024 ? "%.1f GB" : "%d MB"), (m >= 1024 ? m / 1024 : m) }'; }

while IFS=$'\t' read -r kind pid app name mb growth minutes key; do
  start=${key#*:}
  tab_title=""; tab_url=""; tab_method=""
  if mhk_tabs_enabled && mhk_tabs_supported "$app" && [[ "$name" == *Renderer* ]]; then
    if tab=$(mhk_tab_for_renderer "$app" "$pid" "$start" 2>/dev/null) && [ -n "$tab" ]; then
      IFS=$'\t' read -r tab_method tab_title tab_url <<< "$tab"
    fi
  fi

  what="$app"
  if [ -n "$tab_title" ]; then
    host=$(printf '%s' "$tab_url" | awk -F/ '{print $3}')
    what="$app tab \"${tab_title:0:60}\"${host:+ ($host)}"
    [ "$tab_method" = "history-match" ] && what="$what, likely"
  elif [[ "$name" == *Renderer* ]]; then
    what="$app (a tab or web view)"
  fi
  if [ "$kind" = "growing" ]; then
    msg="$what is using $(fmt_gb "$mb") and growing: up $(fmt_gb "$growth") in ${minutes} min."
  else
    msg="$what is using $(fmt_gb "$mb")."
  fi

  printf '"%s",leak,"%s"\n' "$TS" "$(printf '%s' "$msg" | tr -d '",')" >> "$EVENTS_FILE"
  mhk_sql "INSERT OR IGNORE INTO events VALUES ($(mhk_sqlstr "$TS"), 'leak', $(mhk_sqlstr "$msg"));
           INSERT OR IGNORE INTO leaks VALUES ($(mhk_sqlstr "$TS"), $(mhk_sqlnum "$pid"), $(mhk_sqlstr "$app"),
             $(mhk_sqlstr "$name"), $(mhk_sqlstr "$kind"), $(mhk_sqlnum "$mb"), $(mhk_sqlnum "$growth"),
             $(mhk_sqlnum "$minutes"), $(mhk_sqlstr "$tab_title"), $(mhk_sqlstr "$tab_url"), $(mhk_sqlstr "$tab_method"));" \
    2>/dev/null || true

  # The one notification v2 keeps on by default: nothing else can name the tab.
  if [ "${MHK_LEAK_NOTIFY:-$(mhk_config_get leak_notifications 1)}" = "1" ]; then
    safe=$(printf '%s' "$msg" | tr -d '"\\')
    osascript -e "display notification \"$safe\" with title \"Memory growing\" subtitle \"mac-healthkit\"" 2>/dev/null || true
  fi
  echo "$msg"
done <<< "$FLAGS"
