#!/usr/bin/env bash
# tabs.sh — name the browser tab behind a runaway renderer (source this file)
#
# Opt-in (`mhk tabs on`), Chromium browsers with an AppleScript dictionary:
# Arc, Dia, Google Chrome, Brave. Two ways to pick the tab:
#   js-heap        with tab_js=1: run one read-only line in each loaded tab
#                  (performance.memory.usedJSHeapSize) and take the largest.
#                  Needs the browser's "Allow JavaScript from Apple Events".
#   history-match  otherwise: the renderer's start time is matched against the
#                  profile's History database, limited to tabs that are open
#                  now. Labelled "likely": Chromium pre-starts spare renderers.
# Nothing here reads page content, and nothing runs unless the user turned it on.
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0

MHK_DATA_DIR="${MHK_DATA_DIR:-$HOME/.mac-healthkit}"
MHK_STATE_DIR="${MHK_STATE_DIR:-$MHK_DATA_DIR/state}"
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

mhk_tabs_enabled()   { [ "$(mhk_config_get tab_attribution 0)" = "1" ]; }
mhk_tabs_supported() { case "$1" in Arc|Dia|"Google Chrome"|"Brave Browser") return 0 ;; esac; return 1; }

_mhk_profile_root() {
  case "$1" in
    Arc) echo "$HOME/Library/Application Support/Arc/User Data" ;;
    Dia) echo "$HOME/Library/Application Support/Dia/User Data" ;;
    "Google Chrome") echo "$HOME/Library/Application Support/Google/Chrome" ;;
    "Brave Browser") echo "$HOME/Library/Application Support/BraveSoftware/Brave-Browser" ;;
  esac
}

_mhk_running() {     # never launches the app
  [ "$(osascript -e "application \"$1\" is running" 2>/dev/null)" = "true" ]
}

# All open tabs: window  tab  loading  title  url   (tab-separated, one per line)
mhk_tabs_list() {
  local app="$1"
  mhk_tabs_supported "$app" && _mhk_running "$app" || return 1
  osascript 2>/dev/null <<OSA
set out to ""
tell application "$app"
  set wi to 0
  repeat with w in windows
    set wi to wi + 1
    set ti to 0
    repeat with t in tabs of w
      set ti to ti + 1
      try
        set ld to (loading of t) as text
      on error
        set ld to "false"
      end try
      set out to out & wi & tab & ti & tab & ld & tab & (title of t) & tab & (URL of t) & linefeed
    end repeat
  end repeat
end tell
return out
OSA
}

# JS heap per loaded tab: heap_bytes  title  url. Loading tabs are skipped, and
# each tab gets 2 s; a tab that doesn't answer is left out.
mhk_tabs_js_heaps() {
  local app="$1"
  mhk_tabs_supported "$app" && _mhk_running "$app" || return 1
  osascript 2>/dev/null <<OSA
set out to ""
set js to "(performance && performance.memory) ? String(performance.memory.usedJSHeapSize) : '-1'"
tell application "$app"
  repeat with w in windows
    repeat with t in tabs of w
      try
        if not (loading of t) then
          with timeout of 2 seconds
            tell t to set r to execute javascript js
          end timeout
          set out to out & r & tab & (title of t) & tab & (URL of t) & linefeed
        end if
      end try
    end repeat
  end repeat
end tell
return out
OSA
}

# Echoes "method<TAB>title<TAB>url" for the tab most likely behind renderer PID.
mhk_tab_for_renderer() {
  local app="$1" pid="$2" start="$3" tabs best
  tabs=$(mhk_tabs_list "$app") || return 1
  [ -n "$tabs" ] || return 1

  if [ "$(mhk_config_get tab_js 0)" = "1" ]; then
    best=$(mhk_tabs_js_heaps "$app" | awk -F'\t' '$1 + 0 >= 209715200 && $1 + 0 > m { m = $1 + 0; b = $2 "\t" $3 } END { if (b != "") print b }')
    if [ -n "$best" ]; then printf 'js-heap\t%s\n' "$best"; return 0; fi
  fi

  # History: visits from ~2 min before the renderer started to 10 min after,
  # restricted to URLs open right now; closest visit after the start wins.
  local root tmp h chrome_start
  root=$(_mhk_profile_root "$app"); [ -d "$root" ] || return 1
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/mhk_tabs.XXXXXX")
  printf '%s\n' "$tabs" | awk -F'\t' 'NF >= 5 { print $5 "\t" $4 }' > "$tmp/open.tsv"
  chrome_start=$(( (start + 11644473600) * 1000000 ))   # Chromium time: µs since 1601
  for h in "$root"/*/History; do
    [ -f "$h" ] || continue
    cp "$h" "$tmp/History" 2>/dev/null || continue      # the live file is locked
    sqlite3 -batch -separator $'\t' "$tmp/History" "
      SELECT urls.url, visits.visit_time - $chrome_start FROM visits JOIN urls ON urls.id = visits.url
      WHERE visits.visit_time BETWEEN $chrome_start - 120000000 AND $chrome_start + 600000000;" 2>/dev/null
  done > "$tmp/visits.tsv"
  best=$(awk -F'\t' '
    FILENAME ~ /open/ { title[$1] = $2; next }
    ($1 in title) { d = $2 < 0 ? -$2 * 4 : $2   # prefer visits after the start
                    if (b == "" || d < bd) { bd = d; b = title[$1] "\t" $1 } }
    END { if (b != "") print b }' "$tmp/open.tsv" "$tmp/visits.tsv")
  rm -rf "$tmp"
  [ -n "$best" ] || return 1
  printf 'history-match\t%s\n' "$best"
}

# `mhk tabs test` drops a request file; the leak agent answers it on its next
# run so macOS asks for Automation permission on behalf of the agent.
mhk_tabs_answer_test_request() {
  local req="$MHK_STATE_DIR/tabs_test_request" res="$MHK_STATE_DIR/tabs_test_result" app n out=""
  [ -f "$req" ] || return 0
  rm -f "$req"
  for app in Arc Dia "Google Chrome" "Brave Browser"; do
    _mhk_running "$app" || continue
    if n=$(mhk_tabs_list "$app" | grep -c .); then out="$out$app: $n tabs readable"$'\n'
    else out="$out$app: no access (allow it in System Settings > Privacy & Security > Automation)"$'\n'; fi
  done
  printf '%s' "${out:-No supported browser (Arc, Dia, Chrome, Brave) is running.}" > "$res"
}
