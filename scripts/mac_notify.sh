#!/usr/bin/env bash
# mac_notify.sh — choose which notifications mac-healthkit may send
# Usage: mhk notify [status]
#        mhk notify watch|leak|report on|off
#   watch   alerts for high CPU load, low memory, battery, heavy browser tabs
#           (off by default: a live monitor such as Vorssaint does this better;
#           incidents are still logged and shown in the dashboard)
#   leak    runaway memory, naming the app or browser tab (on)
#   report  "your weekly report is ready", with the verdict (on)
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"

onoff() { [ "$1" = "1" ] && echo on || echo off; }

status() {
  printf '  watch   %-3s  alerts for CPU load, memory, battery and heavy tabs (incidents are logged either way)\n' "$(onoff "$(mhk_config_get watch_notifications 0)")"
  printf '  leak    %-3s  runaway memory, naming the app or tab\n' "$(onoff "$(mhk_config_get leak_notifications 1)")"
  printf '  report  %-3s  weekly report ready, with the verdict\n' "$(onoff "$(mhk_config_get report_notification 1)")"
}

key_for() {
  case "$1" in
    watch)  echo watch_notifications ;;
    leak)   echo leak_notifications ;;
    report) echo report_notification ;;
    *) return 1 ;;
  esac
}

case "${1:-status}" in
  status) status ;;
  watch|leak|report)
    key=$(key_for "$1")
    case "${2:-}" in
      on)  mhk_config_set "$key" 1; echo "Notifications for $1: on" ;;
      off) mhk_config_set "$key" 0; echo "Notifications for $1: off" ;;
      *)   echo "usage: mhk notify $1 on|off" >&2; exit 1 ;;
    esac ;;
  -h|--help|help) sed -n '3,10p' "$0" | sed 's/^# //' ;;
  *) echo "usage: mhk notify [status] | watch|leak|report on|off" >&2; exit 1 ;;
esac
