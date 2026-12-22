# mac-healthkit

> A free, open-source health history for your Apple Silicon Mac. It remembers what Activity Monitor forgets: months of battery wear, storage, memory, sleep and app behaviour, boiled down to a verdict you can read in ten seconds. No subscription, no cloud, no dependencies.

Live monitors such as iStat Menus and Vorssaint show what your Mac is doing right now. mac-healthkit keeps the long record and answers the questions they can't: Is my battery wearing out faster than it should? When will the disk fill up? Which app (and which browser tab) is quietly eating memory? What is keeping the Mac awake at night? It works well beside a live monitor and does not try to replace one.

![Engineer mode health check](docs/screenshots/engineer-1.png)

---

## New to this? Start here

Never used Terminal before? No problem. This takes about 2 minutes.

**Step 1: Check your Mac**

Click the Apple logo in the top-left corner, then **About This Mac**. You need an Apple Silicon Mac (M1, M2, M3, M4 or M5 chip). If it says Intel, this tool isn't for you.

**Step 2: Open Terminal**

Press `Cmd + Space`, type `Terminal`, hit Enter. Terminal is just a text interface to your Mac; it can't break anything by itself.

**Step 3: Install**

Paste this into Terminal and hit Enter:

```bash
git clone https://github.com/lsuryatej/mac-healthkit.git && cd mac-healthkit && bash install/install.sh
```

It prints a few lines confirming setup. No password is needed and nothing is sent anywhere.

**Step 4: Run it**

```bash
mhk
```

A menu appears. Pick what you want to look at.

**Step 5: Come back in a day or two**

The logger records one sample every 5 minutes. After a day, run `mhk ui` to open the dashboard. After a few weeks, battery wear and trends become meaningful. Every Sunday at 7 pm a short report opens by itself, starting with the verdict.

> **Troubleshooting:** If Terminal says `command not found: mhk`, the installer put it in `~/.local/bin` because `/usr/local/bin` needs admin rights. Add that folder to your PATH once with `echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc && source ~/.zshrc`, or run `bash scripts/mac_menu.sh` directly.

---

## What you get

- **A verdict first.** "Mostly healthy, but 1 area needs attention. Battery is at 91% and wearing 5.7x faster than normal." Then the evidence, in plain English.
- **A weekly report that opens itself** every Sunday at 7 pm, with this week against last week, a short list of things worth doing, and what happened. The notification carries the verdict, so it is often all you need.
- **An offline dashboard** (`mhk ui`): one self-contained HTML file with months of history, light and dark themes, and a phone-width layout. Nothing leaves your Mac.
- **Battery wear tracking.** Weekly median health, wear per charge cycle against Apple's rated pace, a projection to 80%, battery life by month, charging habits, and a charger check.
- **Per-app tracking.** Helper processes are counted under their app ("Browser Helper (Renderer)" becomes Dia), with CPU time, memory as Activity Monitor counts it, and energy share.
- **A leak detector** that notices memory climbing steadily long before it reaches 15 GB, and names the app, and optionally the browser tab.
- **Hidden drains**: background wakes, apps holding the Mac awake, battery drain while asleep, an under-powered charger, apps that cost battery, extra copies of Chromium, Spotlight indexing your code folders, new background items, and cache space.
- **On-demand health check** with three output styles (engineer, plain English, Girly Pop), known-culprit detection and suggested fixes.
- **A doctor** that checks the collectors themselves are running and the data is clean.

---

## Requirements

- Apple Silicon (M1 to M5)
- macOS 14 Sonoma, 15 Sequoia or 26 Tahoe
- Nothing else to run it: no Homebrew, no Python, no npm. It uses `bash`, `sqlite3` and other tools that ship with macOS.
- Optional: Xcode Command Line Tools. With a C compiler the installer builds a small probe (`helpers/mhk-probe.c`) that reads exact memory, CPU time and energy per process. Without one it falls back to `ps`, which reads lower for apps with compressed memory.

> **Intel Macs:** most scripts will run, but metrics are tuned for Apple Silicon and untested on Intel.

---

## Install

```bash
git clone https://github.com/lsuryatej/mac-healthkit.git
cd mac-healthkit
bash install/install.sh
```

The installer:
- Makes the scripts executable and installs the `mhk` command (to `/usr/local/bin`, or `~/.local/bin` if that needs admin rights; no sudo required)
- Creates `~/.mac-healthkit/` and imports any existing CSV history into the database
- Builds the process probe if a compiler is available
- Loads four launchd agents: logger (every 5 min), leak detector (every 2 min), watcher (every 15 min) and weekly report (Sundays 7 pm)

Re-running it is safe and applies updates.

---

## Commands

Run `mhk` for a menu, or call a command directly:

| Command | What it does |
|---|---|
| `mhk` | Interactive menu |
| `mhk ui` | Build and open the dashboard |
| `mhk report` | This week's report, verdict first |
| `mhk check` | Live health check (`--persona engineer`, `plaintext` or `girlypop`) |
| `mhk weekly` | Detailed trend report from the CSV log (`--all` for full history) |
| `mhk disk` | What grew in `~/Library` since the last snapshot |
| `mhk leaks` | Check for runaway memory right now |
| `mhk tabs on` | Name the browser tab behind runaway memory (see below) |
| `mhk notify` | Choose which notifications are sent |
| `mhk doctor` | Is the pipeline itself healthy? |
| `mhk export` | Every number the dashboard shows, as JSON (`--out FILE`) |
| `mhk migrate` | Import CSV history into the database (safe to repeat) |

---

## The weekly report

Every Sunday at 7 pm (or on next wake, if the Mac was asleep) the report is saved to `~/.mac-healthkit/reports/weekly_YYYY-MM-DD.txt` (the last 12 are kept) and opened. It reads like this:

```
VERDICT
  Mostly healthy, but 1 area needs attention. Battery is at 91.4% and
  wearing 5.8x faster than normal, at 3.8 cycles a week. CPU and memory
  are comfortable.

AT A GLANCE
  ✕  Battery  91.4% health, wearing 5.8x faster than normal
  ✓  Storage  95 GB free, freeing up about 5 GB a week
  ✓  Memory   Swap usually under 3.0 GB
  ✓  CPU      Calm (average load 2.7 on 10 cores), never throttled
  ✓  Sleep    Loses 0.2% an hour asleep; awake past midnight 1 of the last 7 nights

THIS WEEK AGAINST LAST WEEK
                              this week  last week
  Average CPU load                  3.4        2.5   ▲ 0.9, worse
  Swap in use, average           0.5 GB     1.2 GB   ▼ 0.7 GB, better
  Charge cycles added                 1          4   ▼ 3, better
  ...

WORTH DOING
  1. Battery: charge shallower
     It dropped below 20% on 9 of the last 30 days. ...
  ...
```

It is built from the same calculations as the dashboard, so the two never disagree. Set `auto_open=0` or `report_notification=0` in `~/.mac-healthkit/config` to quiet it.

---

## The dashboard

`mhk ui` writes `~/.mac-healthkit/dashboard.html` and opens it. It is one file with the data inlined: no server, no network requests. After the first run the logger refreshes it every 3 hours so a bookmarked copy stays current.

| Section | What it shows |
|---|---|
| Verdict | One sentence and five status rows, each with an icon and a word |
| Battery | Health against Apple's rated pace, projection to 80%, wear per cycle, battery life by month, charging habits |
| Storage | Free-space trend, what grew in `~/Library` |
| Memory & CPU | Monthly swap and daily load, in terms of your core count |
| Sleep | Background wakes per day and why, battery used while asleep, apps holding the Mac awake, a map of awake hours |
| Hidden drains | Nine checks with evidence and optional fix commands |
| CPU spikes | Each one labelled as a macOS job, one of your apps, or right after wake |
| Apps | CPU time, memory and energy share per app; runaway-memory catches |
| Month by month | Every headline metric with the change from last month |
| Data | Gaps in the record and the incident log |

---

## How it works

```
launchd, every 5 min   mac_logger.sh
   ├─ one CSV row (health.csv) and one SQLite sample
   ├─ per-app roll-up (top 5 by CPU, memory, energy)
   ├─ sleep blockers and battery power draw
   ├─ daily: sleep and wake history from the power log
   ├─ weekly: Chromium copies, Spotlight-indexed folders, new background items, caches
   └─ weekly: ~/Library snapshot for the folder-growth diff

launchd, every 2 min   mac_leak.sh      tracks memory growth per process; flags runaway memory
launchd, every 15 min  mac_watch.sh     records incidents (notifications are off unless you turn them on)
launchd, Sundays 19:00 mac_report_gen.sh  writes and opens the verdict-first report

~/.mac-healthkit/mhk.db   the single store: samples, app_samples, power_samples,
                          wakes, assertions, events, leaks, scan_items, disk_snapshots
scripts/lib/analysis.sql  every number the dashboard and report show, as SQL
```

The history is kept in SQLite (the `sqlite3` that ships with macOS). The original CSV log is still written beside it as a human-readable backup.

### What it costs

mac-healthkit is meant to be close to free. Measured on an M5, all jobs together use about **8.6 seconds of CPU per hour**, roughly 0.2% of one core. There is no resident process: each job runs and exits. launchd interval jobs do not wake a sleeping Mac, so mac-healthkit adds nothing to the background wakes it reports. The heaviest pieces are a daily 4-second read of the power log and a weekly 20-second scan, both run at low priority.

### Privacy

Everything stays on your Mac. There is no account, no telemetry and no network access. The only data collected is system statistics (load, memory, battery, process names and sizes, folder sizes). Browser tab names are **off** unless you turn them on, and even then only a tab's title and address are read, never page content.

---

## Hidden drains

Things that cost battery or performance indirectly, which most monitors never show. Each check shows its evidence in plain English, and a fix only when the data says it would help. mac-healthkit never changes a setting itself.

| Check | What it looks at |
|---|---|
| Background wakes while asleep | How often the Mac wakes itself, why, and what it costs in battery |
| Apps keeping the Mac awake | Sleep-prevention locks by app, including after midnight; audio is traced to the app playing it |
| Battery drain while asleep | Percent lost per hour across real sleeps on battery |
| Charger keeping up | Whether the battery drains while plugged in (adds charge cycles) and the adapter's wattage |
| Apps that cost battery | Whole-Mac power while an app is busy against other times (a correlation, labelled as one) |
| Copies of Chromium | Installed apps that ship their own browser engine, and how many run at once |
| Spotlight indexing code folders | `node_modules`, `venv`, `target` and `build` folders Spotlight is indexing |
| New background items | Launch agents and daemons added since last week |
| Space taken by caches | npm, Homebrew, Xcode, simulators, Docker, `~/.cache`, the sleep image and local snapshots |

---

## Naming the browser tab

By default a runaway browser process is reported as "Dia, a tab or web view". To name the tab, run:

```bash
mhk tabs on
```

macOS asks once whether `bash` may control your browser. Supported: Arc, Dia, Google Chrome and Brave. The tab is picked by matching the renderer's start time against your browser history, among tabs that are open now, and shown as "likely". For an exact match run `mhk tabs on --js`: it reads each loaded tab's JavaScript memory with one read-only line, and needs **Allow JavaScript from Apple Events** in the browser's Developer menu. `mhk tabs off` turns it off again.

---

## Notifications

| Notification | Default | What it says |
|---|---|---|
| Weekly report ready | on | The verdict, on Sunday evening |
| Runaway memory | on | "Dia tab 'Figma file' is using 3.9 GB and growing: up 2.6 GB in 44 min." |
| Watcher alerts | **off** | High CPU load, low memory, thermal throttling, low battery, an app over 3 GB, heavy browser tabs |

The watcher is off by default because a live monitor does that job better. It still runs every 15 minutes and logs each incident (debounced for 30 minutes) to `~/.mac-healthkit/logs/events.csv`, and the dashboard shows them. Change any of these with `mhk notify watch on`, `mhk notify leak off`, `mhk notify report off`; `mhk notify` shows the current settings.

---

## The health check

`mhk check` is the on-demand snapshot. It reads your current setup and adjusts: on battery, warnings trigger earlier; with several displays, the GPU threshold scales up; right after waking, a notice appears; during a video call, the header says why CPU is high.

| Section | What's measured |
|---|---|
| CPU | Load averages (1m / 5m / 15m), top CPU process |
| Memory | Free %, swap used, swap events, compressed pages, top memory process |
| GPU | Utilisation via ioreg, adjusted for display count |
| Thermal | Whether the machine is throttling |
| Battery | Charge, health, cycle awareness |
| Processes | Energy impact ranking, background agents |
| Known culprits | Per-app detection (below) |
| Suggested actions | Only shown when something needs attention |

### Three output styles

- **Engineer:** raw numbers, PIDs, exact MB, kill commands ready to paste.
- **Plain English:** traffic-light indicators and plain sentences. "Your Mac is working very hard right now" instead of load averages.
- **Girly Pop 🎀:** built for designers and creatives. It notices Photoshop, After Effects, Figma, Premiere or Lightroom and tailors the output, with zero jargon.

![Girlypop mode](docs/screenshots/girlypop-1.png)
![Girlypop mode: suggested actions](docs/screenshots/girlypop-4.png)

### Known culprit detection

| App / process | What's detected | Suggested fix |
|---|---|---|
| iWork (Pages / Numbers / Keynote) | RSS > 1.5 GB | Quit and reopen |
| Notion GPU Helper | > 10% CPU | `killall 'Notion Helper (GPU)'` |
| iCloud `bird` | > 20% CPU | `killall bird` |
| Spotlight (`mds_stores`) | > 8 indexing processes | `sudo mdutil -a -i off && on` |
| WebKit tabs | Any WebContent > 500 MB | Close tabs |
| Brave renderer flood | > 8 renderer processes | Close tabs |
| Docker | Combined > 10% CPU | `docker stats --no-stream` |
| Python / Jupyter | Combined > 20% CPU | Check running notebooks |
| Node.js / Next.js dev server | Combined > 15% CPU | Check dev servers |
| VPN client | > 300 MB RAM | Restart VPN client |

---

## Comparison

| | mac-healthkit | iStat Menus / Vorssaint | CleanMyMac | Sensei |
|---|---|---|---|---|
| Live gauges and menu-bar readouts | no | yes | no | yes |
| Months of history with trends | yes | no (minutes, in memory) | no | no |
| Battery wear rate and projection | yes | no | no | no |
| Per-app attribution, helpers grouped | yes | partial | no | partial |
| Runaway-memory detection naming the tab | yes | no | no | no |
| Hidden-drain checks (wakes, blockers, charger, Spotlight) | yes | no | no | no |
| Verdict-first weekly report | yes | no | no | no |
| Cleaning and uninstalling | no | yes (Vorssaint) | yes | yes |
| Runs with no dependencies | yes | no | no | no |
| Open source | GPL-3.0 | Vorssaint: GPL-3.0 | no | no |

> Comparisons are based on publicly documented features and the Vorssaint source as of October 2026. If anything here is inaccurate, open an issue.

---

## Your data

Everything lives in `~/.mac-healthkit/`:

| Path | What |
|---|---|
| `mhk.db` | The SQLite database |
| `logs/health.csv` | CSV backup of every sample (rotated at 50 MB) |
| `logs/events.csv` | Incident log |
| `reports/` | The last 12 weekly reports |
| `snapshots/` | Weekly `~/Library` size snapshots |
| `dashboard.html` | The dashboard |
| `config` | Settings |
| `bin/mhk-probe` | The compiled process probe |

To start over, delete the folder (see Uninstall). To back up, copy `mhk.db`.

---

## Uninstall

```bash
bash install/install.sh --uninstall
```

Unloads the launchd agents, removes their plists and the `mhk` command. Your data is left untouched. To remove everything:

```bash
rm -rf ~/.mac-healthkit
```

---

## Project layout

```
mac-healthkit/
├── scripts/
│   ├── mac_logger.sh         # every 5 min: sample, per-app roll-up, power, daily and weekly scans
│   ├── mac_leak.sh           # every 2 min: runaway-memory detector
│   ├── mac_watch.sh          # every 15 min: incident log (notifications opt-in)
│   ├── mac_report_gen.sh     # Sundays: writes and opens the verdict-first report
│   ├── mac_report.sh         # the report itself (also `mhk report`)
│   ├── mac_ui.sh             # builds the dashboard (`mhk ui`)
│   ├── mac_export.sh         # all numbers as JSON (`mhk export`)
│   ├── mac_migrate.sh        # CSV history into the database
│   ├── mac_tabs.sh           # `mhk tabs`
│   ├── mac_notify.sh         # `mhk notify`
│   ├── mac_check.sh          # on-demand health check
│   ├── mac_weekly_report.sh  # detailed CSV trend report (`mhk weekly`)
│   ├── mac_disk_diff.sh      # ~/Library growth diff
│   ├── mac_doctor.sh         # pipeline self-check
│   ├── mac_menu.sh           # interactive menu and `mhk` command router
│   └── lib/
│       ├── schema.sql        # the database
│       ├── analysis.sql      # every metric, verdict and check
│       ├── db.sh config.sh procs.sh power.sh scan.sh tabs.sh
├── helpers/mhk-probe.c       # process probe (memory, CPU, energy via libproc)
├── ui/dashboard.html         # dashboard template
├── personas/                 # engineer / plaintext / girlypop shortcuts
├── install/                  # installer and four launchd plists
├── tests/test_db.sh          # importer, analysis, collectors, report, end-to-end logger
└── docs/                     # V2_PLAN.md, PRODUCT.md, screenshots
```

### Tests

```bash
bash tests/test_db.sh
```

Runs in a throwaway home folder and never touches `~/.mac-healthkit`. It covers the importer, every analysis check against fixed sample data, the collectors, the report and an end-to-end run of the real logger under the same `/bin/bash` launchd uses.

---

## License

GPL-3.0. Free to use, modify and redistribute. You may **not** incorporate this into a proprietary or paid product without releasing your modifications under the same license. See [LICENSE](LICENSE) for the full text.
