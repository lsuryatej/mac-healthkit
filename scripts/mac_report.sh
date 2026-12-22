#!/usr/bin/env bash
# mac_report.sh — the weekly report, verdict first (plain text)
# Built from the same SQL as the dashboard (scripts/lib/analysis.sql), so the
# two never disagree. Order: verdict, status by area, this week against last
# week, what to do about it, what happened, and a one-line pipeline check.
# Usage: mac_report.sh [--verdict]    (--verdict prints just the sentence)
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0
set -euo pipefail
trap '' PIPE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/db.sh
source "$SCRIPT_DIR/lib/db.sh"

if [ ! -f "$MHK_DB" ]; then
  echo "mac_report: no database at $MHK_DB. Run: mhk migrate" >&2
  exit 1
fi
mhk_db_init
mhk_sql "INSERT OR REPLACE INTO meta VALUES ('ncpu', '$(sysctl -n hw.ncpu 2>/dev/null || echo 8)');"

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/mhk_report.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

# One sqlite3 session; each query goes to its own tab-separated file.
{
  echo ".read '$SCRIPT_DIR/lib/analysis.sql'"
  echo ".headers off"
  echo ".mode list"          # not "tabs": that mode quotes text values
  printf ".separator \"\t\"\n"
  q() { echo ".output '$TMP_DIR/$1.tsv'"; echo "$2;"; }
  q verdict  "SELECT verdict FROM a_verdict"
  q status   "SELECT status, area, label FROM a_status ORDER BY CASE area WHEN 'battery' THEN 1 WHEN 'storage' THEN 2 WHEN 'memory' THEN 3 WHEN 'cpu' THEN 4 ELSE 5 END"
  q metrics  "SELECT label, coalesce(cur, ''), coalesce(prev, ''), fmt, coalesce(lower_better, '') FROM a_week_metrics ORDER BY ord"
  q actions  "SELECT title, detail, coalesce(fix, '') FROM a_actions"
  q news     "SELECT kind, substr(at, 1, 16), text FROM a_week_news"
  q alerts   "SELECT n || 'x ' || label FROM a_week_alerts"
  q window   "SELECT substr(date(latest_ts, '-7 days'), 1, 10), substr(latest_ts, 1, 10), latest_ts FROM a_params"
  q coverage "SELECT samples, days_logged FROM a_coverage"
  echo ".output stdout"
} | sqlite3 -batch -readonly -cmd '.timeout 5000' "$MHK_DB"

if [ "${1:-}" = "--verdict" ]; then cat "$TMP_DIR/verdict.tsv"; exit 0; fi

wrap() { fold -s -w "${2:-70}" | sed "s/^/$1/; s/ *$//"; }   # wrap to 70 columns, indent, trim
rule() { printf '%s\n' "────────────────────────────────────────────────────────────────────────"; }

IFS=$'\t' read -r WEEK_FROM WEEK_TO LATEST < "$TMP_DIR/window.tsv" || true
fmt_day() { date -j -f '%Y-%m-%d' "$1" '+%b %-d' 2>/dev/null || echo "$1"; }

echo "mac-healthkit · Weekly Mac report"
echo "$(date '+%A, %B %-d %Y') · covering $(fmt_day "${WEEK_FROM:-}") to $(fmt_day "${WEEK_TO:-}")"
echo ""
echo "VERDICT"
wrap "  " < "$TMP_DIR/verdict.tsv"
echo ""
echo "AT A GLANCE"
awk -F'\t' '{
  sym = ($1 == "good") ? "✓" : ($1 == "watch") ? "▲" : ($1 == "bad") ? "✕" : "?"
  area = ($2 == "cpu") ? "CPU" : toupper(substr($2, 1, 1)) substr($2, 2)
  printf "  %s  %-8s %s\n", sym, area, $3
}' "$TMP_DIR/status.tsv"
echo ""
echo "THIS WEEK AGAINST LAST WEEK"
awk -F'\t' '
  function fmt(f, v) { return sprintf(f, v) }
  $2 == "" { next }
  {
    cur = fmt($4, $2)
    prev = ($3 == "") ? "" : fmt($4, $3)
    change = ""
    if (prev != "") {
      d = $2 - $3
      if (d < 0) d = -d
      if (cur == prev) change = "same"
      else {
        change = (($2 > $3) ? "▲ " : "▼ ") fmt($4, d)
        if ($5 != "") { better = ($5 == 1) ? ($2 < $3) : ($2 > $3); change = change (better ? ", better" : ", worse") }
      }
    }
    printf "  %-26s %10s %10s   %s\n", $1, cur, prev, change
    shown++
  }
  END { }' "$TMP_DIR/metrics.tsv" | { printf '  %-26s %10s %10s\n' "" "this week" "last week"; cat; }
echo ""
echo "WORTH DOING"
if [ -s "$TMP_DIR/actions.tsv" ]; then
  awk -F'\t' '{ printf "%d\t%s\t%s\t%s\n", NR, $1, $2, $3 }' "$TMP_DIR/actions.tsv" | while IFS=$'\t' read -r n title detail fix; do
    echo "  $n. $title"
    printf '%s\n' "$detail" | wrap "     " 67
    # not `[ -n "$fix" ] && echo`: as the loop's last command that returns 1 when
    # there is no fix, and under set -e + pipefail it would cut the report short
    if [ -n "$fix" ]; then echo "     Try: $fix"; fi
  done
else
  echo "  Nothing needs changing this week."
fi
echo ""
echo "WHAT HAPPENED"
printed=0
if [ -s "$TMP_DIR/news.tsv" ]; then
  awk -F'\t' '
    BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", mon, " ") }
    {
      when = ""
      if ($2 ~ /^[0-9]+-[0-9]+-[0-9]+ /) { split($2, dt, /[- :]/); when = sprintf("%s %d, %s:%s", mon[dt[2] + 0], dt[3], dt[4], dt[5]) ": " }
      printf "  - %s%s: %s\n", when, $1, $3
    }' "$TMP_DIR/news.tsv"
  printed=1
fi
if [ -s "$TMP_DIR/alerts.tsv" ]; then
  echo "  - Alerts logged: $(paste -sd ',' "$TMP_DIR/alerts.tsv" | sed 's/,/, /g')"
  printed=1
fi
[ "$printed" -eq 1 ] || echo "  Nothing unusual: no runaway memory, no new background items, no alerts."
echo ""
echo "PIPELINE CHECK"
doctor_out=$(bash "$SCRIPT_DIR/mac_doctor.sh" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' || true)
if printf '%s' "$doctor_out" | grep -qE '▲|✕'; then
  printf '%s\n' "$doctor_out" | grep -E '▲|✕|issue\(s\) found' | sed 's/^ */  /'
else
  echo "  ✓  All checks passed. Every collector is running and the data is clean."
fi
echo ""
rule
echo "  Dashboard: mhk ui     Details: mhk weekly     Notifications: mhk notify"
