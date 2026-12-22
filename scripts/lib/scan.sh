#!/usr/bin/env bash
# scan.sh — the weekly hidden-drains scan (source this file; needs db.sh)
#
# Once a week, niced, ~20 s CPU (≈ 0.1 s an hour averaged):
#   chromium  apps that each ship their own copy of Chromium (Electron, CEF, browsers)
#   agent     launchd agents and daemons, so new background items can be spotted
#   devdir    node_modules / venv / target / build folders under ~, their size,
#             and how many of their files Spotlight has indexed
#   disk      caches and system files that quietly take space
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0

MHK_STATE_DIR="${MHK_STATE_DIR:-$MHK_DATA_DIR/state}"
MHK_SCAN_HOME="${MHK_SCAN_HOME:-$HOME}"      # overridable for tests
MHK_SCAN_APPS="${MHK_SCAN_APPS:-/Applications $HOME/Applications}"

_mhk_scan_chromium() {
  local dir app name
  for dir in $MHK_SCAN_APPS; do
    for app in "$dir"/*.app; do
      [ -d "$app" ] || continue
      name=$(basename "$app" .app)
      if   [ -d "$app/Contents/Frameworks/Electron Framework.framework" ]; then printf 'chromium\t%s\tElectron\t\t\n' "$name"
      elif [ -d "$app/Contents/Frameworks/Chromium Embedded Framework.framework" ]; then printf 'chromium\t%s\tCEF\t\t\n' "$name"
      else
        case "$name" in
          "Google Chrome"|Arc|Dia|"Brave Browser"|"Microsoft Edge"|Vivaldi|Opera|Comet|Chromium)
            printf 'chromium\t%s\tbrowser\t\t\n' "$name" ;;
        esac
      fi
    done
  done
  return 0
}

_mhk_scan_agents() {
  local dir scope f
  for dir in "$MHK_SCAN_HOME/Library/LaunchAgents:your agents" "/Library/LaunchAgents:all-users agents" "/Library/LaunchDaemons:system daemons"; do
    scope=${dir#*:}; dir=${dir%%:*}
    for f in "$dir"/*.plist; do
      [ -f "$f" ] && printf 'agent\t%s\t%s\t\t\n' "$(basename "$f" .plist)" "$scope"
    done
  done
  return 0
}

_mhk_scan_devdirs() {
  local d size count
  { find "$MHK_SCAN_HOME" -maxdepth 5 \( -path "$MHK_SCAN_HOME/Library" -o -path "$MHK_SCAN_HOME/.Trash" \) -prune -o \
    -type d \( -name node_modules -o -name .venv -o -name venv -o -name target -o -name DerivedData -o -name .gradle -o -name build \) \
    -prune -print 2>/dev/null || true; } |
  while IFS= read -r d; do
    size=$(du -sk "$d" 2>/dev/null | cut -f1) || true
    # kMDItemDisplayName (not kMDItemFSName, which matches nothing) counts indexed files
    count=$(mdfind -onlyin "$d" -count 'kMDItemDisplayName == "*"' 2>/dev/null) || true
    printf 'devdir\t%s\t\t%s\t%s\n' "${d#$MHK_SCAN_HOME/}" "${size:-}" "${count:-}"
  done
  return 0
}

_mhk_scan_disk() {
  local entry label p size snaps swap tilde='~'   # a variable: bash 3.2 and 5 disagree on a literal ~ here
  # label|path, relative to home unless absolute. Nested paths (Homebrew inside
  # Caches) are listed for detail; analysis.sql leaves them out of totals.
  for entry in "Caches (all apps)|Library/Caches" "Homebrew downloads|Library/Caches/Homebrew" \
               "npm cache|.npm" "General tool cache (~/.cache)|.cache" "pnpm store|Library/pnpm" \
               "Cargo registry|.cargo/registry" "Xcode build data|Library/Developer/Xcode/DerivedData" \
               "iOS simulators|Library/Developer/CoreSimulator" "Docker disk image|Library/Containers/com.docker.docker" \
               "iPhone backups|Library/Application Support/MobileSync/Backup" \
               "Claude VM bundles|Library/Application Support/Claude/vm_bundles"; do
    label=${entry%%|*}; p=${entry#*|}
    case "$p" in /*) ;; *) p="$MHK_SCAN_HOME/$p" ;; esac
    [ -e "$p" ] || continue
    size=$(du -sk "$p" 2>/dev/null | cut -f1) || true
    [ -n "$size" ] && printf 'disk\t%s\t%s\t%s\t\n' "$label" "${p/#$MHK_SCAN_HOME/$tilde}" "$size"
  done
  size=$(stat -f%z /private/var/vm/sleepimage 2>/dev/null) && printf 'disk\tSleep image\t/private/var/vm/sleepimage\t%s\t\n' $(( size / 1024 ))
  swap=$(ls -l /private/var/vm/swapfile* 2>/dev/null | awk '{s += $5} END {print int(s / 1024)}') || true
  [ "${swap:-0}" -gt 0 ] && printf 'disk\tSwap files\t/private/var/vm\t%s\t\n' "$swap"
  snaps=$(tmutil listlocalsnapshots / 2>/dev/null | grep -c 'com.apple') || true   # grep -c exits 1 on zero
  printf 'disk\tTime Machine local snapshots\t/\t\t%s\n' "${snaps:-0}"
  return 0
}
# Every collector tolerates missing folders and failing tools and returns 0, so
# callers running under `set -e` (tests, scripts) are never cut short.

mhk_weekly_scan() {   # mhk_weekly_scan [--force]
  local stamp="$MHK_STATE_DIR/scan_last" tmp day
  mkdir -p "$MHK_STATE_DIR"
  if [ "${1:-}" != "--force" ] && [ -f "$stamp" ] && [ $(( $(date '+%s') - $(stat -f%m "$stamp") )) -lt 604800 ]; then
    return 0
  fi
  day=$(date '+%Y-%m-%d')
  tmp=$(mktemp "${TMPDIR:-/tmp}/mhk_scan.XXXXXX")
  { _mhk_scan_chromium; _mhk_scan_agents; _mhk_scan_devdirs; _mhk_scan_disk; } > "$tmp"
  mhk_sql <<SQL
CREATE TEMP TABLE _s (kind, name, detail, size_kb, count);
.mode tabs
.import "$tmp" _s
DELETE FROM scan_items WHERE taken_on = '$day';
INSERT OR IGNORE INTO scan_items SELECT '$day', kind, name, nullif(detail, ''),
  CAST(nullif(size_kb, '') AS INTEGER), CAST(nullif(count, '') AS INTEGER) FROM _s;
SQL
  rm -f "$tmp"
  touch "$stamp"
}
