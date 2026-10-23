#!/usr/bin/env bash
# db.sh — shared SQLite helpers for mac-healthkit (source this file, don't run it)
# Uses /usr/bin/sqlite3, which ships with macOS — still zero dependencies.
# Part of mac-healthkit: https://github.com/lsuryatej/mac-healthkit
# License: GPL-3.0

MHK_DATA_DIR="${MHK_DATA_DIR:-$HOME/.mac-healthkit}"
MHK_DB="${MHK_DB:-$MHK_DATA_DIR/mhk.db}"
MHK_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Run SQL against the database. The logger and watcher can fire at the same
# moment, so wait up to 5 s for a lock instead of failing.
mhk_sql() {
  sqlite3 -batch -cmd '.timeout 5000' "$MHK_DB" "$@"
}

# Create the database and apply the schema. Idempotent, cheap (~5 ms).
mhk_db_init() {
  mkdir -p "$MHK_DATA_DIR"
  mhk_sql < "$MHK_LIB_DIR/schema.sql" >/dev/null
}

# SQL literal for a number: prints the value, or NULL if it isn't numeric
# (N/A, empty, '%CPU' from a mangled ps header, ...).
mhk_sqlnum() {
  case "${1:-}" in
    ''|*[!0-9.-]*|*.*.*|-|.) printf 'NULL' ;;
    *) printf '%s' "$1" ;;
  esac
}

# SQL literal for text: single-quoted with embedded quotes doubled; NULL if empty or N/A.
mhk_sqlstr() {
  local q="'"
  case "${1:-}" in
    ''|N/A) printf 'NULL' ;;
    *) printf "'%s'" "${1//$q/$q$q}" ;;
  esac
}
