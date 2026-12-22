#!/usr/bin/env bash
# config.sh — read and write ~/.mac-healthkit/config (source this file)
# Plain KEY=VALUE lines. Unknown keys are kept; a missing key means "use the
# default the caller passes", so adding a setting never needs a migration.
#
#   auto_open            1  open the weekly report when it is generated
#   report_notification  1  notify when the weekly report is ready
#   watch_notifications  0  watcher alerts (load, memory, battery, tabs); off by
#                           default, incidents are still logged for the dashboard
#   leak_notifications   1  runaway-memory alerts naming the app or tab
#   tab_attribution      0  name the browser tab behind runaway memory
#   tab_js               0  measure each tab's JavaScript memory (needs the browser setting)
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0

MHK_DATA_DIR="${MHK_DATA_DIR:-$HOME/.mac-healthkit}"
MHK_CONFIG="$MHK_DATA_DIR/config"

mhk_config_get() {   # mhk_config_get KEY DEFAULT
  local v
  v=$(awk -F= -v k="$1" '$1 == k { v = $2 } END { print v }' "$MHK_CONFIG" 2>/dev/null)
  printf '%s' "${v:-$2}"
}

mhk_config_set() {   # mhk_config_set KEY VALUE
  mkdir -p "$MHK_DATA_DIR"; touch "$MHK_CONFIG"
  if grep -q "^$1=" "$MHK_CONFIG"; then
    sed -i '' "s|^$1=.*|$1=$2|" "$MHK_CONFIG"
  else
    printf '%s=%s\n' "$1" "$2" >> "$MHK_CONFIG"
  fi
}
