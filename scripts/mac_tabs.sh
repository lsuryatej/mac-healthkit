#!/usr/bin/env bash
# mac_tabs.sh — turn browser-tab naming for the leak detector on or off
# Usage: mhk tabs on [--js] | off | status | test
#   on      name the tab behind a runaway browser renderer (Arc, Dia, Chrome, Brave)
#   --js    also measure each tab's JavaScript memory (exact, needs the browser's
#           "Allow JavaScript from Apple Events" setting); without it the tab is
#           matched from browser history and labelled "likely"
#   test    check that macOS lets the leak agent read your tabs
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/tabs.sh
source "$SCRIPT_DIR/lib/tabs.sh"

LABEL="com.machealthkit.leak"
REQ="$MHK_STATE_DIR/tabs_test_request"
RES="$MHK_STATE_DIR/tabs_test_result"

run_test() {
  mkdir -p "$MHK_STATE_DIR"; rm -f "$RES"; touch "$REQ"
  if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
    echo "Asking the leak agent to read your tabs. If macOS asks whether \"bash\" may control your browser, click OK."
    launchctl kickstart "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
    for _ in $(seq 1 60); do [ -f "$RES" ] && break; sleep 1; done
  else
    echo "The leak agent isn't loaded (run install/install.sh); testing from this Terminal instead."
    mhk_tabs_answer_test_request
  fi
  if [ -f "$RES" ]; then sed 's/^/  /' "$RES"; echo
  else rm -f "$REQ"; echo "  No answer within a minute. If a permission prompt is still open, answer it and run: mhk tabs test"; fi
}

case "${1:-status}" in
  on)
    mhk_config_set tab_attribution 1
    if [ "${2:-}" = "--js" ]; then
      mhk_config_set tab_js 1
      echo "Tab names on, with JavaScript memory measurement."
      echo "In each browser, enable: Developer menu > Allow JavaScript from Apple Events."
      echo "Only one read-only line runs per tab, and only when a renderer is flagged."
    else
      mhk_config_set tab_js 0
      echo "Tab names on (matched from browser history, shown as \"likely\")."
      echo "For exact matches: mhk tabs on --js"
    fi
    run_test ;;
  off)
    mhk_config_set tab_attribution 0; mhk_config_set tab_js 0
    echo "Tab names off. Runaway memory is still reported by app." ;;
  test) run_test ;;
  status)
    printf 'Tab names: %s' "$(mhk_tabs_enabled && echo on || echo off)"
    [ "$(mhk_config_get tab_js 0)" = "1" ] && printf ' (JavaScript memory measurement)'
    echo ;;
  -h|--help|help) sed -n '3,9p' "$0" | sed 's/^# //' ;;
  *) echo "usage: mhk tabs on [--js] | off | status | test" >&2; exit 1 ;;
esac
