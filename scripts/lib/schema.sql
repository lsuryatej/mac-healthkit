-- mac-healthkit SQLite schema (v1 of the database; CSV schema v3 maps onto it).
-- Applied idempotently by mhk_db_init in scripts/lib/db.sh.
-- Timestamps are local time, 'YYYY-MM-DD HH:MM:SS', so they sort and compare as text.
-- Unknown or untrustworthy values are stored as NULL, never as 'N/A' or 0.

PRAGMA journal_mode = WAL;

CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT
);

-- One row per logger run (every 5 minutes while the Mac is awake).
CREATE TABLE IF NOT EXISTS samples (
  ts                  TEXT PRIMARY KEY,
  load_1m             REAL,
  load_5m             REAL,
  load_15m            REAL,
  mem_free_pct        REAL,     -- memory_pressure "free percentage"
  swap_used_mb        INTEGER,
  swap_out_total      INTEGER,  -- cumulative since boot
  compressed_pages    INTEGER,
  top_cpu_proc        TEXT,
  top_cpu_pct         REAL,
  top_mem_proc        TEXT,
  top_mem_mb          INTEGER,
  gpu_util_pct        REAL,
  thermal_level       INTEGER,
  battery_pct         REAL,
  battery_health_pct  REAL,     -- NominalChargeCapacity / DesignCapacity
  disk_free_gb        REAL,
  power_source        TEXT,     -- 'ac' | 'battery'
  mem_pressure_level  INTEGER,  -- 1 normal, 2 warn, 4 critical
  battery_cycle_count INTEGER,
  source              TEXT      -- 'csv-v1' | 'csv-v2' | 'csv-v3' | 'logger'
) WITHOUT ROWID;

-- Alerts raised by the watcher.
CREATE TABLE IF NOT EXISTS events (
  ts     TEXT NOT NULL,
  type   TEXT NOT NULL,
  detail TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (ts, type, detail)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS events_by_type ON events (type, ts);

-- Weekly `du` of ~/Library subfolders. path is relative to $HOME, e.g. 'Library/Caches'.
CREATE TABLE IF NOT EXISTS disk_snapshots (
  taken_on TEXT NOT NULL,     -- 'YYYY-MM-DD'
  path     TEXT NOT NULL,
  kb       INTEGER NOT NULL,
  PRIMARY KEY (taken_on, path)
) WITHOUT ROWID;

-- Per-app roll-up, written by the logger alongside each sample (db schema 2).
-- Only the busiest apps are kept per sample: top 5 by CPU, memory and energy.
-- cpu_pct is % of one core averaged over the interval since the previous
-- sample (Activity Monitor's convention); NULL when the Mac slept in between.
-- mem_mb is phys_footprint (or RSS when the probe helper isn't available).
-- energy is the kernel's billed-energy rate in relative units: compare apps,
-- don't read it as watts.
CREATE TABLE IF NOT EXISTS app_samples (
  ts            TEXT NOT NULL,
  app           TEXT NOT NULL,
  procs         INTEGER,
  cpu_pct       REAL,
  mem_mb        INTEGER,
  energy        REAL,
  wakeups_per_s REAL,
  PRIMARY KEY (ts, app)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS app_samples_by_app ON app_samples (app, ts);

-- Runaway-memory findings from the leak detector (db schema 2).
-- kind: 'growing' (steady climb) or 'huge' (very large regardless of trend).
-- tab_* are filled only when tab names are turned on (`mhk tabs on`);
-- tab_method says how the tab was identified: 'js-heap' (measured) or
-- 'history-match' (renderer start time matched a page visit: likely, not certain).
CREATE TABLE IF NOT EXISTS leaks (
  ts         TEXT NOT NULL,
  pid        INTEGER NOT NULL,
  app        TEXT,
  process    TEXT,
  kind       TEXT,
  mem_mb     INTEGER,
  growth_mb  INTEGER,
  minutes    INTEGER,
  tab_title  TEXT,
  tab_url    TEXT,
  tab_method TEXT,
  PRIMARY KEY (ts, pid)
) WITHOUT ROWID;

-- Sleep, wake and dark-wake events from `pmset -g log` (db schema 3), imported
-- daily. macOS keeps only about a week of this log, so the table is the history.
-- kind: 'dark' (background wake, screen off), 'wake' (full wake), 'sleep'.
-- reason is pmset's raw text; analysis.sql turns it into plain English.
CREATE TABLE IF NOT EXISTS wakes (
  ts         TEXT NOT NULL,
  kind       TEXT NOT NULL,
  reason     TEXT,
  on_battery INTEGER,
  charge     INTEGER,
  secs       INTEGER,     -- how long that state lasted, when pmset says
  PRIMARY KEY (ts, kind)
) WITHOUT ROWID;

-- Who was holding the Mac (or its display) awake at each logger sample (db schema 3).
-- for_process names the app an assertion was created on behalf of (e.g. the
-- browser behind coreaudiod's "audio is playing" assertion), when macOS says.
CREATE TABLE IF NOT EXISTS assertions (
  ts          TEXT NOT NULL,
  pid         INTEGER NOT NULL,
  process     TEXT,
  type        TEXT NOT NULL,
  name        TEXT NOT NULL DEFAULT '',
  for_process TEXT,
  held_s      INTEGER,
  PRIMARY KEY (ts, pid, type, name)
) WITHOUT ROWID;

-- Power at each logger sample, from the battery controller (db schema 4).
-- system_mw is the whole Mac's draw (PowerTelemetryData.SystemLoad).
-- battery_mw is signed: negative = battery discharging, positive = charging.
-- not_charging_reason is Apple's raw code (0 = charging normally; non-zero
-- covers full, optimized/limited charging, and too-weak or paused adapters).
CREATE TABLE IF NOT EXISTS power_samples (
  ts                  TEXT PRIMARY KEY,
  system_mw           INTEGER,
  battery_mw          INTEGER,
  voltage_mv          INTEGER,
  amperage_ma         INTEGER,
  plugged             INTEGER,
  charging            INTEGER,
  adapter_w           INTEGER,
  not_charging_reason INTEGER,
  max_capacity_mah    INTEGER
) WITHOUT ROWID;

-- Weekly scan results (db schema 5). kind:
--   'chromium' an installed app that ships its own Chromium (detail: Electron / CEF / browser)
--   'agent'    a launchd plist in a LaunchAgents / LaunchDaemons folder (detail: where)
--   'devdir'   a dependency or build folder under ~ (count: files Spotlight has indexed)
--   'disk'     a cache or system file that takes space without showing up anywhere obvious
CREATE TABLE IF NOT EXISTS scan_items (
  taken_on TEXT NOT NULL,     -- 'YYYY-MM-DD'
  kind     TEXT NOT NULL,
  name     TEXT NOT NULL,
  detail   TEXT,
  size_kb  INTEGER,
  count    INTEGER,
  PRIMARY KEY (taken_on, kind, name)
) WITHOUT ROWID;

INSERT OR IGNORE INTO meta (key, value) VALUES ('db_schema_version', '1');
UPDATE meta SET value = '5' WHERE key = 'db_schema_version' AND CAST(value AS INTEGER) < 5;
UPDATE meta SET value = '4' WHERE key = 'db_schema_version' AND CAST(value AS INTEGER) < 4;
UPDATE meta SET value = '3' WHERE key = 'db_schema_version' AND CAST(value AS INTEGER) < 3;
UPDATE meta SET value = '2' WHERE key = 'db_schema_version' AND CAST(value AS INTEGER) < 2;
