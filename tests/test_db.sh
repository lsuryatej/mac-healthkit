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

echo
[ "$FAILS" -eq 0 ] && echo "all passed" || { echo "$FAILS failed"; exit 1; }
