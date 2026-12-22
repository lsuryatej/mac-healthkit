# mac-healthkit v2 — Plan

_Drafted 2026-10-23, from 181 days of real logs (Apr 1 → Oct 23 2026)._

## Positioning: the long memory, not another live monitor

The user also runs **Vorssaint**, which already covers the live layer: CPU/GPU/memory/temperature
gauges, menu-bar readouts, sustained-load / memory / disk / battery alerts, fan control, cleaner,
uninstaller, speed test. Its history graphs hold **120 in-memory samples** (`SystemMonitor.swift`,
`historyCapacity = 120`) — minutes, not months, and nothing survives a restart.

So v2 does **not** build gauges, menu-bar readouts, threshold alerts, cleaning or uninstalling.
v2 owns what Vorssaint structurally can't: **months of history, trends, projections, and a narrative.**
"Apple Health for your Mac" — longitudinal, not real-time.

| Area | Vorssaint | mac-healthkit v2 |
|---|---|---|
| Live CPU/GPU/mem/temp | ✓ | — (skip) |
| Menu-bar readouts | ✓ | — (2.1 shows a verdict glyph only) |
| Threshold alerts | ✓ | logged to incidents, notifications **off by default** |
| Cleaner / uninstaller / fans | ✓ | — (skip) |
| Battery wear over months + projection | — | ✓ |
| Disk-free forecast + which folder grew | — | ✓ |
| Month-over-month comparisons | — | ✓ |
| App report cards over time | — | ✓ |
| Sleep/overnight audit | — | ✓ |
| Spike forensics (system vs your apps, post-wake) | — | ✓ |
| Crash census (DiagnosticReports) | — | ✓ |
| Verdict-first weekly narrative | — | ✓ |

## What the data said (drives what the UI shows)

1. **Battery wearing ~5× spec.** 98.2% → 91.6% over ~60 cycles (~0.11%/cycle vs ~0.02% for 80%@1000).
   Cycles accelerating (2.5/wk Jun → 5/wk Oct); mostly on battery since Sep; 187 samples below 20%.
   → Battery is the hero panel.
2. **Disk drained 190 GB → 44 GB** (Jun → mid-Oct), now 94 GB. `Application Support` 25 → 39 GB in Aug.
   → Free-space forecast + "what grew" breakdown.
3. **Memory recovered.** Swap p95 16 GB (May) → ~3 GB since June. → Good news deserves a card too.
4. **CPU is calm** (avg load 2–3); all 31 spikes >30 are macOS jobs (ANE/MTL compiler, softwareupdated,
   duetexpertd), ~⅓ right after wake. → Spike forensics that says "not you, ignore".
5. **Awake past midnight 5 of 7 nights** (coreaudiod). → Overnight heatmap.
6. **Data-quality traps:** 3 CSV schemas, garbage GPU/battery-health before 2026-06-12 14:00,
   a 2-week gap (W30–31), battery-health readings jitter ±3 pts, disk-diff misreports
   (`+38912 MB` when nothing changed). → Clean store + smoothing + a visible data-quality panel.

## Pinpoint attribution: "which app, which tab"

v1 logs `Browser`, `Browser Helper (Renderer)`, `WindowServer`: names that don't tell you what to close.
v2 attributes in three layers (all verified feasible on this Mac, 2026-10-23):

**Layer 1: process → app (always on, no permissions).** Resolve every PID to its owning `.app` from its
executable path, e.g. `/Applications/Dia.app/Contents/Frameworks/ArcCore.framework/Helpers/Browser Helper (Renderer).app`
→ **Dia**. Aggregate all helpers into the app (right now 19 renderers belong to Dia and 2 to Claude).
Energy per app comes from `top -stats pid,command,cpu,power` (Activity Monitor's Energy Impact number, no sudo).

**Layer 2: renderer → tab (opt-in, Arc / Dia / Chrome / Brave).** Arc's and Dia's AppleScript dictionaries
expose every tab's `title`, `URL`, `loading` and an `execute javascript` command. When a renderer trips the
leak detector:
1. List the browser's tabs (title + URL).
2. Run a read-only one-liner in each tab (`performance.memory.usedJSHeapSize`) and rank them. This catches
   the "one Arc tab at 15 GB" case, which is almost always JS heap growth.
3. Fallback when JS is off: match the renderer's start time to the tab's visit time in the profile's
   `History` database and label the result "likely".
4. Research spike: Dia's dictionary has `start trace` / `stop trace`. A Chromium `memory-infra` trace labels
   renderer PIDs with their URLs, which would give an exact PID → tab mapping with no JS.

Needs a one-time Automation permission per browser, plus the browser's "Allow JavaScript from Apple Events"
setting for step 2. Off by default, explained in setup, and it never reads page content.
Safari comes later (WebContent processes need a different approach).

**Layer 3: leak detector, not thresholds.** Track the RSS slope per process (the general version of
`rss_watch.sh`). A renderer growing steadily for 30+ minutes is flagged at ~2–3 GB, on its way up, not at 15 GB:
_"Dia tab 'Figma – Onboarding v3' has grown 2.4 GB in 40 min."_ This is the one notification v2 keeps on
by default, because Vorssaint can't name tabs.

`WindowServer` can never be attributed to one app, so v2 explains it instead: number of displays,
refresh rate, animated wallpaper, apps doing continuous screen capture (notch/pet apps), and whether
transparency is reduced.

## Hidden drains (the niche layer)

Things that hurt battery and performance indirectly, which no monitor surfaces. Each one gets evidence,
a plain-English explanation, and an optional fix the user runs themselves (v2 never changes system settings).

| # | Drain | How it's detected | Already seen on this Mac |
|---|---|---|---|
| 1 | **Dark wakes on battery** | `pmset -g log` DarkWake lines, grouped by reason | **~190 a day; 1,433 of 1,441 on battery, mostly Wi-Fi/Bluetooth (SMC) wakes.** Power Nap and TCP keepalive are on while on battery |
| 2 | **Sleep blockers** | `pmset -g assertions` owners, sampled every 5 min | Claude holding `NoIdleSleepAssertion "Electron"`; `coreaudiod` awake overnight (likely a silent or forgotten audio tab, attributed through Layer 2) |
| 3 | **Drain attribution by correlation** | battery %/hour on battery, regressed against which apps, tabs and VPN were active | NordVPN is often top CPU, so this gives an answer like "hours with NordVPN on drain 1.8× faster" |
| 4 | **Chromium tax** | Electron / CEF frameworks inside app bundles, plus running copies and combined memory | 8 Electron apps installed (Claude, Notion, Notion Calendar, Obsidian, Canva, LM Studio, Antigravity, …) plus Arc and Dia: about 10 separate Chromiums |
| 5 | **Charger audit** | `AdapterDetails` watts while plugged in; battery discharging while plugged in | Ties directly to the fast battery wear: an under-powered charger adds cycles |
| 6 | **Heat at high charge** | battery temperature while above 90% | The main chemical cause of wear |
| 7 | **Spotlight chewing dev folders** | `mds_stores` spikes plus un-excluded `node_modules` / `build` dirs | 106 `node_modules` folders under `~` |
| 8 | **Background agent creep** | weekly diff of LaunchAgents / login items | 21 agents today; v2 reports "new since last week" |
| 9 | **Hidden disk** | APFS local snapshots, `sleepimage`, swapfiles, caches across browsers | `sleepimage` is 2 GB |
| 10 | **Browser overlap** | several browsers running at once (Arc, Dia, Brave, Safari) and their combined cost | All four appear in the logs |
| 11 | **Low Power Mode effect** | drain rate with Low Power Mode on vs off | On by default while on battery |

## Architecture

```
launchd (5 min)          launchd (daily)              mhk ui / hourly
mac_logger.sh ──┐        collectors/*.sh ──┐          export.sh ──► ui/dist/index.html
                ▼                          ▼               ▲        (self-contained, offline)
          ~/.mac-healthkit/mhk.db  (SQLite, via /usr/bin/sqlite3) ─── SQL views (rollups, insights)
```

Principles kept from v1: **zero dependencies** (bash + `sqlite3` + built-in tools), local only,
nothing leaves the Mac.

- **Store:** SQLite at `~/.mac-healthkit/mhk.db`. Tables: `samples` (5-min), `events` (incidents),
  `disk_snapshots` (folder, bytes, taken_at), `sleep_wake`, `crashes`, `meta` (schema version).
  Bad legacy values are imported as `NULL`, never dropped rows.
- **Importer:** `mhk migrate` reads CSV v1/v2/v3 by field count, `events.csv`, and snapshot txt files;
  idempotent; keeps CSVs as backup. Logger dual-writes CSV + SQLite for one release, then SQLite only.
- **Analysis in SQL views:** daily/weekly/monthly rollups, weekly-median battery health, wear rate,
  disk regression, spike classification. `sqlite3 -json` emits the dashboard payload — no Python/Node.
- **UI:** `mhk ui` → `export.sh` writes one HTML file with the JSON inlined and hand-written SVG charts
  (no CDN, works offline), then `open`s it. Regenerated hourly by launchd so it's always fresh.
  The same file is what 2.1 embeds.

## The dashboard (single page, top → bottom)

1. **Verdict** — three sentences + status chips. e.g. _"Healthy. Battery is wearing about 5× faster than
   normal. 94 GB free, about 11 weeks to full at the current rate."_
2. **Battery longevity** (hero) — weekly-median health line with Apple-spec reference line; projection
   to 80%; cycles/week; behaviour drivers: deep discharges (<20%), hours at 100% on AC, battery temperature,
   on-battery share; one concrete suggestion (80% limit / Optimized Charging).
3. **Storage** — free-space timeline + forecast line; `~/Library` growth by folder between any two
   snapshots (fixed diff); known reclaimables (e.g. Claude `vm_bundles`) shown as text, never auto-deleted.
4. **Memory** — monthly swap p95 trend, pressure-level distribution, top memory apps per month.
5. **App report cards** — per app: share of samples as top CPU/mem, avg/peak, trend vs last month
   (catches things like boringNotch's May burn or Brave → Dia switch).
6. **Drain detective**: energy by app, drilling down to tab; drain-rate correlation ("what costs you battery");
   leak-detector history showing which tab grew, by how much, and when.
7. **Spikes**: list of load >30 events tagged _system job / your app / post-wake_; "nothing to do" by default.
8. **Sleep & wakes**: 7×24 heatmap of awake hours, dark wakes per night by reason, sleep blockers by owner.
9. **Hidden drains**: the checklist above, each item showing ✓ / ▲ with evidence and the optional fix command.
10. **Month vs month**: the "Mac Physical", with changes for every headline metric.
11. **Incidents & crashes**: timeline from `events` + `crashes`.
12. **Data quality**: doctor checks, coverage gaps (e.g. W30–31), last sample age.

Design: product register, calm and dense-but-airy, light/dark, numbers in a mono face, one accent colour.
Plain-English labels throughout (the plaintext persona's voice); personas stay in the CLI.

## New collection (only what the panels need)

| Collector | Source | Cadence | Feeds |
|---|---|---|---|
| Top-3 CPU/mem/energy **apps** (helpers rolled up) | `ps` + `top -stats power` | 5 min (logger) | report cards, drain detective |
| Per-process RSS slope | `ps` | 1 min (watcher) | leak detector → tab attribution |
| Sleep assertions by owner | `pmset -g assertions` | 5 min | sleep blockers |
| Dark wakes + reasons | `pmset -g log` | daily | hidden drains #1 |
| Charger watts | `ioreg AdapterDetails` | 5 min while on AC | charger audit |
| Electron census, agents, Spotlight dev dirs, local snapshots | bundle scan, `launchctl`, `find`, `tmutil` | weekly | hidden drains |
| Real pressure level | `sysctl kern.memorystatus_vm_pressure_level` | 5 min | memory |
| Battery temp, charging state | `ioreg AppleSmartBattery` | 5 min | battery drivers |
| Sleep/wake history | `pmset -g log` | daily | nights |
| Crashes / hangs / jetsam | `~/Library/Logs/DiagnosticReports/*.ips` | daily | incidents |
| Disk snapshot | `du` on `~/Library` | weekly | storage (diff fixed) |

## Performance budget (measured 2026-10-23 on this M5)

A health tool that costs health is pointless. v2 has a hard budget: **≤ 10 s of CPU per hour (≈0.3% of one
core), no resident process, no wakes from sleep.**

| Job | Cadence | CPU per run (measured) | CPU per hour |
|---|---|---|---|
| v1 today: logger + watcher | 5 min + 10 min | 0.29 s + 0.30 s | **5.4 s** |
| Logger + per-app CPU-time roll-up (`ps`) + assertions + SQLite insert | 5 min | ~0.35 s | 4.2 s |
| Leak detector (replaces the watcher) | 2 min | ~0.1 s | 3.0 s |
| Dark-wake parse (`pmset -g log`), crash census, dashboard rebuild | daily | ~4.5 s | 0.2 s |
| Disk snapshot (`du`), agent/Electron/Spotlight scans | weekly | ~9 s | ~0.05 s |
| Tab attribution (AppleScript) | only when a leak is flagged | ~1–3 s per incident | ~0 |
| **v2 total** | | | **≈ 7.5 s (≈0.2% of one core, ≈0.02% of the chip)** |
| *Measured after 4b:* logger 0.44 s ×12, leak 0.07 s ×30, watcher 0.31 s ×4 (now 15 min), dashboard 0.6 s every 3 h | | | **≈ 8.8 s** |
| *Measured after 4c:* logger 0.40 s ×12 (one ps pass instead of two), daily wake import 4.4 s, weekly scan ~20 s, leak 0.07 s ×30, watcher 0.31 s ×4, dashboard 0.6 s every 3 h | | | **≈ 8.6 s** |

For scale: keeping Activity Monitor open costs about 6% of a core continuously, roughly 30× more.

Rules that keep it there:
- **No `top` in the periodic path.** It costs 0.8 s CPU per call and would triple the budget. Per-app CPU
  comes from `ps` cumulative CPU-time deltas instead (0.04 s), which is also more accurate: it counts every
  CPU second in the interval, not a 1-second snapshot. `top` (energy impact incl. wakeups) runs only on spikes.
- **launchd interval jobs, no daemon.** 0 MB resident between runs, ~3 MB peak during a run. launchd does not
  wake a sleeping Mac for `StartInterval` jobs, so v2 adds nothing to the dark-wake count it reports.
- **Heavy work is daily or weekly:** `pmset -g log` (4 s) once a day, `du ~/Library` (8 s) once a week, never on battery below 20%.
- **SQLite is cheap at scale:** the full daily rollup over 205k rows (~2 years of 5-min samples) runs in 0.13 s;
  the DB is ~13 MB/year for samples, ~30 MB/year with the new tables. Raw 5-min rows are kept for 1 year, then rolled up daily.
- **Tab attribution must not wake sleeping tabs.** Running JS in a discarded tab would reload it and cost
  more than it finds. Before shipping step 2, test whether `execute javascript` reloads discarded tabs in
  Arc/Dia; if it does, query only loaded tabs or use the History/trace route.
- **2.1 menu-bar app:** the glyph reads a status file every few minutes (~20–30 MB RAM, ~0% CPU); the
  WKWebView exists only while the window is open.
- **It measures itself.** Every job records its own CPU time; the Data-quality panel shows "mac-healthkit used
  X s of CPU this week" and flags any week over budget.

## Phases

**0. Housekeeping** (½ day) ✓ done 2026-10-23
- Triage untracked files: `cyclescreen-routine/` doesn't belong here; decide on `rss_watch.sh`/`rss_analyze.sh`
  (keep as `mhk rss` or drop).
- Fix `mhk` install path (no-sudo fallback to `~/.local/bin`), fix disk-diff misreport, commit the pending branch.

**1. SQLite store + importer** (1–2 days) ✓ done 2026-10-23 — schema, `mhk migrate`, logger dual-write, doctor checks DB.
_Exit: every historical row queryable; pre-fix garbage is NULL; row counts match CSV._

**2. Analysis views + JSON export** (1–2 days) ✓ done 2026-10-23: `scripts/lib/analysis.sql`, `mhk export`, `tests/test_db.sh` — rollups, smoothing, wear rate, disk forecast,
spike classification, verdict text. _Exit: `mhk export --json` reproduces this audit's numbers._

**3. Dashboard** (2–3 days) ✓ done 2026-10-23: `ui/dashboard.html`, `mhk ui`, hourly refresh in the logger — `ui/` source (HTML/CSS/JS + SVG chart helpers), `mhk ui`, hourly regen agent.
_Exit: opens offline in <1 s, all 10 sections render from real data, works in light/dark._

**4. New collectors** (1–2 days) — table above; panels light up as data accrues (empty states explain why).

**4b. Attribution engine** (2–3 days) ✓ done 2026-10-23: `helpers/mhk-probe.c` (phys_footprint, CPU ns, billed energy, wakeups via libproc; ps fallback), `scripts/lib/procs.sh` app roll-up → `app_samples`, `scripts/mac_leak.sh` + `com.machealthkit.leak` (2 min) → `leaks`, `scripts/lib/tabs.sh` + `mhk tabs on [--js]`. Still to verify on a real runaway tab: whether `execute javascript` reloads discarded tabs (JS is off unless `--js`); Dia `start trace` spike not done. app roll-up (Layer 1) first, since it fixes every existing panel;
then the leak detector; then opt-in tab attribution for Arc/Dia with permission onboarding; a spike on Dia
tracing. _Exit: a synthetic leaking tab (a test page that allocates steadily) is named correctly within 5 min._
_Status 2026-12-22: not met as written. The detector works on real leaks (Dia flagged at 9.4 GB on 2026-12-17), but
the "growing" rule needs 20 minutes of history, so only the 6 GB "huge" rule can fire within 5 minutes. Tab naming
is still unverified on a real runaway tab: it is opt-in (`mhk tabs on`) and was off._

**4c. Hidden drains** (2 days), first part ✓ done 2026-10-23: dark wakes, sleep blockers and sleep drain (`scripts/lib/power.sh`, `wakes` + `assertions` tables, Sleep and Hidden drains dashboard sections). Finding: ~205 dark wakes/day but only 0.2%/h drain asleep, so wakes are not the battery-wear cause. Second part ✓ done 2026-10-24: charger audit, battery life by month, power draw per app on battery (`power_samples`, schema 4). No battery temperature is exposed without SMC, so the heat check is dropped (Vorssaint covers SMC). Third part ✓ done 2026-10-24: weekly scan (`scripts/lib/scan.sh`, `scan_items`, schema 5) for Chromium copies, Spotlight-indexed dev folders (23 folders, 204k files here), new launch agents and cache space (~30 GB, npm cache 13.5 GB); ~20 s CPU once a week. Phase 4c complete. Originally listed: collectors and checks for the table above, starting with dark wakes and
sleep blockers (the strongest evidence today), then the charger audit and drain correlation.

**5. Report + CLI parity** (1 day) ✓ done 2026-10-26: `scripts/mac_report.sh` (verdict, status, this week vs last, worth doing, what happened, pipeline check, all from `analysis.sql`), `mac_report_gen.sh` rewritten (notification carries the verdict), watcher notifications off by default with incidents still logged, `mhk notify`, `scripts/lib/config.sh`, README v2. — weekly report rebuilt on the same views, verdict-first;
watcher notifications default off (Vorssaint alerts), incidents still logged. README v2.

**2.1 — Menu-bar wrapper** (later) — small SwiftUI app: menu-bar glyph shows the verdict colour only,
click opens a window hosting `index.html` in WKWebView; "Regenerate" and "Open weekly report" items.
Built with the system Swift toolchain, no third-party packages. No live gauges (that's Vorssaint).

## Open decisions

- Keep CSV dual-write permanently as a human-readable backup, or drop after one release? (lean: drop, add `mhk export --csv`)
- `rss_watch` per-app memory tracing: fold into v2 as a report-card drill-down, or remove?
- Should 2.1 also be a Vorssaint plugin/feature instead of a separate app? (worth checking whether Vorssaint
  accepts external feature modules — would avoid a second menu-bar icon entirely)
