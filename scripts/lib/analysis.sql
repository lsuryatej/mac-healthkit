-- analysis.sql — every number the dashboard and reports show, as TEMP views.
-- Usage: `.read analysis.sql` inside a sqlite3 session on mhk.db, then query the a_* views.
-- Nothing here writes to the database; all objects are TEMP and vanish with the session.
--
-- Thresholds scale with the CPU: meta.ncpu (set by mac_export.sh from hw.ncpu).
--   calm < 0.5×cores ≤ busy < cores ≤ overloaded;  spike ≥ 3×cores
-- Battery wear reference: Apple rates Mac batteries at 80% after 1000 cycles = 0.02 %/cycle.

-- ── Materialised samples with derived calendar fields ────────────────────────
-- Built once per session so the window functions below don't rescan per view.
-- Results that several others read (a_monthly, a_battery_wear, a_disk_forecast,
-- a_recent, a_status) are TEMP TABLEs for the same reason: a view would be
-- recomputed at every reference, which made the verdict cost 0.6 s instead of ~0.2 s.
CREATE TEMP TABLE x AS
SELECT
  s.*,
  substr(ts, 1, 10)                          AS day,
  date(ts, '-6 days', 'weekday 1')           AS week,      -- Monday of the week
  substr(ts, 1, 7)                           AS month,
  CAST(substr(ts, 12, 2) AS INTEGER)         AS hour,
  (julianday(ts) - julianday(lag(ts) OVER (ORDER BY ts))) * 1440 AS gap_min
FROM main.samples s;
CREATE INDEX temp.x_day ON x (day);

CREATE TEMP VIEW a_params AS
SELECT
  coalesce((SELECT CAST(value AS REAL) FROM main.meta WHERE key = 'ncpu'), 8) AS ncpu,
  0.02                                                                         AS spec_wear_per_cycle,
  10.0                                                                         AS disk_floor_gb,
  (SELECT max(ts) FROM x)                                                      AS latest_ts,
  (SELECT max(day) FROM x)                                                     AS today;

-- Is this process name a macOS system job rather than an app the user runs?
-- Lower-case-only names (sharingd, apsd, mds_stores) are Apple daemons, except
-- developer runtimes; CamelCase Apple jobs end in Service/Agent/Extension.
CREATE TEMP VIEW a_proc_kind AS
SELECT DISTINCT top_cpu_proc AS proc,
  CASE
    WHEN top_cpu_proc IS NULL THEN 'unknown'
    WHEN top_cpu_proc GLOB 'com.apple.*'
      OR top_cpu_proc IN ('WindowServer', 'kernel_task', 'launchd', 'Spotlight', 'Finder', 'Dock',
                          'SystemUIServer', 'ControlCenter', 'loginwindow', 'TextInputMenuAgent')
      OR top_cpu_proc GLOB '*Service' OR top_cpu_proc GLOB '*Agent' OR top_cpu_proc GLOB '*Extension'
      OR (top_cpu_proc NOT GLOB '*[A-Z]*'
          AND top_cpu_proc NOT IN ('node', 'bash', 'zsh', 'sh', 'python', 'python3', 'ruby', 'java',
                                   'deno', 'bun', 'go', 'cargo', 'rustc', 'claude', 'ollama', 'docker',
                                   'qemu-system-aarch64', 'ffmpeg', 'git', 'top'))
      THEN 'system'
    ELSE 'app'
  END AS kind
FROM x;

-- ── Monthly rollup ("Mac Physical") ──────────────────────────────────────────
CREATE TEMP TABLE a_monthly AS
WITH r AS (
  SELECT month, load_1m, swap_used_mb,
    row_number() OVER (PARTITION BY month ORDER BY load_1m)      AS rn_load,
    row_number() OVER (PARTITION BY month ORDER BY swap_used_mb) AS rn_swap,
    count(*)     OVER (PARTITION BY month)                       AS cnt
  FROM x
),
p95 AS (
  SELECT month,
    max(CASE WHEN rn_load = CAST(cnt * 0.95 AS INTEGER) + 1 THEN load_1m END)      AS load_p95,
    max(CASE WHEN rn_swap = CAST(cnt * 0.95 AS INTEGER) + 1 THEN swap_used_mb END) AS swap_p95_mb
  FROM r GROUP BY month
),
bh AS (
  SELECT month, avg(battery_health_pct) AS battery_health_median FROM (
    SELECT month, battery_health_pct,
      row_number() OVER (PARTITION BY month ORDER BY battery_health_pct) AS rn,
      count(*)     OVER (PARTITION BY month)                             AS cnt
    FROM x WHERE battery_health_pct IS NOT NULL
  ) WHERE rn IN ((cnt + 1) / 2, (cnt + 2) / 2) GROUP BY month
)
SELECT
  x.month,
  count(*)                                                               AS samples,
  round(count(*) * 5 / 60.0)                                             AS hours_awake,
  round(avg(load_1m), 2)                                                 AS load_avg,
  p95.load_p95,
  round(100.0 * sum(load_1m >= (SELECT ncpu FROM a_params)) / count(*), 1) AS overloaded_pct,
  round(avg(mem_free_pct), 1)                                            AS mem_free_avg,
  round(avg(swap_used_mb))                                               AS swap_avg_mb,
  p95.swap_p95_mb,
  round(100.0 * sum(swap_used_mb > 4096) / count(*), 1)                  AS swap_over_4gb_pct,
  round(100.0 * sum(mem_pressure_level > 1) / nullif(count(mem_pressure_level), 0), 1) AS pressure_warn_pct,
  round(avg(gpu_util_pct), 1)                                            AS gpu_avg,
  round(100.0 * sum(thermal_level > 0) / nullif(count(thermal_level), 0), 2) AS throttled_pct,
  round(bh.battery_health_median, 1)                                     AS battery_health_median,
  min(battery_cycle_count)                                               AS cycles_start,
  max(battery_cycle_count)                                               AS cycles_end,
  round(min(disk_free_gb), 1)                                            AS disk_free_min_gb,
  round(100.0 * sum(power_source = 'ac') / nullif(count(power_source), 0), 1) AS on_ac_pct
FROM x
JOIN p95 USING (month)
LEFT JOIN bh USING (month)
GROUP BY x.month
ORDER BY x.month;

-- ── Daily rollup (charts) ────────────────────────────────────────────────────
CREATE TEMP VIEW a_daily AS
SELECT
  day,
  count(*)                                         AS samples,
  round(avg(load_1m), 2)                           AS load_avg,
  round(max(load_1m), 1)                           AS load_max,
  round(avg(swap_used_mb))                         AS swap_avg_mb,
  max(swap_used_mb)                                AS swap_max_mb,
  round(avg(mem_free_pct), 1)                      AS mem_free_avg,
  round(avg(gpu_util_pct), 1)                      AS gpu_avg,
  round(min(disk_free_gb), 1)                      AS disk_free_min_gb,
  max(battery_cycle_count)                         AS cycles,
  round(100.0 * sum(power_source = 'ac') / nullif(count(power_source), 0)) AS on_ac_pct,
  sum(power_source = 'battery' AND battery_pct < 20) AS low_battery_samples,
  sum(hour < 6)                                    AS overnight_samples
FROM x GROUP BY day ORDER BY day;

-- ── Battery ──────────────────────────────────────────────────────────────────
-- Weekly median smooths the ±3-point jitter in NominalChargeCapacity readings.
CREATE TEMP VIEW a_battery_weeks AS
WITH med AS (
  SELECT week, round(avg(h), 2) AS health_median, max(cnt) AS samples
  FROM (
    SELECT week, battery_health_pct AS h,
      row_number() OVER (PARTITION BY week ORDER BY battery_health_pct) AS rn,
      count(*)     OVER (PARTITION BY week)                             AS cnt
    FROM x WHERE battery_health_pct IS NOT NULL
  )
  WHERE rn IN ((cnt + 1) / 2, (cnt + 2) / 2)
  GROUP BY week
  HAVING max(cnt) >= 50                      -- skip thin weeks (Mac barely used)
)
SELECT med.week, med.health_median, med.samples, max(x.battery_cycle_count) AS cycles
FROM med JOIN x ON x.week = med.week
GROUP BY med.week
ORDER BY med.week;

-- Least-squares fit of weekly median health against cycle count and against time.
CREATE TEMP TABLE a_battery_wear AS
WITH w AS (
  SELECT health_median AS y, cycles AS c, julianday(week) AS t FROM a_battery_weeks WHERE cycles IS NOT NULL
),
fit AS (
  SELECT count(*) AS n,
    (count(*) * sum(c * y) - sum(c) * sum(y)) / nullif(count(*) * sum(c * c) - sum(c) * sum(c), 0) AS slope_per_cycle,
    (count(*) * sum(t * y) - sum(t) * sum(y)) / nullif(count(*) * sum(t * t) - sum(t) * sum(t), 0) AS slope_per_day
  FROM w
),
now AS (
  SELECT health_median AS health_now, cycles AS cycles_now, week AS week_now
  FROM a_battery_weeks ORDER BY week DESC LIMIT 1
),
pace AS (   -- cycles per week over the last 4 weeks
  SELECT (max(battery_cycle_count) - min(battery_cycle_count)) * 7.0
         / nullif(julianday(max(ts)) - julianday(min(ts)), 0) AS cycles_per_week
  FROM x WHERE ts >= datetime((SELECT latest_ts FROM a_params), '-28 days')
),
first AS (SELECT health_median AS health_first, cycles AS cycles_first, week AS week_first
          FROM a_battery_weeks ORDER BY week LIMIT 1)
SELECT
  fit.n                                                    AS weeks_fitted,
  first.week_first, first.health_first, first.cycles_first,
  now.week_now, now.health_now, now.cycles_now,
  round(-fit.slope_per_cycle, 4)                           AS wear_pct_per_cycle,
  round(-fit.slope_per_day * 30.44, 2)                     AS wear_pct_per_month,
  round(-fit.slope_per_cycle / (SELECT spec_wear_per_cycle FROM a_params), 1) AS wear_vs_spec,
  round(pace.cycles_per_week, 1)                           AS cycles_per_week,
  CASE WHEN fit.slope_per_cycle < 0 AND now.health_now > 80
    THEN round((now.health_now - 80) / -fit.slope_per_cycle) END                         AS cycles_to_80,
  CASE WHEN fit.slope_per_cycle < 0 AND now.health_now > 80 AND pace.cycles_per_week > 0
    THEN date(now.week_now, printf('+%d days',
      CAST((now.health_now - 80) / -fit.slope_per_cycle / pace.cycles_per_week * 7 AS INTEGER))) END AS date_at_80
FROM fit, now, pace, first;

-- Charging habits that drive wear, over the last 30 days and all v3 history.
CREATE TEMP VIEW a_battery_habits AS
SELECT
  w.window_name,
  count(*)                                                          AS samples,
  round(100.0 * sum(power_source = 'battery') / count(*), 1)        AS on_battery_pct,
  sum(power_source = 'battery' AND battery_pct < 20)                AS below_20_samples,
  count(DISTINCT CASE WHEN power_source = 'battery' AND battery_pct < 20 THEN day END) AS days_below_20,
  round(sum(power_source = 'ac' AND battery_pct >= 95) * 5 / 60.0)  AS hours_full_on_ac
FROM x
JOIN (SELECT 'last_30_days' AS window_name, datetime((SELECT latest_ts FROM a_params), '-30 days') AS since
      UNION ALL SELECT 'all', '0000') w ON x.ts >= w.since
WHERE power_source IS NOT NULL
GROUP BY w.window_name;

-- ── Disk ─────────────────────────────────────────────────────────────────────
-- Linear trend of daily minimum free space over the last 28 days.
CREATE TEMP TABLE a_disk_forecast AS
WITH d AS (
  SELECT julianday(day) AS t, disk_free_min_gb AS y FROM a_daily
  WHERE disk_free_min_gb IS NOT NULL AND day >= date((SELECT today FROM a_params), '-28 days')
),
fit AS (
  SELECT count(*) AS n,
    (count(*) * sum(t * y) - sum(t) * sum(y)) / nullif(count(*) * sum(t * t) - sum(t) * sum(t), 0) AS slope
  FROM d
),
now AS (SELECT disk_free_gb AS free_now FROM x WHERE disk_free_gb IS NOT NULL ORDER BY ts DESC LIMIT 1),
lo  AS (SELECT min(disk_free_gb) AS free_min, (SELECT ts FROM x WHERE disk_free_gb = (SELECT min(disk_free_gb) FROM x) LIMIT 1) AS free_min_at FROM x),
hi  AS (SELECT max(disk_free_gb) AS free_max FROM x)
SELECT
  round(now.free_now, 1)                    AS free_now_gb,
  round(lo.free_min, 1)                     AS free_min_gb,
  lo.free_min_at,
  round(hi.free_max, 1)                     AS free_max_gb,
  fit.n                                     AS days_fitted,
  round(fit.slope * 7, 1)                   AS change_gb_per_week,
  CASE WHEN fit.slope < -0.05 THEN
    round((now.free_now - (SELECT disk_floor_gb FROM a_params)) / -fit.slope / 7, 1) END AS weeks_to_floor
FROM now, lo, hi, fit;

-- Folder growth between the newest snapshot and one ~4 weeks older (and the previous one).
CREATE TEMP VIEW a_disk_growth AS
WITH latest AS (SELECT max(taken_on) AS d FROM main.disk_snapshots),
prev AS (SELECT max(taken_on) AS d FROM main.disk_snapshots WHERE taken_on < (SELECT d FROM latest)),
month_ago AS (SELECT max(taken_on) AS d FROM main.disk_snapshots
              WHERE taken_on <= date((SELECT d FROM latest), '-21 days')),
windows AS (SELECT 'since_last' AS window_name, (SELECT d FROM prev) AS since
            UNION ALL SELECT 'since_month', (SELECT d FROM month_ago))
SELECT
  w.window_name, w.since, (SELECT d FROM latest) AS until, cur.path,
  round(cur.kb / 1048576.0, 2)                     AS size_gb,
  round((cur.kb - coalesce(old.kb, 0)) / 1048576.0, 2) AS change_gb
FROM windows w
JOIN main.disk_snapshots cur ON cur.taken_on = (SELECT d FROM latest)
LEFT JOIN main.disk_snapshots old ON old.taken_on = w.since AND old.path = cur.path
WHERE w.since IS NOT NULL AND abs(cur.kb - coalesce(old.kb, 0)) >= 262144   -- ≥ 256 MB
ORDER BY w.window_name, change_gb DESC;

-- ── CPU spikes ───────────────────────────────────────────────────────────────
CREATE TEMP VIEW a_spikes AS
SELECT
  ts, round(load_1m, 1) AS load_1m, x.top_cpu_proc AS proc, top_cpu_pct AS proc_cpu_pct,
  CASE
    WHEN gap_min > 15 THEN 'after_wake'
    ELSE k.kind
  END AS cause,
  round(gap_min) AS minutes_since_previous_sample
FROM x LEFT JOIN a_proc_kind k ON k.proc = x.top_cpu_proc
WHERE load_1m >= 3 * (SELECT ncpu FROM a_params)
ORDER BY ts;

-- ── Nights (midnight–6 am) ───────────────────────────────────────────────────
-- The logger only runs while the Mac is awake, so overnight samples = awake overnight.
CREATE TEMP VIEW a_nights AS
WITH n AS (
  SELECT day, count(*) AS samples, top_cpu_proc AS proc FROM x WHERE hour < 6 GROUP BY day, top_cpu_proc
),
ranked AS (
  SELECT day, proc, samples, sum(samples) OVER (PARTITION BY day) AS total,
    row_number() OVER (PARTITION BY day ORDER BY samples DESC) AS rn
  FROM n
)
SELECT d.day,
  coalesce(r.total, 0) * 5            AS awake_minutes,
  r.proc                              AS top_process
FROM (SELECT DISTINCT day FROM x) d
LEFT JOIN ranked r ON r.day = d.day AND r.rn = 1
ORDER BY d.day;

-- Hour-by-day presence grid for the heatmap (last 28 days).
CREATE TEMP VIEW a_hourly AS
SELECT day, hour, count(*) AS samples
FROM x WHERE day > date((SELECT today FROM a_params), '-28 days')
GROUP BY day, hour ORDER BY day, hour;

-- ── Apps ─────────────────────────────────────────────────────────────────────
CREATE TEMP VIEW a_top_procs AS
SELECT * FROM (
  SELECT month, 'cpu' AS metric, top_cpu_proc AS proc, count(*) AS samples,
    row_number() OVER (PARTITION BY month ORDER BY count(*) DESC) AS rank
  FROM x WHERE top_cpu_proc IS NOT NULL GROUP BY month, top_cpu_proc
  UNION ALL
  SELECT month, 'mem', top_mem_proc, count(*),
    row_number() OVER (PARTITION BY month ORDER BY count(*) DESC)
  FROM x WHERE top_mem_proc IS NOT NULL GROUP BY month, top_mem_proc
) WHERE rank <= 5
ORDER BY month, metric, rank;

-- ── Incidents ────────────────────────────────────────────────────────────────
CREATE TEMP VIEW a_incidents AS
SELECT substr(ts, 1, 7) AS month, type, count(*) AS n, max(ts) AS last_at
FROM main.events GROUP BY month, type ORDER BY month, type;

-- ── Data quality ─────────────────────────────────────────────────────────────
CREATE TEMP VIEW a_gaps AS   -- stretches of more than a day with no samples
SELECT datetime(julianday(ts) - gap_min / 1440.0) AS from_ts, ts AS to_ts, round(gap_min / 1440.0, 1) AS days
FROM x WHERE gap_min > 1440 ORDER BY ts;

CREATE TEMP VIEW a_coverage AS
SELECT min(ts) AS first_ts, max(ts) AS last_ts, count(*) AS samples, count(DISTINCT day) AS days_logged,
  round(julianday(max(ts)) - julianday(min(ts))) + 1 AS days_spanned,
  round((julianday('now', 'localtime') - julianday(max(ts))) * 1440) AS minutes_since_last
FROM x;

-- ── Sleep, wakes and blockers (db schema 3) ──────────────────────────────────
-- pmset's raw wake reasons, in plain English.
CREATE TEMP VIEW a_wakes AS
SELECT ts, substr(ts, 1, 10) AS day, CAST(substr(ts, 12, 2) AS INTEGER) AS hour,
  kind, on_battery, charge, secs, reason,
  CASE
    WHEN reason LIKE '%wifibt%'                                   THEN 'Wi-Fi or Bluetooth traffic'
    WHEN reason LIKE '%rtc/Maintenance%'                          THEN 'Scheduled maintenance (Power Nap)'
    WHEN reason LIKE '%rtc/SleepService%'                         THEN 'Background tasks (Sleep Service)'
    WHEN reason LIKE '%UserActivity%' OR reason LIKE '%HID Activity%'
      OR reason LIKE '% lid %' OR reason LIKE '%keyboard%'        THEN 'You (lid, keyboard or trackpad)'
    WHEN reason LIKE '%plug%'                                     THEN 'Charger plugged in'
    WHEN reason LIKE 'Notification%'                              THEN 'A notification'
    WHEN reason LIKE 'Maintenance Sleep%'                         THEN 'Back to sleep after maintenance'
    WHEN reason LIKE 'Sleep Service Back to Sleep%'               THEN 'Back to sleep after a background task'
    WHEN reason LIKE 'Idle Sleep%'                                THEN 'Idle'
    WHEN reason LIKE 'Clamshell Sleep%'                           THEN 'Lid closed'
    WHEN reason LIKE 'Software Sleep%'                            THEN 'Chosen from the menu'
    ELSE coalesce(reason, 'Unknown')
  END AS label
FROM main.wakes;

CREATE TEMP VIEW a_wakes_daily AS
SELECT day,
  sum(kind = 'dark')                                        AS dark_wakes,
  sum(kind = 'dark' AND on_battery = 1)                     AS dark_on_battery,
  round(sum(CASE WHEN kind = 'dark' THEN secs END) / 60.0)  AS dark_minutes,
  sum(kind = 'wake')                                        AS full_wakes
FROM a_wakes
WHERE day > date((SELECT max(ts) FROM main.wakes), '-30 days')
GROUP BY day ORDER BY day;

CREATE TEMP VIEW a_wake_reasons AS   -- last 7 days of dark wakes
SELECT label, count(*) AS n, sum(on_battery = 1) AS on_battery,
  round(avg(secs)) AS avg_secs,
  round(count(*) / 7.0, 1) AS per_day
FROM a_wakes
WHERE kind = 'dark' AND ts > datetime((SELECT max(ts) FROM main.wakes), '-7 days')
GROUP BY label ORDER BY n DESC;

-- A real sleep (idle, lid, menu) up to the next full wake. Maintenance naps in
-- between are part of the session; that's the point: they cost battery.
CREATE TEMP VIEW a_sleep_sessions AS
WITH s AS (
  SELECT ts, charge, on_battery FROM a_wakes
  WHERE kind = 'sleep' AND label IN ('Idle', 'Lid closed', 'Chosen from the menu')
),
e AS (
  SELECT s.ts AS start_ts, s.charge AS charge_start, s.on_battery AS battery_start,
    (SELECT min(w.ts) FROM main.wakes w WHERE w.kind = 'wake' AND w.ts > s.ts) AS end_ts
  FROM s
)
SELECT start_ts, end_ts, charge_start, charge_end, on_battery, hours, dark_wakes FROM (
  SELECT e.start_ts, e.end_ts, e.charge_start, w.charge AS charge_end,
    e.battery_start = 1 AND w.on_battery = 1                                  AS on_battery,
    round((julianday(e.end_ts) - julianday(e.start_ts)) * 24, 2)              AS hours,
    (SELECT count(*) FROM main.wakes d WHERE d.kind = 'dark' AND d.ts > e.start_ts AND d.ts < e.end_ts) AS dark_wakes,
    -- "Idle" then "Lid closed" seconds apart is one sleep, not two
    row_number() OVER (PARTITION BY e.end_ts ORDER BY e.start_ts) AS rn
  FROM e JOIN main.wakes w ON w.ts = e.end_ts AND w.kind = 'wake'
) WHERE rn = 1;

CREATE TEMP TABLE a_sleep_drain AS   -- battery sessions of 2 h or more, last 30 days
SELECT count(*) AS sessions, round(sum(hours), 1) AS hours_asleep,
  sum(charge_start - charge_end) AS pct_lost,
  round(1.0 * sum(charge_start - charge_end) / nullif(sum(hours), 0), 2) AS pct_per_hour,
  round(1.0 * sum(dark_wakes) / nullif(sum(hours), 0), 1) AS dark_wakes_per_hour
FROM a_sleep_sessions
WHERE on_battery AND hours >= 2 AND charge_start IS NOT NULL AND charge_end IS NOT NULL
  AND start_ts > datetime((SELECT max(ts) FROM main.wakes), '-30 days');

CREATE TEMP VIEW a_blockers AS   -- last 30 days of logger samples
SELECT coalesce(for_process, process) AS who, process, type, name,
  count(*)                                              AS samples,
  round(count(*) * 5 / 60.0, 1)                         AS hours,
  round(sum(CAST(substr(ts, 12, 2) AS INTEGER) < 6) * 5 / 60.0, 1) AS overnight_hours,
  max(ts)                                               AS last_seen
FROM main.assertions
WHERE ts > datetime((SELECT latest_ts FROM a_params), '-30 days')
GROUP BY who, type, name
ORDER BY overnight_hours DESC, hours DESC;

CREATE TEMP TABLE a_power_settings AS
WITH v AS (SELECT ' ' || coalesce((SELECT value FROM main.meta WHERE key = 'pmset_battery'), '') || ' ' AS s)
SELECT
  CASE WHEN instr(s, ' powernap=1 ') THEN 1 WHEN instr(s, ' powernap=0 ') THEN 0 END         AS powernap,
  CASE WHEN instr(s, ' tcpkeepalive=1 ') THEN 1 WHEN instr(s, ' tcpkeepalive=0 ') THEN 0 END AS tcpkeepalive,
  CASE WHEN instr(s, ' lowpowermode=1 ') THEN 1 WHEN instr(s, ' lowpowermode=0 ') THEN 0 END AS lowpowermode
FROM v;

-- ── Power draw, battery life, charger, per-app cost (db schema 4) ────────────
CREATE TEMP TABLE a_battery_power AS   -- last 30 days on battery
SELECT count(*)                                          AS samples,
  round(avg(system_mw) / 1000.0, 1)                      AS avg_w,
  round(avg(max_capacity_mah * voltage_mv) / 1e6, 1)     AS capacity_wh,
  round(avg(max_capacity_mah * voltage_mv) / 1e6 / nullif(avg(system_mw) / 1000.0, 0), 1) AS hours_from_full
FROM main.power_samples
WHERE plugged = 0 AND system_mw > 0
  AND ts > datetime((SELECT latest_ts FROM a_params), '-30 days');

-- Months of history from the original samples: battery % lost per hour between
-- consecutive on-battery samples no more than 11 minutes apart.
CREATE TEMP VIEW a_drain_monthly AS
WITH p AS (
  SELECT month, battery_pct, power_source, gap_min,
    lag(battery_pct)  OVER (ORDER BY ts) AS prev_pct,
    lag(power_source) OVER (ORDER BY ts) AS prev_src
  FROM x
)
SELECT month,
  round(sum(prev_pct - battery_pct) / (sum(gap_min) / 60.0), 1)                    AS pct_per_hour,
  round(100.0 / nullif(sum(prev_pct - battery_pct) / (sum(gap_min) / 60.0), 0), 1) AS hours_from_full,
  round(sum(gap_min) / 60.0)                                                       AS hours_on_battery
FROM p
WHERE power_source = 'battery' AND prev_src = 'battery' AND gap_min <= 11
  AND battery_pct IS NOT NULL AND prev_pct IS NOT NULL AND prev_pct >= battery_pct
GROUP BY month HAVING sum(gap_min) >= 300
ORDER BY month;

CREATE TEMP TABLE a_charger AS   -- last 30 days plugged in
WITH c AS (
  SELECT * FROM main.power_samples
  WHERE plugged = 1 AND ts > datetime((SELECT latest_ts FROM a_params), '-30 days')
),
w AS (SELECT adapter_w, count(*) AS n FROM c WHERE adapter_w > 0 GROUP BY adapter_w ORDER BY n DESC LIMIT 1)
SELECT count(*)                                                   AS samples,
  round(count(*) * 5 / 60.0, 1)                                   AS hours_plugged,
  sum(amperage_ma < -100)                                         AS draining_samples,
  round(100.0 * sum(amperage_ma < -100) / nullif(count(*), 0), 1) AS draining_pct,
  (SELECT adapter_w FROM w)                                       AS usual_adapter_w,
  min(CASE WHEN adapter_w > 0 THEN adapter_w END)                 AS smallest_adapter_w,
  round(max(system_mw) / 1000.0)                                  AS peak_need_w
FROM c;

-- On battery: how much more the whole Mac draws while an app is busy (≥ 3% CPU)
-- than at other times. Correlation, not proof: busy apps tend to overlap.
CREATE TEMP VIEW a_app_power AS
WITH b AS (
  SELECT ts, system_mw FROM main.power_samples
  WHERE plugged = 0 AND system_mw > 0 AND ts > datetime((SELECT latest_ts FROM a_params), '-30 days')
),
tot AS (SELECT count(*) AS n, sum(system_mw) AS s FROM b),
per AS (
  SELECT a.app, count(*) AS n_act, sum(b.system_mw) AS s_act
  FROM main.app_samples a JOIN b USING (ts) WHERE a.cpu_pct >= 3 GROUP BY a.app
)
SELECT per.app, per.n_act AS busy_samples,
  round(per.s_act / per.n_act / 1000.0, 1)                     AS busy_w,
  round((tot.s - per.s_act) / (tot.n - per.n_act) / 1000.0, 1) AS other_w,
  round(per.s_act / per.n_act / 1000.0 - (tot.s - per.s_act) / (tot.n - per.n_act) / 1000.0, 1) AS extra_w
FROM per, tot
WHERE per.n_act >= 12 AND tot.n - per.n_act >= 12
ORDER BY extra_w DESC;

-- ── Weekly scan: Chromium copies, agents, dev folders, hidden disk (schema 5) ─
CREATE TEMP TABLE a_scan_dates AS
SELECT (SELECT max(taken_on) FROM main.scan_items) AS latest,
       (SELECT max(taken_on) FROM main.scan_items WHERE taken_on < (SELECT max(taken_on) FROM main.scan_items)) AS previous;

-- Installed apps with their own Chromium, and how often each was running
-- (share of per-app samples in the last 7 days) with its typical memory.
CREATE TEMP VIEW a_chromium AS
WITH win AS (SELECT DISTINCT ts FROM main.app_samples WHERE ts > datetime((SELECT latest_ts FROM a_params), '-7 days')),
n AS (SELECT count(*) AS n FROM win)
SELECT c.name AS app, c.detail AS kind,
  round(100.0 * count(a.ts) / nullif((SELECT n FROM n), 0)) AS running_pct,
  round(avg(a.mem_mb))                                       AS mem_avg_mb
FROM main.scan_items c
LEFT JOIN main.app_samples a ON a.app = c.name AND a.ts IN (SELECT ts FROM win)
WHERE c.kind = 'chromium' AND c.taken_on = (SELECT latest FROM a_scan_dates)
GROUP BY c.name, c.detail
ORDER BY running_pct DESC, c.name;

CREATE TEMP TABLE a_chromium_load AS   -- how many Chromium copies run at once, typically
WITH per AS (
  SELECT a.ts, count(*) AS copies, sum(a.mem_mb) AS mem
  FROM main.app_samples a JOIN main.scan_items c ON c.name = a.app AND c.kind = 'chromium'
    AND c.taken_on = (SELECT latest FROM a_scan_dates)
  WHERE a.ts > datetime((SELECT latest_ts FROM a_params), '-7 days')
  GROUP BY a.ts
)
SELECT round(avg(copies), 1) AS copies_avg, max(copies) AS copies_max, round(avg(mem) / 1024.0, 1) AS mem_avg_gb,
  (SELECT count(*) FROM main.scan_items WHERE kind = 'chromium' AND taken_on = (SELECT latest FROM a_scan_dates)) AS installed,
  (SELECT count(*) FROM main.scan_items WHERE kind = 'chromium' AND detail = 'Electron' AND taken_on = (SELECT latest FROM a_scan_dates)) AS electron
FROM per;

CREATE TEMP VIEW a_agents_new AS
SELECT name, detail FROM main.scan_items
WHERE kind = 'agent' AND taken_on = (SELECT latest FROM a_scan_dates)
  AND (SELECT previous FROM a_scan_dates) IS NOT NULL
  AND name NOT IN (SELECT name FROM main.scan_items WHERE kind = 'agent' AND taken_on = (SELECT previous FROM a_scan_dates))
ORDER BY name;

CREATE TEMP VIEW a_devdirs AS
SELECT name AS path, round(size_kb / 1048576.0, 2) AS size_gb, count AS indexed_files
FROM main.scan_items WHERE kind = 'devdir' AND taken_on = (SELECT latest FROM a_scan_dates)
ORDER BY indexed_files DESC, size_kb DESC;

CREATE TEMP TABLE a_spotlight AS
SELECT
  (SELECT count(*) FROM a_devdirs WHERE indexed_files > 0)                         AS indexed_dirs,
  (SELECT coalesce(sum(indexed_files), 0) FROM a_devdirs)                          AS indexed_files,
  (SELECT count(*) FROM a_devdirs)                                                 AS dev_dirs,
  (SELECT round(coalesce(sum(size_gb), 0), 1) FROM a_devdirs)                      AS dev_gb,
  (SELECT round(100.0 * sum(top_cpu_proc IN ('mds_stores', 'mds', 'mdworker_shared', 'mdworker')) / nullif(count(*), 0), 2)
     FROM x WHERE ts > datetime((SELECT latest_ts FROM a_params), '-30 days'))     AS indexer_top_pct;

CREATE TEMP VIEW a_hidden_disk AS
SELECT name AS item, detail AS path, round(size_kb / 1048576.0, 1) AS size_gb, count,
  name = 'Homebrew downloads' AS nested            -- already inside "Caches (all apps)"
FROM main.scan_items WHERE kind = 'disk' AND taken_on = (SELECT latest FROM a_scan_dates)
ORDER BY size_kb DESC;

-- The hidden-drains checklist: one row per check, with evidence and an optional fix.
CREATE TEMP TABLE a_drains AS
WITH dw AS (
  SELECT count(*) / 7.0 AS per_day, sum(on_battery = 1) / 7.0 AS batt_per_day,
    sum(secs) / 60.0 / 7.0 AS minutes_per_day, count(*) AS n
  FROM a_wakes WHERE kind = 'dark' AND ts > datetime((SELECT max(ts) FROM main.wakes), '-7 days')
),
top_reason AS (SELECT label, n FROM a_wake_reasons LIMIT 1),
blk AS (SELECT * FROM a_blockers WHERE who <> 'powerd' LIMIT 1)
SELECT 1 AS ord, 'dark_wakes' AS id,
  -- Frequent wakes only matter if they cost battery: judge them by measured sleep drain when there is one.
  CASE WHEN (SELECT n FROM dw) = 0 THEN 'unknown'
       WHEN (SELECT batt_per_day FROM dw) > 50 AND coalesce((SELECT pct_per_hour FROM a_sleep_drain), 1) >= 0.5 THEN 'watch'
       ELSE 'good' END AS status,
  'Background wakes while asleep' AS title,
  CASE WHEN (SELECT n FROM dw) = 0 THEN 'No wake history imported yet; it arrives with the next daily import.'
    ELSE printf('About %d a day over the last week, %d%% of them on battery, adding up to %d minutes awake a day. Most common cause: %s.',
      CAST((SELECT per_day FROM dw) AS INTEGER),
      CAST(100.0 * (SELECT batt_per_day FROM dw) / nullif((SELECT per_day FROM dw), 0) AS INTEGER),
      CAST((SELECT minutes_per_day FROM dw) AS INTEGER),
      (SELECT label FROM top_reason)) ||
    CASE WHEN (SELECT pct_per_hour FROM a_sleep_drain) IS NULL THEN ''
         WHEN (SELECT pct_per_hour FROM a_sleep_drain) < 0.5
           THEN printf(' Battery drops only %.1f%% an hour while asleep, so they cost little.', (SELECT pct_per_hour FROM a_sleep_drain))
         ELSE printf(' Battery drops %.1f%% an hour while asleep.', (SELECT pct_per_hour FROM a_sleep_drain)) END END AS evidence,
  CASE WHEN (SELECT batt_per_day FROM dw) > 50 AND coalesce((SELECT pct_per_hour FROM a_sleep_drain), 1) >= 0.5
         AND (SELECT powernap FROM a_power_settings) = 1
    THEN 'sudo pmset -b powernap 0' END AS fix,
  CASE WHEN (SELECT batt_per_day FROM dw) > 50 AND coalesce((SELECT pct_per_hour FROM a_sleep_drain), 1) >= 0.5 THEN
    'Power Nap is on while on battery' ||
    CASE WHEN (SELECT tcpkeepalive FROM a_power_settings) = 1
      THEN '. TCP keepalive is on too, which lets network traffic wake the Mac; turning it off (sudo pmset -b tcpkeepalive 0) cuts more wakes but stops Find My from locating the Mac while it sleeps.'
      ELSE '.' END END AS fix_note
UNION ALL
SELECT 2, 'sleep_blockers',
  CASE WHEN (SELECT count(*) FROM main.assertions) = 0 THEN 'unknown'
       WHEN coalesce((SELECT overnight_hours FROM blk), 0) >= 2 THEN 'watch' ELSE 'good' END,
  'Apps keeping the Mac awake',
  CASE WHEN (SELECT count(*) FROM main.assertions) = 0 THEN 'Sampling started; results appear after a few logger runs.'
       WHEN (SELECT who FROM blk) IS NULL THEN 'No app held the Mac awake in the last 30 days.'
       ELSE (SELECT printf('%s held "%s" for %s h in the last 30 days%s.', who, coalesce(nullif(name, ''), type), hours,
              CASE WHEN overnight_hours > 0 THEN printf(', %s h of it after midnight', overnight_hours) ELSE '' END) FROM blk) END,
  NULL,
  CASE WHEN coalesce((SELECT overnight_hours FROM blk), 0) >= 2
    THEN 'Quitting the app, pausing what it plays, or checking its "prevent sleep" setting releases it.' END
UNION ALL
SELECT 3, 'sleep_drain',
  CASE WHEN coalesce((SELECT sessions FROM a_sleep_drain), 0) = 0 THEN 'unknown'
       WHEN (SELECT pct_per_hour FROM a_sleep_drain) >= 1.0 THEN 'watch' ELSE 'good' END,
  'Battery drain while asleep',
  CASE WHEN coalesce((SELECT sessions FROM a_sleep_drain), 0) = 0 THEN 'Needs a few nights asleep on battery to measure.'
       ELSE (SELECT printf('%.1f%% an hour across %d sleeps on battery (%.0f hours), with about %.0f background wakes an hour.',
              pct_per_hour, sessions, hours_asleep, dark_wakes_per_hour) FROM a_sleep_drain) END,
  NULL,
  CASE WHEN (SELECT pct_per_hour FROM a_sleep_drain) >= 1.0 THEN 'A sleeping Apple Silicon Mac usually loses well under 1% an hour; background wakes are the usual cause.' END
UNION ALL
SELECT 4, 'charger',
  CASE WHEN coalesce((SELECT samples FROM a_charger), 0) < 12 THEN 'unknown'
       WHEN (SELECT draining_pct FROM a_charger) >= 5 THEN 'watch' ELSE 'good' END,
  'Charger keeping up',
  CASE WHEN coalesce((SELECT samples FROM a_charger), 0) < 12 THEN 'Needs an hour or so on the charger to check.'
       ELSE (SELECT printf('%s h on the charger in the last 30 days%s. The battery %s.', hours_plugged,
              CASE WHEN usual_adapter_w IS NOT NULL THEN printf(', mostly a %d W adapter', usual_adapter_w) ELSE '' END,
              CASE WHEN draining_samples = 0 THEN 'never drained while plugged in'
                   ELSE printf('still drained during %.0f%% of that time (the Mac needed up to %d W)', draining_pct, CAST(peak_need_w AS INTEGER)) END)
             FROM a_charger) END,
  NULL,
  CASE WHEN (SELECT draining_pct FROM a_charger) >= 5
    THEN (SELECT printf('Draining while plugged in adds charge cycles. A charger of at least %d W would keep up.', CAST(peak_need_w AS INTEGER) + 5) FROM a_charger) END
UNION ALL
SELECT 5, 'app_power',
  CASE WHEN (SELECT count(*) FROM a_app_power) = 0 THEN 'unknown'
       WHEN (SELECT max(extra_w) FROM a_app_power) >= 3 THEN 'watch' ELSE 'good' END,
  'Apps that cost battery',
  CASE WHEN (SELECT count(*) FROM a_app_power) = 0 THEN 'Needs about a day of per-app samples on battery.'
       ELSE (SELECT printf('When %s is busy, the Mac draws %.1f W more on battery (%.1f W vs %.1f W).', app, extra_w, busy_w, other_w)
             FROM a_app_power LIMIT 1) END,
  NULL,
  CASE WHEN (SELECT max(extra_w) FROM a_app_power) >= 3
    THEN 'This is a correlation across samples, not a measurement of the app alone, but an app that keeps showing up here is worth checking.' END
UNION ALL
SELECT 6, 'chromium',
  CASE WHEN (SELECT latest FROM a_scan_dates) IS NULL THEN 'unknown'
       WHEN coalesce((SELECT copies_avg FROM a_chromium_load), 0) >= 4 THEN 'watch' ELSE 'good' END,
  'Copies of Chromium',
  CASE WHEN (SELECT latest FROM a_scan_dates) IS NULL THEN 'Counted in the weekly scan.'
       ELSE (SELECT printf('%d installed apps each ship their own Chromium (%d of them Electron apps)', installed, electron) ||
              CASE WHEN copies_avg IS NOT NULL THEN printf('. Typically %.1f run at once, using about %.1f GB together.', copies_avg, mem_avg_gb)
                   ELSE '. How many run at once appears after a few hours of per-app samples.' END
             FROM a_chromium_load) END,
  NULL,
  CASE WHEN coalesce((SELECT copies_avg FROM a_chromium_load), 0) >= 4
    THEN 'Each one carries its own browser engine. Using the web version of an app you already have open in a browser tab saves a whole copy.' END
UNION ALL
SELECT 7, 'spotlight',
  CASE WHEN (SELECT latest FROM a_scan_dates) IS NULL THEN 'unknown'
       WHEN (SELECT indexed_files FROM a_spotlight) >= 50000 THEN 'watch' ELSE 'good' END,
  'Spotlight indexing code folders',
  CASE WHEN (SELECT latest FROM a_scan_dates) IS NULL THEN 'Checked in the weekly scan.'
       WHEN (SELECT indexed_dirs FROM a_spotlight) = 0
         THEN (SELECT printf('None of your %d dependency and build folders are indexed.', dev_dirs) FROM a_spotlight)
       ELSE (SELECT printf('%d of your %d dependency and build folders are indexed: %s files, the most in %s (%s). Spotlight''s indexer was the busiest process in %.1f%% of samples this month.',
              s.indexed_dirs, s.dev_dirs, printf('%,d', s.indexed_files), d.path, printf('%,d', d.indexed_files), coalesce(s.indexer_top_pct, 0))
             FROM a_spotlight s, (SELECT * FROM a_devdirs LIMIT 1) d) END,
  NULL,
  CASE WHEN (SELECT indexed_files FROM a_spotlight) >= 50000
    THEN 'Every install or build re-indexes these files. Add the folders (or the folder that holds your projects) under System Settings > Spotlight > Search Privacy.' END
UNION ALL
SELECT 8, 'agents',
  CASE WHEN (SELECT latest FROM a_scan_dates) IS NULL THEN 'unknown'
       WHEN (SELECT count(*) FROM a_agents_new) > 0 THEN 'watch' ELSE 'good' END,
  'New background items',
  CASE WHEN (SELECT latest FROM a_scan_dates) IS NULL THEN 'Checked in the weekly scan.'
       WHEN (SELECT previous FROM a_scan_dates) IS NULL
         THEN printf('%d launch agents and daemons are installed. Anything new will be flagged from next week''s scan.',
                (SELECT count(*) FROM main.scan_items WHERE kind = 'agent' AND taken_on = (SELECT latest FROM a_scan_dates)))
       WHEN (SELECT count(*) FROM a_agents_new) = 0 THEN 'Nothing new since last week.'
       ELSE 'New since last week: ' || (SELECT group_concat(name, ', ') FROM a_agents_new) || '.' END,
  NULL,
  CASE WHEN (SELECT count(*) FROM a_agents_new) > 0
    THEN 'Usually added by an app you installed. If you don''t recognise one, check System Settings > General > Login Items & Extensions.' END
UNION ALL
SELECT 9, 'hidden_disk',
  CASE WHEN (SELECT latest FROM a_scan_dates) IS NULL THEN 'unknown'
       WHEN (SELECT sum(size_gb) FROM a_hidden_disk WHERE NOT nested) >= 20 THEN 'watch' ELSE 'good' END,
  'Space taken by caches',
  CASE WHEN (SELECT latest FROM a_scan_dates) IS NULL THEN 'Measured in the weekly scan.'
       ELSE printf('About %.0f GB in caches and system files: ', (SELECT sum(size_gb) FROM a_hidden_disk WHERE NOT nested)) ||
            (SELECT group_concat(printf('%s %.1f GB', lower(substr(item, 1, 1)) || substr(item, 2), size_gb), ', ')
               FROM (SELECT * FROM a_hidden_disk WHERE NOT nested AND size_gb >= 1 ORDER BY size_gb DESC LIMIT 3)) ||
            printf('. Dependency and build folders hold another %.0f GB.', (SELECT dev_gb FROM a_spotlight)) END,
  CASE WHEN (SELECT size_gb FROM a_hidden_disk WHERE item = 'npm cache') >= 2 THEN 'npm cache clean --force' END,
  CASE WHEN (SELECT sum(size_gb) FROM a_hidden_disk WHERE NOT nested) >= 20
    THEN 'Caches rebuild on their own, so clearing them is safe; the next installs are just slower.' END
ORDER BY ord;

-- ── Status chips + verdict ───────────────────────────────────────────────────
CREATE TEMP TABLE a_recent AS   -- last 30 days, for "how is it doing now"
SELECT
  round(avg(load_1m), 2)                                                       AS load_avg,
  round(100.0 * sum(load_1m >= (SELECT ncpu FROM a_params)) / count(*), 1)     AS overloaded_pct,
  round(100.0 * sum(thermal_level > 0) / nullif(count(thermal_level), 0), 2)   AS throttled_pct,
  (SELECT swap_p95_mb FROM a_monthly ORDER BY month DESC LIMIT 1)              AS swap_p95_mb,
  round(100.0 * sum(mem_pressure_level > 1) / nullif(count(mem_pressure_level), 0), 1) AS pressure_warn_pct,
  (SELECT count(*) FROM a_nights WHERE day > date((SELECT today FROM a_params), '-7 days') AND awake_minutes >= 30) AS awake_nights_7d,
  (SELECT count(*) FROM a_spikes WHERE ts >= datetime((SELECT latest_ts FROM a_params), '-30 days') AND cause = 'app') AS app_spikes_30d,
  (SELECT round(sum(on_battery = 1) / 7.0) FROM a_wakes WHERE kind = 'dark' AND ts > datetime((SELECT max(ts) FROM main.wakes), '-7 days')) AS dark_wakes_batt_per_day,
  (SELECT pct_per_hour FROM a_sleep_drain) AS sleep_drain_pct_per_hour
FROM x WHERE ts >= datetime((SELECT latest_ts FROM a_params), '-30 days');

-- Every area always gets a row; 'unknown' when there isn't enough data to judge.
-- Battery wear needs ≥ 6 weekly medians: fewer and the fit is mostly jitter.
CREATE TEMP TABLE a_status AS
SELECT 'battery' AS area,
  CASE WHEN coalesce(w.weeks_fitted, 0) < 6 OR w.wear_vs_spec IS NULL THEN 'unknown'
       WHEN w.wear_vs_spec > 3 OR w.health_now < 80 THEN 'bad'
       WHEN w.wear_vs_spec > 1.5 THEN 'watch' ELSE 'good' END AS status,
  CASE WHEN coalesce(w.weeks_fitted, 0) < 6 OR w.wear_vs_spec IS NULL
         THEN 'Needs about 6 weeks of history to judge wear'
       WHEN w.wear_vs_spec <= 1.5 THEN printf('%.1f%% health, ageing normally', w.health_now)
       ELSE printf('%.1f%% health, wearing %.1f× faster than normal', w.health_now, w.wear_vs_spec) END AS label
FROM (SELECT 1) LEFT JOIN a_battery_wear w
UNION ALL
SELECT 'storage',
  CASE WHEN d.free_now_gb IS NULL THEN 'unknown'
       WHEN d.free_now_gb < 20 OR d.weeks_to_floor < 8 THEN 'bad'
       WHEN d.free_now_gb < 50 OR d.weeks_to_floor < 26 THEN 'watch' ELSE 'good' END,
  CASE WHEN d.free_now_gb IS NULL THEN 'No disk readings yet' ELSE
    printf('%.0f GB free', d.free_now_gb) ||
    CASE WHEN d.weeks_to_floor IS NOT NULL THEN printf(', full in about %d weeks at this rate', CAST(d.weeks_to_floor AS INTEGER))
         WHEN d.change_gb_per_week > 0.5 THEN printf(', freeing up about %.0f GB a week', d.change_gb_per_week)
         ELSE ', holding steady' END END
FROM (SELECT 1) LEFT JOIN a_disk_forecast d
UNION ALL
SELECT 'memory',
  CASE WHEN swap_p95_mb IS NULL THEN 'unknown' WHEN swap_p95_mb > 8192 THEN 'bad'
       WHEN swap_p95_mb > 4096 OR pressure_warn_pct > 20 THEN 'watch' ELSE 'good' END,
  CASE WHEN swap_p95_mb IS NULL THEN 'No memory readings yet'
       ELSE printf('Swap usually under %.1f GB', swap_p95_mb / 1024.0) END
FROM a_recent
UNION ALL
SELECT 'cpu',
  CASE WHEN load_avg IS NULL THEN 'unknown' WHEN throttled_pct > 5 OR overloaded_pct > 10 THEN 'bad'
       WHEN throttled_pct > 0 OR overloaded_pct > 3 THEN 'watch' ELSE 'good' END,
  CASE WHEN load_avg IS NULL THEN 'No CPU readings yet'
       WHEN throttled_pct > 0 THEN printf('Throttled %.1f%% of the time', throttled_pct)
       WHEN overloaded_pct > 3 THEN printf('Busy: load above the %d cores %.0f%% of the time (average %.1f)', CAST((SELECT ncpu FROM a_params) AS INTEGER), overloaded_pct, load_avg)
       ELSE printf('Calm (average load %.1f on %d cores), never throttled', load_avg, CAST((SELECT ncpu FROM a_params) AS INTEGER)) END
FROM a_recent
UNION ALL
SELECT 'sleep',
  CASE WHEN load_avg IS NULL THEN 'unknown'
       WHEN awake_nights_7d >= 4 THEN 'watch'
       WHEN coalesce(dark_wakes_batt_per_day, 0) > 50 AND coalesce(sleep_drain_pct_per_hour, 1) >= 0.5 THEN 'watch'
       ELSE 'good' END,
  CASE WHEN load_avg IS NULL THEN 'No nights logged yet'
       WHEN sleep_drain_pct_per_hour IS NOT NULL
         THEN printf('Loses %.1f%% an hour asleep; awake past midnight %d of the last 7 nights', sleep_drain_pct_per_hour, awake_nights_7d)
       WHEN coalesce(dark_wakes_batt_per_day, 0) > 50
         THEN printf('About %d background wakes a day on battery', CAST(dark_wakes_batt_per_day AS INTEGER))
       ELSE printf('Awake past midnight on %d of the last 7 nights', awake_nights_7d) END
FROM a_recent;

CREATE TEMP VIEW a_verdict AS
WITH s AS (SELECT
  sum(status = 'bad') AS bad, sum(status = 'watch') AS watch,
  max(CASE WHEN area = 'battery' THEN status END) AS battery_status,
  max(CASE WHEN area = 'storage' THEN status END) AS storage_status,
  max(CASE WHEN area = 'storage' THEN label END)  AS storage,
  max(CASE WHEN area IN ('memory', 'cpu') AND status IN ('bad', 'watch') THEN label END) AS strained,
  (SELECT samples FROM a_coverage)                AS samples
  FROM a_status)
SELECT
  CASE WHEN samples < 288 THEN   -- under a day of 5-minute samples
    printf('Collecting data: %.0f hours logged so far. The first verdict appears after about a day of use.', samples * 5 / 60.0)
  ELSE
    CASE WHEN bad = 0 AND watch = 0 THEN 'Healthy.'
         WHEN bad = 0 THEN 'Healthy, with ' || watch || CASE watch WHEN 1 THEN ' thing' ELSE ' things' END || ' to watch.'
         ELSE 'Mostly healthy, but ' || bad || CASE bad WHEN 1 THEN ' area needs' ELSE ' areas need' END || ' attention.' END
    || ' ' ||
    CASE WHEN battery_status IN ('bad', 'watch')
           THEN (SELECT printf('Battery is at %.1f%% and wearing %.1f× faster than normal, at %.1f cycles a week.',
                               health_now, wear_vs_spec, cycles_per_week) FROM a_battery_wear)
         WHEN battery_status = 'good' THEN 'Battery is ageing normally.'
         ELSE 'Battery wear can be judged after about 6 weeks of history.' END
    || ' ' ||
    CASE WHEN storage_status IN ('bad', 'watch') THEN 'Storage: ' || storage || '.'
         WHEN strained IS NOT NULL THEN strained || '.'
         ELSE 'CPU and memory are comfortable.' END
  END AS verdict
FROM s;

-- ── Apps (per-app roll-up from app_samples, db schema 2) ─────────────────────
-- CPU time: each sample's cpu_pct covers the ~5 minutes before it, so
-- sum(cpu_pct) / 100 / 12 = CPU-hours (one core fully busy for an hour = 1).
-- Only apps in a sample's top 5 are stored, so small apps are slightly undercounted.
CREATE TEMP VIEW a_apps_monthly AS
WITH m AS (
  SELECT substr(ts, 1, 7) AS month, app,
    sum(cpu_pct) / 100.0 / 12            AS cpu_hours,
    avg(mem_mb)                          AS mem_avg_mb,
    max(mem_mb)                          AS mem_peak_mb,
    sum(energy)                          AS energy,
    avg(wakeups_per_s)                   AS wakeups_avg,
    count(*)                             AS samples
  FROM main.app_samples GROUP BY month, app
),
tot AS (SELECT month, sum(energy) AS energy_total FROM m GROUP BY month)
SELECT m.month, m.app,
  round(m.cpu_hours, 2)                                       AS cpu_hours,
  round(m.mem_avg_mb)                                         AS mem_avg_mb,
  m.mem_peak_mb,
  round(100.0 * m.energy / nullif(tot.energy_total, 0), 1)    AS energy_share_pct,
  round(m.wakeups_avg, 1)                                     AS wakeups_per_s,
  m.samples,
  row_number() OVER (PARTITION BY m.month ORDER BY m.cpu_hours DESC) AS cpu_rank
FROM m JOIN tot USING (month)
ORDER BY m.month, cpu_rank;

CREATE TEMP VIEW a_apps_coverage AS
SELECT min(ts) AS first_ts, max(ts) AS last_ts, count(DISTINCT ts) AS samples FROM main.app_samples;

-- ── The weekly report: this week vs last week (Phase 5) ──────────────────────
-- "This week" is the 7 days up to the latest sample, "last week" the 7 before.
-- A previous week with under a day of samples is left out rather than compared.
CREATE TEMP TABLE a_wk AS
SELECT CASE WHEN ts > datetime((SELECT latest_ts FROM a_params), '-7 days') THEN 'cur' ELSE 'prev' END AS wk, *
FROM x WHERE ts > datetime((SELECT latest_ts FROM a_params), '-14 days');

CREATE TEMP TABLE a_week_stats AS
SELECT wk, count(*) AS n,
  round(count(*) * 5 / 60.0, 1)                                                    AS hours_awake,
  round(avg(load_1m), 1)                                                           AS load_avg,
  round(avg(swap_used_mb) / 1024.0, 1)                                             AS swap_avg_gb,
  round(100.0 * sum(mem_pressure_level > 1) / nullif(count(mem_pressure_level), 0), 1) AS pressure_warn_pct,
  round(100.0 * sum(power_source = 'battery') / nullif(count(power_source), 0))    AS on_battery_pct,
  max(battery_cycle_count) - min(battery_cycle_count)                              AS cycles_added,
  round(min(disk_free_gb))                                                         AS disk_low_gb
FROM a_wk GROUP BY wk;

CREATE TEMP TABLE a_week_drain AS
WITH p AS (
  SELECT ts, battery_pct, power_source, gap_min,
    lag(battery_pct) OVER (ORDER BY ts) AS pp, lag(power_source) OVER (ORDER BY ts) AS ps
  FROM x
)
SELECT CASE WHEN ts > datetime((SELECT latest_ts FROM a_params), '-7 days') THEN 'cur' ELSE 'prev' END AS wk,
  round(sum(pp - battery_pct) / (sum(gap_min) / 60.0), 1) AS pct_per_hour
FROM p
WHERE ts > datetime((SELECT latest_ts FROM a_params), '-14 days')
  AND power_source = 'battery' AND ps = 'battery' AND gap_min <= 11
  AND battery_pct IS NOT NULL AND pp IS NOT NULL AND pp >= battery_pct
GROUP BY wk HAVING sum(gap_min) >= 120;

CREATE TEMP TABLE a_week_wakes AS   -- the power log only goes back about a week, so last week is often missing
SELECT CASE WHEN ts > datetime((SELECT max(ts) FROM main.wakes), '-7 days') THEN 'cur' ELSE 'prev' END AS wk,
  round(count(*) / 7.0) AS per_day,
  (SELECT min(ts) FROM main.wakes) <= datetime((SELECT max(ts) FROM main.wakes), '-13 days') AS covered
FROM main.wakes
WHERE kind = 'dark' AND ts > datetime((SELECT max(ts) FROM main.wakes), '-14 days')
GROUP BY wk;

CREATE TEMP TABLE a_week_counts AS
SELECT CASE WHEN ts > datetime((SELECT latest_ts FROM a_params), '-7 days') THEN 'cur' ELSE 'prev' END AS wk,
  sum(type = 'leak') AS leaks, sum(type <> 'leak') AS alerts
FROM main.events WHERE ts > datetime((SELECT latest_ts FROM a_params), '-14 days') GROUP BY wk;

-- lower_better: 1 lower is better, 0 higher is better, NULL just informational.
CREATE TEMP VIEW a_week_metrics AS
WITH c AS (SELECT * FROM a_week_stats WHERE wk = 'cur'),
     p AS (SELECT * FROM a_week_stats WHERE wk = 'prev' AND n >= 288)
SELECT 1 AS ord, 'Hours awake' AS label, (SELECT hours_awake FROM c) AS cur, (SELECT hours_awake FROM p) AS prev, '%d h' AS fmt, NULL AS lower_better
UNION ALL SELECT 2, 'Average CPU load', (SELECT load_avg FROM c), (SELECT load_avg FROM p), '%.1f', 1
UNION ALL SELECT 3, 'Swap in use, average', (SELECT swap_avg_gb FROM c), (SELECT swap_avg_gb FROM p), '%.1f GB', 1
UNION ALL SELECT 4, 'Memory pressure warnings', (SELECT pressure_warn_pct FROM c), (SELECT pressure_warn_pct FROM p), '%.1f%%', 1
UNION ALL SELECT 5, 'Time on battery', (SELECT on_battery_pct FROM c), (SELECT on_battery_pct FROM p), '%d%%', NULL
UNION ALL SELECT 6, 'Battery used per hour', (SELECT pct_per_hour FROM a_week_drain WHERE wk = 'cur'),
  (SELECT pct_per_hour FROM a_week_drain WHERE wk = 'prev' AND EXISTS (SELECT 1 FROM p)), '%.1f%%', 1
UNION ALL SELECT 7, 'Charge cycles added', (SELECT cycles_added FROM c), (SELECT cycles_added FROM p), '%d', 1
UNION ALL SELECT 8, 'Lowest free disk', (SELECT disk_low_gb FROM c), (SELECT disk_low_gb FROM p), '%d GB', 0
UNION ALL SELECT 9, 'Background wakes a day', (SELECT per_day FROM a_week_wakes WHERE wk = 'cur'), (SELECT per_day FROM a_week_wakes WHERE wk = 'prev' AND covered), '%d', 1
UNION ALL SELECT 10, 'Runaway memory flagged', (SELECT coalesce(leaks, 0) FROM a_week_counts WHERE wk = 'cur'),
  (SELECT leaks FROM a_week_counts WHERE wk = 'prev' AND EXISTS (SELECT 1 FROM p)), '%d', 1
UNION ALL SELECT 11, 'Alerts logged', (SELECT coalesce(alerts, 0) FROM a_week_counts WHERE wk = 'cur'),
  (SELECT alerts FROM a_week_counts WHERE wk = 'prev' AND EXISTS (SELECT 1 FROM p)), '%d', 1;

-- What to do about it: battery habits, anything the checklist flagged, and
-- storage, memory or CPU if they are not in good shape.
CREATE TEMP VIEW a_actions AS
SELECT 10 AS ord, 'Battery: charge shallower' AS title,
  printf('It dropped below 20%% on %d of the last 30 days. Plugging in around 30%% is easier on the cells.', days_below_20) AS detail,
  NULL AS fix
FROM a_battery_habits
WHERE window_name = 'last_30_days' AND days_below_20 >= 4 AND (SELECT status FROM a_status WHERE area = 'battery') IN ('watch', 'bad')
UNION ALL
SELECT 11, 'Battery: less time at 100%',
  printf('It sat full on the charger for about %d hours in the last 30 days. Optimized Battery Charging (System Settings > Battery > Battery Health) or an 80%% limit helps on desk days.', CAST(hours_full_on_ac AS INTEGER)),
  NULL
FROM a_battery_habits
WHERE window_name = 'last_30_days' AND hours_full_on_ac >= 60 AND (SELECT status FROM a_status WHERE area = 'battery') IN ('watch', 'bad')
UNION ALL
SELECT 12, 'Battery', label || '. Charging habits look gentle; heat is the other usual cause of fast wear.', NULL
FROM a_status
WHERE area = 'battery' AND status IN ('watch', 'bad')
  AND NOT EXISTS (SELECT 1 FROM a_battery_habits WHERE window_name = 'last_30_days' AND (days_below_20 >= 4 OR hours_full_on_ac >= 60))
UNION ALL
SELECT 20 + ord, title, evidence || coalesce(' ' || fix_note, ''), fix FROM a_drains WHERE status IN ('watch', 'bad')
UNION ALL
SELECT 40, upper(substr(area, 1, 1)) || substr(area, 2), label, NULL
FROM a_status WHERE area IN ('storage', 'memory', 'cpu') AND status IN ('watch', 'bad')
ORDER BY ord;

CREATE TEMP VIEW a_week_news AS
SELECT 1 AS ord, ts AS at, 'Runaway memory' AS kind, detail AS text
FROM main.events WHERE type = 'leak' AND ts > datetime((SELECT latest_ts FROM a_params), '-7 days')
UNION ALL
SELECT 2, ts, 'App spike', printf('load %d, %s', CAST(load_1m AS INTEGER), proc)
FROM a_spikes WHERE cause = 'app' AND ts > datetime((SELECT latest_ts FROM a_params), '-7 days')
UNION ALL
SELECT 3, '', 'New background item', name || ' (' || detail || ')' FROM a_agents_new
UNION ALL
SELECT 4, to_ts, 'Logging gap', printf('%.1f days with no samples', days)
FROM a_gaps WHERE to_ts > datetime((SELECT latest_ts FROM a_params), '-7 days')
UNION ALL
SELECT 5, '', 'Folder growth', printf('%s %+.1f GB since the last snapshot', path, change_gb)
FROM a_disk_growth
WHERE window_name = 'since_last' AND abs(change_gb) >= 1 AND until >= date((SELECT latest_ts FROM a_params), '-7 days')
ORDER BY ord, at;

CREATE TEMP VIEW a_week_alerts AS
SELECT CASE type WHEN 'load_high' THEN 'high CPU load' WHEN 'heavy_tabs' THEN 'heavy browser tabs'
  WHEN 'mem_hog' THEN 'an app using over 3 GB' WHEN 'mem_low' THEN 'low free memory'
  WHEN 'thermal' THEN 'thermal throttling' WHEN 'battery_low' THEN 'low battery' ELSE type END AS label,
  count(*) AS n
FROM main.events
WHERE type <> 'leak' AND ts > datetime((SELECT latest_ts FROM a_params), '-7 days')
GROUP BY type ORDER BY n DESC;
