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

echo "sleep and wakes"
source "$REPO/scripts/lib/power.sh"
TAB=$'\t'
cat > "$T/pmset.log" <<LOG
2026-10-22 23:00:00 +0530 Sleep               ${TAB}Entering Sleep state due to 'Clamshell Sleep' Using Batt (Charge:90%) 600 secs
2026-10-22 23:00:02 +0530 Wake Requests       ${TAB}[process=mDNSResponder request=Maintenance deltaSecs=7198 wakeAt=2026-10-23 01:00:00 info="upkeep wake"]
2026-10-22 23:10:00 +0530 DarkWake            ${TAB}DarkWake from Deep Idle [CDNP] : due to smc.sysState.Wake(0x70070000) wifibt SMC.OutboxNotEmpty/ Using BATT (Charge:90%) 21 secs
2026-10-22 23:10:21 +0530 Sleep               ${TAB}Entering Sleep state due to 'Maintenance Sleep':TCPKeepAlive=active Using Batt (Charge:90%) 3000 secs
2026-10-23 00:00:00 +0530 DarkWake            ${TAB}DarkWake from Deep Idle [CDNP] : due to NUB.SPMI0.SW3 nub-spmi0.0x02 rtc/Maintenance Using BATT (Charge:89%) 6 secs
2026-10-23 00:00:06 +0530 Sleep               ${TAB}Entering Sleep state due to 'Maintenance Sleep':TCPKeepAlive=active Using Batt (Charge:89%) 25000 secs
2026-10-23 07:00:00 +0530 Wake                ${TAB}Wake from Deep Idle [CDNVA] : due to smc.sysState.Wake(0x70070000) lid SMC.OutboxNotEmpty RTP.multi-touch/HID Activity Using BATT (Charge:86%)
LOG
MHK_PMSET_LOG_FILE="$T/pmset.log" mhk_wakes_import --force
check "wake log parsed, Wake Requests skipped" "dark:2 sleep:3 wake:1" "$(q "SELECT group_concat(kind || ':' || n, ' ') FROM (SELECT kind, count(*) n FROM wakes GROUP BY kind ORDER BY kind)")"
check "reason, battery, charge, length" "smc.sysState.Wake(0x70070000) wifibt SMC.OutboxNotEmpty/|1|90|21" "$(q "SELECT reason, on_battery, charge, secs FROM wakes WHERE ts='2026-10-22 23:10:00'")"
check "sleep reason without quotes" "Clamshell Sleep" "$(q "SELECT reason FROM wakes WHERE ts='2026-10-22 23:00:00'")"
MHK_PMSET_LOG_FILE="$T/pmset.log" mhk_wakes_import --force
check "re-import adds nothing" "6" "$(q 'SELECT count(*) FROM wakes')"
a() { sqlite3 "$MHK_DB" ".read $REPO/scripts/lib/analysis.sql" "$1"; }
check "wake causes in plain English" "Wi-Fi or Bluetooth traffic|Scheduled maintenance (Power Nap)" "$(a "SELECT group_concat(label, '|') FROM (SELECT label FROM a_wake_reasons ORDER BY label DESC)")"
check "sleep session: lid closed to lid open, 4% over 8 h" "1|8.0|4|2" "$(a "SELECT on_battery, hours, charge_start - charge_end, dark_wakes FROM a_sleep_sessions")"

cat > "$T/assertions.txt" <<ASSERT
Listed by owning process:
   pid 10587(Claude): [0x00005a1f0001a52b] 01:02:05 NoIdleSleepAssertion named: "Electron"
   pid 789(powerd): [0x0000508f0001a3fe] 00:41:53 PreventUserIdleSystemSleep named: "Powerd - Prevent sleep while display is on"
   pid 847(WindowServer): [0x0000508f0009a3fd] 00:01:05 UserIsActive named: "com.apple.iohideventsystem.queue.tickle"
   pid 512(coreaudiod): [0x000000aa00010001] 00:10:00 PreventUserIdleSystemSleep named: "com.apple.audio.context1.preventuseridlesleep"
${TAB}Created for PID: $$.
Kernel Assertions: 0x100=MAGICWAKE
ASSERT
MHK_PMSET_ASSERTIONS_FILE="$T/assertions.txt" mhk_assertions_sample "2026-10-23 02:00:00"
check "blockers kept, normal display/activity ones dropped" "Claude|NoIdleSleepAssertion|Electron|3725 coreaudiod|PreventUserIdleSystemSleep|com.apple.audio.context1.preventuseridlesleep|600" \
  "$(q "SELECT group_concat(process || '|' || type || '|' || name || '|' || held_s, ' ') FROM (SELECT * FROM assertions ORDER BY process)")"
check "audio blocker attributed to the app that created it" "bash" "$(q "SELECT for_process FROM assertions WHERE process='coreaudiod'")"

echo "power and charger"
batt() {  # batt TS plugged(Yes/No) amperage_u64 system_mw [watts]
  mhk_power_sample "$1" "\"ExternalConnected\" = $2 \"IsCharging\" = No \"Voltage\" = 12000 \"Amperage\" = $3 \"AdapterDetails\" = {${5:+\"Watts\"=$5,}\"FamilyCode\"=1} \"ChargerData\" = {\"NotChargingReason\"=0} \"PowerTelemetryData\" = {\"SystemLoad\"=$4} \"AppleRawMaxCapacity\" = 5500"
}
batt "2026-10-23 12:00:00" No 18446744073709551150 6000
check "unsigned amperage converted, battery watts signed" "-466|-5592|0|" "$(q "SELECT amperage_ma, battery_mw, plugged, coalesce(adapter_w, '') FROM power_samples WHERE ts='2026-10-23 12:00:00'")"
batt "2026-10-23 12:05:00" Yes 1200 9000 67
check "charging on a 67 W adapter" "1200|1|67" "$(q "SELECT amperage_ma, plugged, adapter_w FROM power_samples WHERE ts='2026-10-23 12:05:00'")"
# 20 plugged samples on a 30 W adapter, battery draining in 10 of them: the charger can't keep up.
for i in $(seq 10 29); do
  if [ $((i % 2)) -eq 0 ]; then batt "2026-10-23 13:$i:00" Yes 18446744073709550616 34000 30; else batt "2026-10-23 13:$i:00" Yes 500 12000 30; fi
done
check "charger audit flags a too-small adapter" "watch|30|34" "$(a "SELECT d.status, c.usual_adapter_w, CAST(c.peak_need_w AS INTEGER) FROM a_drains d, a_charger c WHERE d.id = 'charger'")"
# App power: 30 battery samples, NordVPN busy in 15 of them, adding ~3.5 W.
for i in $(seq 10 39); do
  ts="2026-10-23 14:$i:00"
  if [ $((i % 2)) -eq 0 ]; then batt "$ts" No 18446744073709551000 9500; q "INSERT INTO app_samples VALUES ('$ts','NordVPN',2,12.0,180,5000,20)"
  else batt "$ts" No 18446744073709551300 6000; fi
done
check "app that adds watts on battery is flagged" "NordVPN|3.5|watch" "$(a "SELECT p.app, p.extra_w, d.status FROM a_app_power p, a_drains d WHERE d.id = 'app_power' LIMIT 1")"

echo "weekly scan"
H="$T/scanhome"; A="$T/scanapps"
mkdir -p "$A/Slack.app/Contents/Frameworks/Electron Framework.framework" "$A/OBS.app/Contents/Frameworks/Chromium Embedded Framework.framework" \
         "$A/Arc.app/Contents" "$A/TextEdit.app/Contents" "$H/Library/LaunchAgents" "$H/proj/node_modules/x" "$H/proj/src" "$H/.npm"
touch "$H/Library/LaunchAgents/com.example.helper.plist"
head -c 2097152 /dev/zero > "$H/proj/node_modules/x/blob"; head -c 1048576 /dev/zero > "$H/.npm/cache"
source "$REPO/scripts/lib/scan.sh"
MHK_SCAN_HOME="$H" MHK_SCAN_APPS="$A" mhk_weekly_scan --force
check "Chromium apps found (Electron, CEF, browser), others ignored" "Arc:browser OBS:CEF Slack:Electron" \
  "$(q "SELECT group_concat(name || ':' || detail, ' ') FROM (SELECT * FROM scan_items WHERE kind = 'chromium' ORDER BY name)")"
check "dev folder found with its size" "proj/node_modules|1" "$(q "SELECT name, size_kb >= 2048 FROM scan_items WHERE kind = 'devdir'")"
check "npm cache measured" "~/.npm|1" "$(q "SELECT detail, size_kb >= 1024 FROM scan_items WHERE kind = 'disk' AND name = 'npm cache'")"
check "first scan: agents recorded, nothing flagged yet" "good" "$(a "SELECT status FROM a_drains WHERE id = 'agents'")"
q "UPDATE scan_items SET taken_on = date(taken_on, '-7 days')"
touch "$H/Library/LaunchAgents/com.sneaky.updater.plist"
MHK_SCAN_HOME="$H" MHK_SCAN_APPS="$A" mhk_weekly_scan --force
check "agent added since last week is flagged" "watch|New since last week: com.sneaky.updater." "$(a "SELECT status, evidence FROM a_drains WHERE id = 'agents'")"
check "scan skips when run again within a week" "0" "$(MHK_SCAN_HOME="$H" MHK_SCAN_APPS="$A" mhk_weekly_scan; echo $?)"

echo "weekly report"
# Thin data: the report still renders every section and says it is collecting.
thin=$(bash "$REPO/scripts/mac_report.sh")
check "report has every section, even when the last action has no fix command" "VERDICT|AT A GLANCE|THIS WEEK AGAINST LAST WEEK|WORTH DOING|WHAT HAPPENED|PIPELINE CHECK" \
  "$(printf '%s\n' "$thin" | grep -E '^[A-Z][A-Z ]+$' | paste -sd '|' -)"
check "thin data says it is still collecting" "1" "$(printf '%s\n' "$thin" | sed -n '/^VERDICT/,/^$/p' | grep -c 'Collecting data')"

# Two weeks of data: load was 4.0 last week and 2.0 this week; cycles 3 then 2.
G="$T/reporthome"; RICH="$G/.mac-healthkit/mhk.db"; mkdir -p "$G/.mac-healthkit"
MHK_DB="$RICH" HOME="$G" bash -c "source '$REPO/scripts/lib/db.sh'; mhk_db_init"
sqlite3 "$RICH" "WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < 4319)
  INSERT INTO samples (ts, load_1m, load_5m, load_15m, mem_free_pct, swap_used_mb, top_cpu_proc, top_cpu_pct, top_mem_proc, top_mem_mb,
                       gpu_util_pct, thermal_level, battery_pct, battery_health_pct, disk_free_gb, power_source, mem_pressure_level, battery_cycle_count, source)
  SELECT datetime('2026-10-06 12:00:00', '+' || (i * 5) || ' minutes'), CASE WHEN i >= 2304 THEN 2.0 ELSE 4.0 END, 2, 2, 60, 500,
         'WindowServer', 5, 'Dia', 900, 10, 0, 80, 91, 70, 'ac', 1, 150 + i / 720, 'logger' FROM n;"
rich=$(MHK_DB="$RICH" HOME="$G" bash "$REPO/scripts/mac_report.sh")
check "week against week: load fell from 4.0 to 2.0, marked better" "Average CPU load 2.0 4.0 ▼ 2.0, better" \
  "$(printf '%s\n' "$rich" | grep 'Average CPU load' | tr -s ' ' | sed 's/^ //')"
check "cycles added compared" "Charge cycles added 2 3 ▼ 1, better" "$(printf '%s\n' "$rich" | grep 'Charge cycles added' | tr -s ' ' | sed 's/^ //')"
check "a metric with no data is left out" "0" "$(printf '%s\n' "$rich" | grep -c 'Battery used per hour')"
check "verdict-only mode" "1" "$(MHK_DB="$RICH" HOME="$G" bash "$REPO/scripts/mac_report.sh" --verdict | grep -c '^[A-Z]')"

echo "notifications"
SHIM="$T/shim"; mkdir -p "$SHIM"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$MHK_SHIM_LOG/osascript.log"\n' > "$SHIM/osascript"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$MHK_SHIM_LOG/open.log"\n' > "$SHIM/open"
printf '#!/bin/bash\ncase "$*" in *vm.loadavg*) echo "{ 9.00 9.00 9.00 }" ;; *) exec /usr/sbin/sysctl "$@" ;; esac\n' > "$SHIM/sysctl"
chmod +x "$SHIM"/*
nq() { HOME="$G" bash "$REPO/scripts/mac_notify.sh" "$@"; }
check "defaults: watcher off, leak and report on" "watch off|leak on|report on" "$(nq status | awk '{print $1, $2}' | paste -sd '|' -)"
nq watch on >/dev/null
check "turned on" "watch on" "$(nq status | awk 'NR==1 {print $1, $2}')"
nq watch off >/dev/null
check "bad usage is refused" "1" "$(nq watch maybe >/dev/null 2>&1; echo $?)"

# The watcher with a pretend load of 9: incident always logged, notification only when switched on.
for mode in default on; do
  W="$T/watch_$mode"; mkdir -p "$W/.mac-healthkit"; : > "$W/osascript.log"
  [ "$mode" = on ] && printf 'watch_notifications=1\n' > "$W/.mac-healthkit/config"
  HOME="$W" MHK_DB="$W/.mac-healthkit/mhk.db" MHK_SHIM_LOG="$W" PATH="$SHIM:$PATH" bash "$REPO/scripts/mac_watch.sh" >/dev/null 2>&1 || true
  eval "inc_$mode=\$(sqlite3 \"$W/.mac-healthkit/mhk.db\" \"SELECT count(*) FROM events WHERE type = 'load_high'\")"
  eval "sent_$mode=\$(grep -c 'High CPU Load' \"$W/osascript.log\" || true)"
done
check "watcher logs the incident whether or not notifications are on" "1 1" "$inc_default $inc_on"
check "watcher is silent by default and speaks when switched on" "0 1" "$sent_default $sent_on"

# The Sunday generator: writes the report, notifies with the verdict, opens it; both can be switched off.
: > "$G/osascript.log"; : > "$G/open.log"
HOME="$G" MHK_DB="$RICH" MHK_SHIM_LOG="$G" PATH="$SHIM:$PATH" bash "$REPO/scripts/mac_report_gen.sh"
rep=$(ls "$G/.mac-healthkit/reports/"weekly_*.txt)
check "report file written, verdict heading first" "VERDICT" "$(sed -n 4p "$rep")"
check "notification carries the verdict" "1" "$(grep -c 'Weekly Mac report' "$G/osascript.log")"
check "report opened" "1" "$(grep -c 'weekly_' "$G/open.log")"
printf 'auto_open=0\nreport_notification=0\n' > "$G/.mac-healthkit/config"
HOME="$G" MHK_DB="$RICH" MHK_SHIM_LOG="$G" PATH="$SHIM:$PATH" bash "$REPO/scripts/mac_report_gen.sh"
check "both can be switched off" "1 1" "$(grep -c . "$G/osascript.log") $(grep -c . "$G/open.log")"

echo "logger end to end (as launchd runs it: /bin/bash, errors swallowed)"
# Every collector inside the logger hides its errors so a failure never costs
# the CSV row, which also means a broken collector fails silently. Run the
# real logger in a throwaway home and check each table actually got written.
L="$T/loggerhome"; mkdir -p "$L/.mac-healthkit"
HOME="$L" MHK_DB="$L/.mac-healthkit/mhk.db" MHK_DATA_DIR="$L/.mac-healthkit" /bin/bash "$REPO/scripts/mac_logger.sh"
lq() { sqlite3 "$L/.mac-healthkit/mhk.db" "$1"; }
check "sample row written" "1" "$(lq 'SELECT count(*) FROM samples')"
check "app roll-up written" "1" "$(lq 'SELECT count(*) > 0 FROM app_samples')"
check "power sample written" "1" "$(lq 'SELECT count(*) FROM power_samples')"
check "wake history imported" "1" "$(lq 'SELECT count(*) > 0 FROM wakes')"
check "weekly scan ran" "1" "$(lq "SELECT count(*) > 0 FROM scan_items WHERE kind = 'agent'")"
check "CSV row matches schema" "21" "$(tail -1 "$L/.mac-healthkit/logs/health.csv" | awk -F, '{print NF}')"

echo
[ "$FAILS" -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
