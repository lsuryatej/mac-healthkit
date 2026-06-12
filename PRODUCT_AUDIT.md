# mac-healthkit — Product Audit

*Audit date: 2026-06-11 · Telemetry analyzed: 12,655 samples, 2026-04-01 → 2026-06-11 (71.6 days) · Machine: Apple M5, 16 GB RAM*

---

## 1. Current Architecture Summary

The system has two halves: an **interactive layer** you invoke, and a **passive layer** launchd runs for you.

```
You type `mhk`
  └─▶ mac_menu.sh ── detects context (power source, display count, fresh wake)
        ├─▶ mac_check.sh ─────── on-demand diagnostic, 3 personas, ~10 sections
        ├─▶ mac_weekly_report.sh ── trend report read from health.csv
        ├─▶ mac_disk_diff.sh ──── ~/Library snapshot + diff vs last snapshot
        └─▶ quick-fixes menu ──── confirmed one-shot commands (purge, killall…)

launchd (always on)
  ├─▶ mac_logger.sh  every 5 min ─▶ ~/.mac-healthkit/logs/health.csv (17 cols)
  └─▶ mac_watch.sh   every 10 min ─▶ macOS notifications on 6 thresholds
                                      (debounced 30 min via watch_state.txt)
```

**What is collected, where, how often:**

| Source | Frequency | Storage | Consumed by |
|---|---|---|---|
| Load (1/5/15m), mem free %, swap MB, swapouts, compressed pages, top CPU proc, top mem proc, GPU %, thermal level, battery %, battery health | every 5 min | `health.csv` (rotates at 50 MB) | weekly report |
| Threshold breaches (load > 6, free < 15%, thermal > 20, battery < 10%, proc > 3 GB, tab > 800 MB) | every 10 min | `watch_state.txt` (debounce only — breaches are **not** persisted) | notifications |
| `du -sh ~/Library/*` | manual only | `snapshots/disk_YYYY-MM-DD.txt` | disk diff |
| Live snapshot (everything in the check) | manual only | nowhere | your eyes |

**User problems each feature solves:** `mac_check` answers "why is my Mac slow *right now*"; the logger + weekly report answer "has it been slow *lately*"; the watcher answers "tell me before it gets bad"; disk diff answers "what's eating my disk"; personas make all of it readable to non-engineers; the menu removes the need to remember any of it.

The architecture is genuinely good: collect-then-render separation in `mac_check.sh`, a single CSV as the system of record, zero dependencies, and the persona layer is a real differentiator. The weaknesses are all in the **data pipeline**, not the design — see §3.

---

## 2. Existing Metrics Review

| Metric | Useful? | Actionable? | Frequency | Verdict & enrichment |
|---|---|---|---|---|
| `load_1m/5m/15m` | Yes | Partly | 5 min ✓ | Load alone can't distinguish CPU burn from runnable-thread storms (see the 162.47 spike, §3). Enrich with `pcpu` of top 3 procs so spikes are explainable after the fact. |
| `mem_free_pct` | **Weak** | No | 5 min | In 12,650 samples it dropped below 30% exactly **once** — while swap simultaneously hit 40 GB. macOS keeps "free %" high by design; it is the wrong pressure signal. Log `sysctl kern.memorystatus_vm_pressure_level` (1/2/4 = normal/warn/critical) instead — same cost, actually meaningful. |
| `swap_used_mb` | **The best column in the file** | Yes | 5 min ✓ | This is the real memory-pressure story on this machine. Derived metrics available today: daily avg, swap-growth rate, "swap episodes" (contiguous runs > 2 GB). None are surfaced — the weekly report's swap section *never renders* (§3 bug #1). |
| `swap_out_total` | Marginal | No | 5 min | Cumulative since boot, so only the delta matters; nothing computes the delta. Either derive swapouts/hour in the report or drop it. |
| `compressed_pages` | Yes | Indirectly | 5 min ✓ | Good chronic-pressure signal (declined 5.5 → 3.6 GB avg over 3 months — a real trend!). Never rendered anywhere. Convert to GB at log time; raw page counts are unreadable. |
| `top_cpu_proc/pct` | Yes | Yes | 5 min ✓ | Single best column for the weekly report. Enrichment: log top **3**, not top 1 — one column hides everything below rank 1 (boringNotch was invisible-in-aggregate at 9% CPU yet ranked #2 overall). |
| `top_mem_proc/mb` | Yes | Yes | 5 min ✓ | Same: top 3. Also normalize names at log time (`com.apple.WebKit.WebContent` → "Safari Tab") so the CSV matches what reports display. |
| `gpu_util_pct` | — | — | — | **100% of rows are garbage** (`memory"=22085632}`): the logger still uses the broken `awk $NF` extraction that `mac_check.sh` already fixed with `grep -oE`. GPU has never been logged successfully. |
| `thermal_level` | Yes | Yes | 5 min ✓ | 12,651/12,651 samples = 0. Honest data (M5, mostly docked), and "your Mac has never throttled" is a *positive insight worth saying* — today the report renders nothing when all is well. |
| `battery_pct` | Yes | Yes | 5 min ✓ | Clean. Rich derived metrics nobody computes: % of time at 100%, time-below-20%, charge-cycle rhythm. See §4 — this column already contains a charging-habits report. |
| `battery_health_pct` | — | — | — | **Every row says 1.6%** — unit mismatch (`MaxCapacity` is normalized 0–100 on Apple Silicon, `DesignCapacity` is mAh). `mac_check.sh` has the guard; the logger doesn't. The single most valuable long-term metric (battery wear) has 71 days of garbage. Use `AppleRawMaxCapacity`/`NominalChargeCapacity` vs `DesignCapacity`, plus `CycleCount`. |
| `cpu_power_mw` | — | — | — | Hardcoded `N/A` (needs sudo). A dead column in every row. Drop it, or fill it with something free: `thermal_pressure` from `sysctl machdep.xcpm` or charge state. |
| Disk snapshots | Yes | Yes | **manual** | Exactly 2 snapshots exist (Apr 1 + Apr 2), none since. The data proves the lesson: a manual feature does not get run. Automate it (one snapshot/week costs one `du` — the logger can trigger it). |
| Watcher breaches | Yes | Yes | 10 min | Breaches fire notifications then evaporate. Append them to an `events.csv` and the weekly report gains an "incidents this week" section for free. |

**Derived metrics available with zero new collection:** per-app "report cards" (how often each app is top CPU/mem, average cost when it is), hour-of-day load baseline (your Mac's normal at 10am vs now), sleep-schedule reconstruction from sampling gaps, swap-episode detection, charging-habit histogram, week-over-week deltas. All of §4 below was produced from the existing CSV — the weekly report could be producing it too.

---

## 3. Historical Data Analysis & Health Report

### 3a. The telemetry pipeline has been silently degraded the whole time

This is the most important finding of the audit.

1. **The CSV header is v1 (12 columns) but 12,650 of 12,653 rows are v2 (17 fields).** The logger only writes a header when the file doesn't exist, and the file predates the v2 logger. The weekly report detects schema from the header → `HAS_NEW_COLS=false` → **the Swap, GPU, Thermal, and Battery Health sections have never rendered once**. Its hint ("run logger to upgrade") can never fix it.
2. **`gpu_util_pct` is corrupt in every row** (broken awk extraction, fixed in `mac_check.sh` but never back-ported to the logger).
3. **`battery_health_pct` reads 1.6% in every row** (unit mismatch, same story — fixed in the check, not the logger).
4. **`cpu_power_mw` is `N/A` in every row** by design.
5. Row 3 contains `"COMMAND",%CPU` — the ps-header bug, since fixed; a tiny fossil confirming the file has lived through logger versions with no migration step.

Net: **5 of 17 columns are dead or garbage, and 4 of the report's 8 sections are unreachable.** Nothing ever alerted on this because nothing watches the watchers — the strongest argument for an `mhk doctor` command (§5).

### 3b. What the healthy columns say about this Mac

**Memory is the machine's only real constraint — and the bottleneck is Brave.**
16 GB RAM, chronic swap of 1–3 GB, and a major episode on **May 20–21** when daily-average swap hit 9.8 GB then **23.9 GB, peaking at ~40 GB — 2.5× physical RAM**. During the episode Brave was top-CPU and top-mem simultaneously for hours. Brave is top-CPU in 30% of all samples and top-mem in 34%; Safari and WebKit tabs fill most of the rest (peak single readings: WebContent 3.0 GB on Apr 18, Safari repeatedly ~2.4–2.6 GB on Apr 25). Meanwhile `mem_free_pct` stayed at 33–54% through the entire 40 GB swap event — proof that the free-% column masks exactly the problem the tool exists to catch.

**Seven anomalous load spikes (68–162) that were *not* CPU burn.**
2026-05-05 06:57 (load 138), 05-08 12:09 (126), 05-12 22:25 (128), 05-13 21:40 (162, top proc Safari at just 112%), 05-26 10:05 (145), 06-06 16:27 (69, `diskimagesiod`). In every case the top process used ~1 core while load was 100+. That signature is hundreds of runnable threads — wake-from-sleep thundering herds or I/O stalls, not a hot CPU. All were single-sample transients. Hypothesis worth testing with a future "spike re-sample" feature: take a confirmation sample 60s after any load > 20 to separate real events from wake storms.

**Thermal: spotless.** Zero non-zero thermal readings in 12,651 samples. The M5 has never throttled.

**Charging habits: this is a desk Mac.** 65% of all samples are at 100% charge; monthly average charge climbed 83% → 88% → 94.5% (Apr → Jun); under 1% of samples below 10%. The machine lives plugged in. Whether that's wearing the battery is **unanswerable from current data** (health column is garbage) — the most regrettable data loss of the 71 days.

**Usage rhythm: awake ~61% of the time, ~7.9 h/day of sleep, but irregular.** 177 gaps > 1 h totalling 564 h; longest 14.1 h (May 2 — the Apr 27–May 2 stretch shows near-zero samples, machine mostly off/asleep that week). Samples appear in every hour bucket including 3–5 am on most days: the Mac is frequently awake overnight. Worth a power-assertion audit ("what kept it awake").

**A story the tool never told you: boringNotch.** It was top-CPU in 21% of April samples (avg ~10%, peak 18%) — the #2 CPU consumer on the machine, a pure background drain. After 2026-05-26 09:11 it never appeared as top-CPU again, and a live check confirms it is *still installed and running* — now at 0.0% CPU. Something (most likely an app update) fixed an idle-spin bug that had cost roughly 8–10 core-hours/month for two months. The data caught both the drain and the fix perfectly; no report ever surfaced either. It also exposes a sampling blindspot: logging only the #1 process means an app dropping from 9% to 2% becomes invisible — log top-3. *This exact insight — "app X consumed N hours of CPU this month, and stopped after its last update" — should be the weekly report's headline feature.*

**Spotlight is a quiet hotspot.** `corespotlightd` is top-mem in 27% of samples (#2 overall), `spotlightknowledged` recurs in top-CPU, and the last disk snapshot shows **~/Library/Metadata at 16 GB** (second only to Application Support at 29 GB). Cross-referencing the process log with the disk snapshot — something no current feature does — flags Spotlight from two directions at once.

**The watcher works and skews tab-heavy.** `watch_state.txt` shows 7 of 8 recent debounce entries are `webkit_*` (heavy-tab alerts), 6 of them on June 10–11 alone. Because the debounce key embeds the PID, every respawned tab process re-alerts — likely noisy. One `load_high` alert (June 10) corroborates the spike pattern.

### 3c. Data that should be collected to answer open questions

| Open question | Missing data |
|---|---|
| Is the battery wearing? How fast? | Real health (`AppleRawMaxCapacity`/`NominalChargeCapacity` ÷ `DesignCapacity`) + `CycleCount`, once daily is enough |
| Is the disk filling up? | **Disk free space is not logged at all** — the cheapest, most universally useful metric in the gap list (`df -k /` is microseconds) |
| What kept the Mac awake at 3am? | Power assertions (`pmset -g assertions`) sampled by the logger, or `pmset -g log` parsing |
| Were the load spikes wake storms? | Power source + seconds-since-wake per sample; a 60s confirmation re-sample on spikes |
| What's behind rank 1? | Top-3 CPU/mem processes instead of top-1 |
| On battery vs plugged in? | Charge state / power source per row (one column, trivially available, contextualizes everything) |
| Apps crashing silently? | Crash report census from `~/Library/Logs/DiagnosticReports` (already on disk — just count it) |

---

## 4. Observations About This Mac (summary card)

- **Apple M5, 16 GB** — RAM-limited, never thermally limited.
- **Browser-bound workload**: Brave + Safari/WebKit dominate both CPU and memory across all 71 days. Heavy-tab notifications are the most frequent alert.
- **One real incident**: May 20–21 swap blowout to ~40 GB (Brave). Recovered without intervention by May 27.
- **Memory trending healthier**: compressed memory down 35% since April; swap mostly < 2 GB since end of May (creeping up again June 10–11: 2.5 → 6 GB daily avg — worth watching this week).
- **Desk-bound power profile**: 100% charge two-thirds of the time, rarely below 20%; battery wear status unknown due to the logging bug.
- **Sleeps ~8 h/day but irregularly**; frequently awake overnight.
- **One finding fixed itself before the tool could report it** (boringNotch's idle CPU drain stopped after May 26 — likely an app update; the app is still installed, now at 0% idle).
- **Watch list**: Spotlight (16 GB metadata + constant resident memory), June's swap re-creep, recurring WebKit-tab alerts.

---

## 5. New Feature Suggestions (ranked by impact ÷ effort)

| # | Feature | Problem it solves | Data needed | Available? | Effort | Mode |
|---|---|---|---|---|---|---|
| 1 | **`mhk doctor`** — self-check: agents loaded, log freshness, schema/header version, dead columns, last rotation | 71 days of silent corruption (§3a). Trust in the telemetry is the product. | launchctl state, CSV introspection | Yes | **S** | on-demand + auto-run at top of weekly report |
| 2 | **Schema migration + logger fixes** (header rewrite, GPU extraction, battery health units, drop `cpu_power_mw`, add `disk_free_gb`, `power_source`, `mem_pressure_level`, top-3 procs) | 5 dead columns; disk free not tracked at all | all native (`df`, `pmset -g ps`, sysctl, ioreg) | Yes | **S–M** | continuous (logger) |
| 3 | **App report cards in the weekly report** — "Brave: top CPU 30% of the week, top mem 34%, est. N core-hours" | The boringNotch class of insight; makes the log *narrate* | existing CSV columns | **Already collected** | **S** | weekly report section |
| 4 | **Battery wear tracker** — daily row of real health + cycle count; monthly wear-rate line ("−0.4%/month, ~3 yr to 80%") | The Apple-Health-style metric people actually want; currently garbage | ioreg raw capacities | Yes (1 fix away) | **S** | daily logged + weekly report |
| 5 | **Auto disk snapshots + diff in weekly report** | Manual disk diff was used twice in 71 days, then never again | existing `du` snapshot | Yes | **S** | weekly (triggered by logger on day-change) |
| 6 | **Incidents log** — watcher appends every breach to `events.csv`; weekly report gets "12 incidents: 9 heavy tabs, 2 load spikes, 1 low-memory" | Alerts currently evaporate; trends in *problems* are invisible | watcher already computes everything | Yes | **S** | continuous |
| 7 | **Sleep & wake audit** — reconstruct sleep schedule from log gaps + `pmset -g log` assertions: "awake 4 of 7 nights; Zoom held a NoIdleSleep assertion 11 h" | This Mac is awake at 3am most nights and nobody knows why | log gaps (have), pmset log (native) | Partly | **M** | weekly report section |
| 8 | **Spike forensics** — on load > 20, logger re-samples after 60 s and records top-5 procs + thread states to an anomaly file | The seven unexplained 100+ load spikes | one extra `ps`/`top` pass | Yes | **M** | continuous (conditional) |
| 9 | **Crash census** — count new `.ips` files in `~/Library/Logs/DiagnosticReports` per app per week | Apps crash silently; macOS keeps receipts nobody reads | already on disk | Yes | **S** | weekly report section |
| 10 | **Baseline-aware anomaly callouts** — per-hour-of-day load/swap baselines from history; check + watcher compare "now" vs "your normal" | Thresholds are global (load > 6) but *your* normal at 10am is 2.5 | existing CSV | **Already collected** | **M** | enriches check + watcher |
| 11 | **`mhk status` one-liner** — `▲ load 2.1 · mem ok · swap 1.9G · batt 85%` for shell prompts / scripts / `watch` | The full check is heavy for a glance | existing collectors | Yes | **S** | on-demand |
| 12 | **Login-item & agent census diff** — snapshot third-party LaunchAgents/Daemons; alert when something new installs itself | Background bloat creep (boringNotch class) caught at install time | `launchctl`, plist dirs | Yes | **M** | weekly diff |

Effort key: S = an evening, M = a weekend. Items 1–6 are all S/S–M and compound on each other — they're the two-week plan (§8).

---

## 6. Recommended Improvements to Existing Features

1. **Weekly report: detect schema from the last data row, not the header** (and rewrite the header while at it). One-line fix that un-hides four sections. Also: when thermal events = 0, *say* "never throttled — cooling is healthy" instead of rendering an empty section; positive findings build trust.
2. **Weekly report: lead with a verdict, not metrics.** Current output is sections-of-numbers. Open with three sentences: "Memory was your only pressure this week (peak swap 6 GB, Tuesday). Brave was responsible. Everything else nominal." Numbers below for those who scroll. This is the single biggest UX upgrade available and it needs no new data.
3. **Watcher: fix the per-PID debounce.** `webkit_<pid>` re-alerts every time a tab process respawns (6 alerts in 2 days in `watch_state.txt`). Debounce on a rolled-up key (`webkit_heavy`) and put the count in the message: "3 tabs over 800 MB."
4. **Disk diff: parse precision + scope.** `du -sh` then parsing "29G" loses up to ~1 GB precision per entry — use `du -sk` for the snapshot (keep human-readable rendering). Add `~/Library/Metadata` awareness (16 GB on this machine) and a `df` headline so growth has a denominator ("Library grew 3 GB; disk has 41 GB left").
5. **Converge on the dashboard.** `mhk` already has the right skeleton. Make option 1 a **combined dashboard**: at-a-glance (live) + "since last week" deltas (CSV) + incidents (events.csv) + disk headline — one screen answering "how is my Mac," with the deep-dive check/report/diff demoted to drill-downs. Today's three separate reports share no context; the CSV is the connective tissue they're not using.
6. **Redundancy cleanup:** `mac_check.sh` captures `ps` output 4+ times (`PS_ALL` exists — reuse it); the persona copy is interleaved with logic in 1,000 lines — extracting strings per persona would make adding persona #4 (or community personas) trivial.

---

## 7. One-Year Vision & Roadmap

**Thesis: "Apple Health for your Mac."** Apple Health's power isn't sensors — it's *longitudinal storytelling*: baselines, trends, gentle nudges. mac-healthkit already has the sensor layer and 70+ days of history; the year ahead is about turning a logger into a narrator.

**Q3 2026 — Trustworthy data** (items 1–6 of §5): doctor, schema v3, real battery health, disk free, incidents log, auto disk snapshots. *Exit criterion: every column in the CSV is verifiably correct, forever.*

**Q4 2026 — The narrator**: verdict-first weekly report, app report cards, baselines, sleep/wake audit, crash census, monthly "Mac Physical" (month-vs-month deltas, like Apple Health's monthly summaries).

**Q1 2027 — Ambient presence**: `mhk status` one-liner, an optional pure-AppleScript/osacompile menu-bar glyph (still zero deps), agent-census diffing, spike forensics.

**Q2 2027 — Longevity & community**: battery wear projections from 12 months of real health data, year-in-review report, persona plugin format, anonymized *local* export ("share my Mac's health card" as text/PNG).

**Ten high-value new features:** the twelve in §5, minus overlap — doctor, schema v3, report cards, battery wear, auto disk diff, incidents, sleep audit, spike forensics, crash census, baselines.

**Five improvements to existing features:** the list in §6.

**Five hidden-gem native APIs almost nobody uses:**

1. **`networkQuality`** (built into macOS 12+) — full upload/download/responsiveness (RPM) test, JSON output with `-c`. A weekly "is my internet actually fine" row costs nothing and no paid tool logs it over time.
2. **`pmset -g log`** — complete sleep/wake/assertion history macOS already keeps. Powers the entire sleep audit with zero new collection.
3. **`kern.memorystatus_vm_pressure_level`** — the *actual* signal Activity Monitor's memory-pressure graph uses; one sysctl, replaces the misleading free-%.
4. **`~/Library/Logs/DiagnosticReports`** (.ips files) — every crash, hang, and jetsam event, timestamped and attributed, sitting on disk unread.
5. **`footprint <pid>`** (ships with macOS) — true per-process memory accounting (dirty/compressed/swapped), far more honest than RSS; perfect for a "deep-dive on the top offender" mode.

(Honorable mentions: `tmutil latestbackup` for backup-freshness nagging; `system_profiler SPStorageDataType -json` for SMART status; `log show --last 24h --predicate 'eventMessage CONTAINS "Previous shutdown cause"'` for dirty-shutdown detection.)

---

## 8. If I Had Two Weeks as Lead Engineer

**Week 1 — make the data trustworthy (nothing else matters until this is done).**
Day 1–2: `mhk doctor` + run it inside the weekly report header. Day 3–5: schema v3 — migrate the header, back-port the GPU and battery-health fixes from `mac_check.sh` into the logger, drop `cpu_power_mw`, add `disk_free_gb`, `power_source`, `mem_pressure_level`, top-3 processes; teach the weekly report to read v1/v2/v3 rows by field count. Day 5: watcher → `events.csv`, rolled-up debounce keys.

**Week 2 — make the report narrate.**
Verdict-first weekly report (three-sentence summary up top), app report cards, the "never throttled / battery wearing at X%/month / disk fills in ~N months" positive-and-projection lines, auto disk snapshot on week boundary with the diff folded into the report.

**Why this order:** the audit's own evidence. The single most valuable long-term metric (battery wear) produced 71 days of garbage; a third of the CSV is dead; half the weekly report has never rendered — and the system *worked* the entire time as far as anyone could tell. Meanwhile the best insight in the data (boringNotch burning a core-fraction for a month) was sitting in correctly-collected columns that no report reads. Fix the pipeline, then let the data you already have do the talking. Every flashy feature in §7 inherits its value from those two weeks.
