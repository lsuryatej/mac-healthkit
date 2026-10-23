#!/usr/bin/env bash
# mac_migrate.sh — Import CSV history, incidents and disk snapshots into SQLite
# Reads all three historical CSV schemas (12, 17 and 21 columns) by field count,
# stores known-bad values as NULL instead of dropping rows, and is safe to run
# any number of times (rows are keyed on timestamp; re-runs only add new data).
# The CSV files are never modified.
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -euo pipefail
trap '' PIPE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/db.sh
source "$SCRIPT_DIR/lib/db.sh"

LOG_DIR="$MHK_DATA_DIR/logs"
SNAP_DIR="$MHK_DATA_DIR/snapshots"

# Before this moment the logger wrote garbage into the GPU and battery-health
# columns (see PRODUCT_AUDIT.md §3a). The first clean row is 10:26:57.
GARBAGE_CUTOFF='2026-06-12 10:26:00'

if [ -t 1 ]; then
  GREEN='\033[0;32m'; DGRAY='\033[2;37m'; PURPLE='\033[1;38;5;135m'; RESET='\033[0m'
else
  GREEN=''; DGRAY=''; PURPLE=''; RESET=''
fi
ok() { printf "  ${GREEN}✓${RESET}  %s\n" "$1"; }

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/mhk_migrate.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

printf "\n${PURPLE}  mac-healthkit migrate${RESET}  ${DGRAY}→ %s${RESET}\n\n" "$MHK_DB"
mhk_db_init
before=$(mhk_sql "SELECT count(*) FROM samples;")

# ── Samples ──────────────────────────────────────────────────────────────────
# Prefix every data row with its field count so SQL can tell schemas apart.
# No field ever contains a comma (process names come from `ps -c`), so a plain
# comma split gives the true count. Header lines, including stray ones from old
# rotations, are dropped. Short rows are padded to 21 fields so sqlite's
# .import doesn't warn once per row.
: > "$TMP_DIR/samples.csv"
for f in "$LOG_DIR/health.csv.1" "$LOG_DIR/health.csv"; do
  [ -f "$f" ] || continue
  awk -F',' '$1 !~ /timestamp/ && NF>=12 {
    nf = NF; line = $0
    # v1 had no compressed_pages column: open an empty slot after field 7 so
    # the remaining fields line up with v2/v3.
    if (nf == 12) { line = $1; for (i = 2; i <= 12; i++) line = line "," $i (i == 7 ? "," : "") }
    for (i = nf + (nf == 12); i < 21; i++) line = line ","
    print nf "," line
  }' "$f" >> "$TMP_DIR/samples.csv"
done
csv_rows=$(wc -l < "$TMP_DIR/samples.csv" | tr -d ' ')

# num(x): x as a number, or NULL when it isn't one ('N/A', '%CPU', '').
num() { echo "CASE WHEN trim($1) GLOB '*[0-9]*' AND trim($1) NOT GLOB '*[^0-9.-]*' THEN CAST(trim($1) AS REAL) END"; }

mhk_sql <<SQL
DROP TABLE IF EXISTS _import_samples;
CREATE TABLE _import_samples (nf, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11,
  c12, c13, c14, c15, c16, c17, c18, c19, c20, c21);
.import --csv "$TMP_DIR/samples.csv" _import_samples

INSERT OR IGNORE INTO samples
SELECT
  c1,
  $(num c2), $(num c3), $(num c4),
  -- v1's free-% came from a different calculation (single-digit values)
  CASE WHEN nf <> '12' THEN $(num c5) END,
  CAST($(num c6) AS INTEGER), CAST($(num c7) AS INTEGER), CAST($(num c8) AS INTEGER),
  -- v1 sometimes captured ps's own header row ("COMMAND", "%CPU")
  CASE WHEN c9  NOT IN ('COMMAND', 'unknown', '') THEN c9 END,
  CASE WHEN c9  NOT IN ('COMMAND', 'unknown', '') THEN $(num c10) END,
  CASE WHEN c11 NOT IN ('COMMAND', 'unknown', '') THEN c11 END,
  CASE WHEN c11 NOT IN ('COMMAND', 'unknown', '') THEN CAST($(num c12) AS INTEGER) END,
  CASE WHEN c1 >= '$GARBAGE_CUTOFF' AND $(num c13) BETWEEN 0 AND 100 THEN $(num c13) END,
  CAST($(num c14) AS INTEGER),
  CASE WHEN $(num c15) BETWEEN 0 AND 100 THEN $(num c15) END,
  CASE WHEN c1 >= '$GARBAGE_CUTOFF' AND $(num c16) BETWEEN 50 AND 105 THEN $(num c16) END,
  -- c17 was cpu_power_mw: always N/A without sudo, dropped
  $(num c18),
  CASE WHEN c19 IN ('ac', 'battery') THEN c19 END,
  CASE WHEN c20 IN ('1', '2', '4') THEN CAST(c20 AS INTEGER) END,
  CAST($(num c21) AS INTEGER),
  CASE nf WHEN '12' THEN 'csv-v1' WHEN '17' THEN 'csv-v2' ELSE 'csv-v3' END
FROM _import_samples
WHERE c1 GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]';

DROP TABLE _import_samples;
SQL

after=$(mhk_sql "SELECT count(*) FROM samples;")
ok "Samples: $csv_rows CSV rows read, $(( after - before )) new, $after total in database"

# ── Incidents ────────────────────────────────────────────────────────────────
if [ -f "$LOG_DIR/events.csv" ]; then
  ev_before=$(mhk_sql "SELECT count(*) FROM events;")
  mhk_sql <<SQL
DROP TABLE IF EXISTS _import_events;
CREATE TABLE _import_events (ts, type, detail);
.import --csv --skip 1 "$LOG_DIR/events.csv" _import_events
INSERT OR IGNORE INTO events SELECT ts, type, coalesce(detail, '') FROM _import_events
  WHERE ts GLOB '[0-9][0-9][0-9][0-9]-*';
DROP TABLE _import_events;
SQL
  ev_after=$(mhk_sql "SELECT count(*) FROM events;")
  ok "Incidents: $(( ev_after - ev_before )) new, $ev_after total"
fi

# ── Disk snapshots ───────────────────────────────────────────────────────────
# du -sh lines look like " 39G<TAB>/Users/me/Library/Application Support/".
# Store sizes in KB and paths relative to $HOME.
: > "$TMP_DIR/snapshots.tsv"
snap_files=0
for f in "$SNAP_DIR"/disk_*.txt; do
  [ -f "$f" ] || continue
  snap_files=$(( snap_files + 1 ))
  day=$(basename "$f" .txt); day=${day#disk_}
  awk -v day="$day" -v home="$HOME/" -F'\t' '
    NF >= 2 {
      size = $1; gsub(/[[:space:]]/, "", size)
      unit = substr(size, length(size)); n = substr(size, 1, length(size) - 1) + 0
      kb = (unit == "T") ? n * 1073741824 : (unit == "G") ? n * 1048576 \
         : (unit == "M") ? n * 1024 : (unit == "K") ? n : (unit == "B") ? n / 1024 : size + 0
      path = $2; sub(/\/$/, "", path)
      if (index(path, home) == 1) path = substr(path, length(home) + 1)
      printf "%s\t%s\t%.0f\n", day, path, kb
    }' "$f" >> "$TMP_DIR/snapshots.tsv"
done
if [ "$snap_files" -gt 0 ]; then
  mhk_sql <<SQL
DROP TABLE IF EXISTS _import_snapshots;
CREATE TABLE _import_snapshots (taken_on, path, kb);
.mode tabs
.import "$TMP_DIR/snapshots.tsv" _import_snapshots
INSERT OR IGNORE INTO disk_snapshots SELECT taken_on, path, CAST(kb AS INTEGER) FROM _import_snapshots;
DROP TABLE _import_snapshots;
SQL
  ok "Disk snapshots: $snap_files files, $(mhk_sql "SELECT count(DISTINCT taken_on) FROM disk_snapshots;") dates in database"
fi

# ── Summary ──────────────────────────────────────────────────────────────────
mhk_sql "INSERT OR REPLACE INTO meta VALUES ('last_migrate', datetime('now', 'localtime'));"
mhk_sql -separator '  ' "SELECT '    ' || source, count(*) || ' rows', min(ts) || ' → ' || max(ts)
  FROM samples GROUP BY source ORDER BY min(ts);"
nulled=$(mhk_sql "SELECT count(*) FROM samples WHERE source <> 'csv-v1' AND ts < '$GARBAGE_CUTOFF';")
printf "\n  ${DGRAY}GPU and battery-health readings before %s (%s rows) were stored as empty: the old logger recorded garbage there.${RESET}\n\n" \
  "$GARBAGE_CUTOFF" "$nulled"
