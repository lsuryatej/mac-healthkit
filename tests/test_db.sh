#!/usr/bin/env bash
# test_db.sh — importer + export regression test on a synthetic data dir
# Runs entirely in a temp HOME; never touches ~/.mac-healthkit.
# Usage: bash tests/test_db.sh
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/mhk_test.XXXXXX")
trap 'rm -rf "$T"' EXIT
export HOME="$T" MHK_DB="$T/.mac-healthkit/mhk.db"
mkdir -p "$T/.mac-healthkit/logs" "$T/.mac-healthkit/snapshots"

FAILS=0
check() {  # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then printf '  ok    %s\n' "$1"
  else printf '  FAIL  %s: expected [%s], got [%s]\n' "$1" "$2" "$3"; FAILS=$((FAILS + 1)); fi
}
q() { sqlite3 "$MHK_DB" "$1"; }

# ── Fixture: all three CSV schemas, garbage values, a stray header, a duplicate ──
H="timestamp,load_1m,load_5m,load_15m,mem_free_pct,swap_used_mb,swap_out_total,compressed_pages,top_cpu_proc,top_cpu_pct,top_mem_proc,top_mem_mb,gpu_util_pct,thermal_level,battery_pct,battery_health_pct,cpu_power_mw,disk_free_gb,power_source,mem_pressure_level,battery_cycle_count"
cat > "$T/.mac-healthkit/logs/health.csv" <<CSV
$H
"2026-04-01 09:07:35",2.73,3.36,3.46,2.8,43916,292785,"WindowServer",15.6,"corespotlightd",461,N/A
"2026-04-01 09:12:35",2.21,2.79,3.17,1.9,43916,302951,"COMMAND",%CPU,"Brave",472,N/A
"2026-05-10 05:44:09",5.17,4.32,4.05,48,7276,532797,381774,"corespotlightd",211.2,"corespotlightd",576,memory"=71303168},0,59,1.6,N/A
timestamp,load_1m,stray,header
"2026-06-12 10:26:57",2.0,2.0,2.0,60,100,1,2,"Brave",50.0,"Brave",900,12,0,80,98.3,N/A
"2026-06-12 13:09:27",3.0,3.0,3.0,55,200,1,2,"node",80.0,"Claude",700,40,0,70,98.2,N/A,135.0,ac,1,93
"2026-06-12 13:09:27",3.0,3.0,3.0,55,200,1,2,"node",80.0,"Claude",700,40,0,70,98.2,N/A,135.0,ac,1,93
"2026-06-12 13:14:27",31.0,3.0,3.0,55,200,1,2,"sharingd",80.0,"Claude",700,N/A,0,N/A,N/A,N/A,N/A,battery,2,N/A
CSV
cat > "$T/.mac-healthkit/logs/events.csv" <<CSV
timestamp,type,detail
"2026-06-12 14:50:21",heavy_tabs,"1 tabs 864MB total"
"2026-06-12 15:00:00",mem_hog,"Dia 3182MB"
CSV
printf ' 39G\t%s/Library/Application Support/\n8.1G\t%s/Library/Caches/\n' "$T" "$T" > "$T/.mac-healthkit/snapshots/disk_2026-10-11.txt"
printf ' 38G\t%s/Library/Application Support/\n8.0G\t%s/Library/Caches/\n' "$T" "$T" > "$T/.mac-healthkit/snapshots/disk_2026-10-18.txt"

echo "importer"
bash "$REPO/scripts/mac_migrate.sh" >/dev/null
check "rows imported (stray header skipped, duplicate merged)" 6 "$(q 'SELECT count(*) FROM samples')"
check "schemas detected" "csv-v1:2 csv-v2:2 csv-v3:2" "$(q "SELECT group_concat(source || ':' || n, ' ') FROM (SELECT source, count(*) n FROM samples GROUP BY source ORDER BY source)")"
check "v1 aligned (no compressed_pages column)" "WindowServer|15.6|corespotlightd|461" "$(q "SELECT top_cpu_proc, top_cpu_pct, top_mem_proc, top_mem_mb FROM samples WHERE ts='2026-04-01 09:07:35'")"
check "v1 ps header row nulled" "|" "$(q "SELECT top_cpu_proc, top_cpu_pct FROM samples WHERE ts='2026-04-01 09:12:35'")"
check "v1 free-% dropped (different formula)" "" "$(q "SELECT mem_free_pct FROM samples WHERE ts='2026-04-01 09:07:35'")"
check "pre-fix GPU/battery garbage nulled" "|" "$(q "SELECT gpu_util_pct, battery_health_pct FROM samples WHERE ts='2026-05-10 05:44:09'")"
check "first clean row kept" "12.0|98.3" "$(q "SELECT gpu_util_pct, battery_health_pct FROM samples WHERE ts='2026-06-12 10:26:57'")"
check "N/A becomes NULL" "||" "$(q "SELECT gpu_util_pct, battery_pct, battery_cycle_count FROM samples WHERE ts='2026-06-12 13:14:27'")"
check "events imported" 2 "$(q 'SELECT count(*) FROM events')"
check "snapshot paths relative, padded size parsed" "Library/Application Support|40894464" "$(q "SELECT path, kb FROM disk_snapshots WHERE taken_on='2026-10-11' ORDER BY kb DESC LIMIT 1")"

bash "$REPO/scripts/mac_migrate.sh" >/dev/null
check "re-run is idempotent" "6|2|4" "$(q 'SELECT (SELECT count(*) FROM samples), (SELECT count(*) FROM events), (SELECT count(*) FROM disk_snapshots)')"

echo "sql literals"
source "$REPO/scripts/lib/db.sh"
check "apostrophe escaped" "'it''s'" "$(mhk_sqlstr "it's")"
check "non-numbers become NULL" "NULL NULL NULL 3.5" "$(mhk_sqlnum N/A) $(mhk_sqlnum %CPU) $(mhk_sqlnum 1.2.3) $(mhk_sqlnum 3.5)"

echo "export"
json=$(bash "$REPO/scripts/mac_export.sh")
check "valid JSON with all sections" "ok" "$(printf '%s' "$json" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
need = {"verdict","status","monthly","daily","battery_wear","disk_forecast","disk_growth","spikes","nights","gaps"}
print("ok" if need <= d.keys() else sorted(need - d.keys()))')"
check "thin data says it is still collecting" "Collecting data" "$(printf '%s' "$json" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["verdict"]["text"].split(":")[0])')"
check "spike from a macOS daemon is tagged system" "system" "$(printf '%s' "$json" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["spikes"][0]["cause"])')"
check "disk growth sees the 1 GB shrink" "-1.0" "$(printf '%s' "$json" | python3 -I -c 'import json,sys; print([g["change_gb"] for g in json.load(sys.stdin)["disk_growth"] if g["path"].endswith("Support")][0])')"

echo "dashboard"
bash "$REPO/scripts/mac_ui.sh" --no-open --out "$T/dash.html" >/dev/null
check "data inlined, placeholder gone" "0" "$(grep -c '__MHK_DATA__' "$T/dash.html" || true)"
check "inlined JSON is the export" "Collecting data" "$(sed -n 's/.*const MHK_DATA = \(.*\);<\/script>.*/\1/p' "$T/dash.html" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["verdict"]["text"].split(":")[0])')"
check "no external requests" "0" "$(grep -cE '(src|href)="https?://' "$T/dash.html" || true)"
MHK_DB="$T/none.db" bash "$REPO/scripts/mac_ui.sh" --no-open --out "$T/empty.html" >/dev/null
check "no database gives the no-data page" "1" "$(grep -c 'const MHK_DATA = null;' "$T/empty.html")"

echo "app attribution"
source "$REPO/scripts/lib/procs.sh"
app_of() { awk "$_MHK_APP_AWK"'{ print app_of($0) }' <<< "$1"; }
check "Chromium helper counted under its app" "Dia" "$(app_of '/Applications/Dia.app/Contents/Frameworks/ArcCore.framework/Versions/A/Helpers/Browser Helper (Renderer).app/Contents/MacOS/Browser Helper (Renderer)')"
check "system app" "Activity Monitor" "$(app_of '/System/Applications/Utilities/Activity Monitor.app/Contents/MacOS/Activity Monitor')"
check "bare daemon keeps its name" "WindowServer" "$(app_of '/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer')"
check "WebKit content grouped" "WebKit (Safari, Mail, web views)" "$(app_of '/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent')"

# Roll-up: two snapshots 300 s apart. Dia: helper +30 s CPU, main +15 s, a new
# helper born in between with 3 s; Claude +0; an unreadable WindowServer.
now=$(date '+%s'); p=$((now - 300)); old=$((now - 9000))
printf '#%d\n1:%d\t10000000000\t100\t5\n2:%d\t5000000000\t50\t2\n9:%d\t1000000000\t-\t-\n' "$p" "$old" "$old" "$old" > "$T/prev.tsv"
printf '1:%d\t1\t1073741824\t40000000000\t400\t65\tDia\tBrowser Helper (Renderer)\tx\n2:%d\t2\t536870912\t20000000000\t150\t32\tDia\tDia\tx\n3:%d\t3\t104857600\t3000000000\t10\t3\tDia\tBrowser Helper\tx\n9:%d\t9\t-\t1000000000\t-\t-\tWindowServer\tWindowServer\tx\n' \
  "$old" "$old" "$((now - 60))" "$old" > "$T/snap.tsv"
roll=$(mhk_app_rollup "$T/prev.tsv" "$T/next.tsv" 660 < "$T/snap.tsv")
check "app CPU = summed deltas / interval" "Dia	3	16.0	1636	1	0.3" "$(awk -F'\t' '$1 == "Dia"' <<< "$roll")"
check "unreadable memory stays unknown" "WindowServer	1	0.0	-	0	0.0" "$(awk -F'\t' '$1 == "WindowServer"' <<< "$roll")"
printf '#%d\n' $((now - 5000)) > "$T/stale.tsv"
check "slept too long: CPU unknown, memory still known" "Dia	3	-	1636	-	-" "$(mhk_app_rollup "$T/stale.tsv" "$T/next2.tsv" 660 < "$T/snap.tsv" | awk -F'\t' '$1 == "Dia"')"

echo "leak detector"
t0=1792760000; flags=""
for i in $(seq 0 30); do
  r=$((800 + i * 100)); now=$((t0 + i * 120))
  { printf '4242:%d\t4242\t%d\t1\t-\t-\tDia\tBrowser Helper (Renderer)\tx\n' $((t0 - 5000)) $((r * 1048576))
    printf '77:%d\t77\t%d\t1\t-\t-\tClaude\tClaude\tx\n' $((t0 - 9000)) $((2048 * 1048576))
    [ "$i" -ge 25 ] && printf '99:%d\t99\t%d\t1\t-\t-\tLM Studio\tLM Studio\tx\n' $((t0 - 100)) $((7000 * 1048576))
  } > "$T/leak-snap.tsv"
  out=$(MHK_LEAK_NOW=$now MHK_SNAPSHOT_FILE="$T/leak-snap.tsv" MHK_LEAK_NOTIFY=0 bash "$REPO/scripts/mac_leak.sh")
  [ -n "$out" ] && flags="$flags[$((i * 2))m] $out "
done
check "growing tab caught early (1.9 GB, 22 min)" "1" "$(grep -c '\[22m\] Dia (a tab or web view) is using 1.9 GB and growing: up 1.1 GB in 22 min.' <<< "$flags")"
check "huge app flagged once" "1" "$(grep -o 'LM Studio is using' <<< "$flags" | wc -l | tr -d ' ')"
check "steady 2 GB app never flagged" "0" "$(grep -c 'Claude' <<< "$flags" || true)"
check "leaks stored" "2" "$(q 'SELECT count(*) FROM leaks')"

echo "tab match"
P="$T/Library/Application Support/Dia/User Data/Default"; mkdir -p "$P"
cs() { echo $(( ($1 + 11644473600) * 1000000 )); }
sqlite3 "$P/History" "CREATE TABLE urls(id INTEGER PRIMARY KEY, url TEXT); CREATE TABLE visits(id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);
  INSERT INTO urls VALUES (1,'https://figma.com/d'),(2,'https://mail.google.com/'),(3,'https://closed.example/');
  INSERT INTO visits(url, visit_time) VALUES (2,$(cs $((t0 - 90)))),(1,$(cs $((t0 + 40)))),(3,$(cs $((t0 + 5))));"
source "$REPO/scripts/lib/tabs.sh"
mhk_tabs_list() { printf '1\t1\tfalse\tInbox\thttps://mail.google.com/\n1\t2\tfalse\tFigma file\thttps://figma.com/d\n'; }
check "history match picks the open tab visited at renderer start" "history-match	Figma file	https://figma.com/d" "$(mhk_tab_for_renderer Dia 1 "$t0")"
mhk_config_set tab_js 1
mhk_tabs_js_heaps() { printf '52428800\tInbox\thttps://mail.google.com/\n3221225472\tFigma file\thttps://figma.com/d\n'; }
check "JS heap wins when enabled" "js-heap	Figma file	https://figma.com/d" "$(mhk_tab_for_renderer Dia 1 "$t0")"

echo
[ "$FAILS" -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
