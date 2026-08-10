# mac-healthkit

> A free, open-source Mac health toolkit for Apple Silicon — no subscriptions, no cloud, no dependencies.

Does what **iStatMenus**, **CleanMyMac**, and **Sensei** charge $10–$40/year for, using only tools your Mac already ships with.

![Engineer mode health check](docs/screenshots/engineer-1.png)
![Engineer mode — AT A GLANCE and suggested actions](docs/screenshots/engineer-4.png)


---

## New to this? Start here

Never used Terminal before? No problem. This takes about 2 minutes.

**Step 1 — Check your Mac**

Click the Apple logo () in the top-left corner → **About This Mac**. You need an Apple Silicon Mac (M1, M2, M3, M4, or M5 chip). If it says Intel, this tool isn't for you.

**Step 2 — Open Terminal**

Press `Cmd + Space`, type `Terminal`, hit Enter. A black (or white) window will open. That's Terminal — it's just a text interface to your Mac, it can't break anything by itself.

**Step 3 — Install**

Paste this into Terminal and hit Enter:

```bash
git clone https://github.com/lsuryatej/mac-healthkit.git && cd mac-healthkit && bash install/install.sh
```

It will print a few lines confirming setup. No passwords required, nothing is sent anywhere.

**Step 4 — Run it**

From now on, just type this anywhere in Terminal:

```bash
mhk
```

A menu will appear. Pick your output style, follow the prompts. That's it.

**Step 5 — Weekly check-in**

After a day or two, run `mhk` again and choose **Weekly trend report** from the menu to see how your Mac has been performing over time.

> **Troubleshooting:** If Terminal says `command not found: mhk`, macOS prevented writing to `/usr/local/bin` without admin rights. Fix it with `sudo bash install/install.sh` or run `bash scripts/mac_menu.sh` directly.

---

## What it does

- **Automatic Sunday report** — every Sunday at 7 pm a full weekly report generates itself, notifies you, and opens on screen. Zero clicks.
- **On-demand health check** — CPU load, memory pressure, swap, GPU, thermal, battery, top processes, known app culprits, and suggested fixes in one report
- **Three output modes** — raw engineer data, plain English, or Girly Pop 🎀 (creative-tool-aware, zero jargon)
- **Background logger** — silently appends one CSV row every 5 minutes via launchd (load, memory, swap, GPU, thermal, battery health and cycles, disk free, power source, memory-pressure level)
- **Weekly trend report** — last 7 days by default (`--all` for full history), including incidents fired by the watcher and overnight-activity detection ("awake 6 of 8 nights — looks like media playback")
- **Disk growth check** — auto-snapshots `~/Library` weekly, diffs against the last snapshot, flags what's eating space, suggests fix commands
- **Native notifications** — alerts on threshold breaches without any notification library or menu bar app; every alert is also logged to an incidents file
- **Doctor** — self-check that verifies the agents are loaded, the log is fresh, and the data is clean (runs automatically inside every Sunday report)
- **Interactive menu** — a guided questionnaire so you don't have to memorise any flags

---

## Requirements

- Apple Silicon (M1 / M2 / M3 / M4 / M5)
- macOS 14 Sonoma, macOS 15 Sequoia, or macOS 26 Tahoe
- Nothing else — no Homebrew, no Python, no npm

> **Intel Macs:** most scripts will run, but metrics are tuned for Apple Silicon and results are untested on Intel.

---

## Install

```bash
git clone https://github.com/lsuryatej/mac-healthkit.git
cd mac-healthkit
bash install/install.sh
```

The installer:
- Makes all scripts executable
- Installs the `mhk` command to `/usr/local/bin/` (if permission fails, run `sudo bash install/install.sh`)
- Copies three launchd plists to `~/Library/LaunchAgents/`
- Loads the background logger (every 5 min), watcher (every 10 min), and weekly report generator (Sundays 7 pm)
- Creates `~/.mac-healthkit/logs/`, `~/.mac-healthkit/snapshots/`, and `~/.mac-healthkit/reports/`

---

## Quick start

```bash
mhk
```

The interactive menu detects your current setup (power source, display count, whether you just woke the machine), asks how you want to see output, runs the check, and offers follow-up actions — no flags needed.

---

## Running scripts directly

```bash
# Full health check (picks up a persona flag)
bash scripts/mac_check.sh
bash scripts/mac_check.sh --persona engineer
bash scripts/mac_check.sh --persona plaintext
bash scripts/mac_check.sh --persona girlypop

# Persona shortcuts
bash personas/engineer.sh
bash personas/plaintext.sh
bash personas/girlypop.sh

# Weekly trend report (requires at least a few hours of logged data)
bash scripts/mac_weekly_report.sh

# Disk growth diff
bash scripts/mac_disk_diff.sh
```

---

## The three output modes

### Engineer
Raw numbers, PIDs, exact MB, process paths. Status labels like `▶ nominal` / `▶ CRITICAL`. Kill commands ready to copy-paste. Assumes you know what you're looking at.

### Plain English
Traffic-light emojis (🟢 🟡 🔴), plain sentences, rounded numbers. "Your Mac is working very hard right now" instead of load averages. Suggests specific actions without assuming Terminal fluency.

### Girly Pop 🎀

![Girlypop mode](docs/screenshots/girlypop-1.png)
![Girlypop mode — suggested actions](docs/screenshots/girlypop-4.png)

Built for designers and creative professionals. Detects if Photoshop, After Effects, Figma, Premiere, or Lightroom is running and tailors the output to those tools specifically. Friendly slang, emoji indicators, zero jargon. High RAM? *"bestie your Mac is holding onto everything like it has abandonment issues."*

---

## Context-aware adjustments

Before running, the toolkit reads your current setup and adjusts thresholds accordingly:

| Context | What changes |
|---|---|
| On battery | Battery warnings trigger earlier |
| Multiple external displays | GPU "active" threshold scales up (each display costs GPU budget) |
| Just woken from sleep | A notice appears; metrics may be temporarily spiked |
| Video call active (Zoom / Teams / Meet) | Noted in the header so you know why CPU is elevated |

---

## What the health check covers

| Section | What's measured |
|---|---|
| CPU | Load averages (1m / 5m / 15m), top CPU process |
| Memory | Free %, swap used, swap events, compressed pages, top memory process |
| GPU | Utilisation % via ioreg, context-adjusted thresholds |
| Thermal | kern.thermalevel — whether the machine is throttling |
| Battery | Charge %, battery health %, charge cycle awareness |
| Processes | Energy impact ranking via `top`, background agents |
| Known culprits | Per-app detection (see table below) |
| Suggested actions | Only shown when something actually needs attention |

### Known culprit detection

| App / Process | What's detected | Suggested fix |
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

## Background logger + automatic weekly report

```
launchd (every 5 min)
  └─▶ mac_logger.sh
        ├─▶ appends one row to ~/.mac-healthkit/logs/health.csv
        └─▶ takes a ~/Library disk snapshot once a week

launchd (every 10 min)
  └─▶ mac_watch.sh
        ├─▶ macOS notification on threshold breach
        └─▶ appends the incident to ~/.mac-healthkit/logs/events.csv

launchd (Sundays 19:00)
  └─▶ mac_report_gen.sh
        ├─▶ doctor self-check + 7-day trends + disk growth diff
        ├─▶ saves ~/.mac-healthkit/reports/weekly_YYYY-MM-DD.txt (keeps 12)
        └─▶ notifies you and opens the report

You (any time)
  └─▶ mhk  →  live check, trends, disk diff, doctor, latest report
```

![Weekly trend report](docs/screenshots/weekly-1.png)

The weekly report shows:
- Average and peak load averages for the period
- Memory pressure distribution (% of time healthy / warning / critical)
- Top CPU offenders by frequency
- Worst memory events with timestamps
- Swap usage, GPU, thermal, and battery health history
- Disk free space trend
- Incidents — every alert the watcher fired, counted by type
- Overnight activity — nights the Mac stayed awake past midnight, and which process kept it busy (catches the "fell asleep to YouTube" pattern)

If the Mac is asleep at report time, launchd generates it on next wake. Set `auto_open=0` in `~/.mac-healthkit/config` to get just the notification without the report popping open.

Log rotation kicks in at 50 MB — `health.csv` is moved to `health.csv.1` and a fresh file starts. The logger also self-heals the CSV header after schema upgrades, so reports never silently lose sections.

---

## Native notifications (no app required)

`mac_watch.sh` runs every 10 minutes via launchd and fires macOS notifications when:

| Condition | Alert |
|---|---|
| Load avg (1m) > 6 | Top process name |
| Free memory < 15% | Top memory process |
| Thermal throttling | Level + top CPU process |
| Battery < 10% (on battery) | Charge remaining |
| Any process > 3 GB RAM | Process name + kill command |
| WebKit tabs > 800 MB | One rolled-up alert: tab count + total MB |

The same alert won't fire again for 30 minutes (debounced via `~/.mac-healthkit/watch_state.txt`), and every fired alert is recorded in `~/.mac-healthkit/logs/events.csv` so the weekly report can show an incident history.

---

## Comparison with paid tools

| Feature | mac-healthkit | iStatMenus ($10/yr) | CleanMyMac ($40/yr) | Sensei ($29/yr) |
|---|---|---|---|---|
| CPU / memory / GPU stats | ✅ | ✅ | ✅ | ✅ |
| Named process breakdown | ✅ | ✅ | ⚠️ basic | ✅ |
| Known app culprit detection | ✅ | ❌ | ❌ | ❌ |
| Background CSV logging | ✅ | ❌ | ❌ | ❌ |
| Weekly trend report | ✅ | ❌ | ❌ | ❌ |
| Disk growth diff | ✅ | ❌ | ✅ | ⚠️ basic |
| Native notifications | ✅ | ✅ | ❌ | ❌ |
| Multiple output personas | ✅ | ❌ | ❌ | ❌ |
| Interactive menu | ✅ | ❌ | ❌ | ❌ |
| Zero install / no dependencies | ✅ | ❌ | ❌ | ❌ |
| Open source | ✅ GPL-3.0 | ❌ | ❌ | ❌ |
| Price | **Free** | $10/yr | $40/yr | $29/yr |

> Paid tool comparisons are based on publicly documented features as of early 2026. If anything here is inaccurate, open an issue.

---

## Uninstall

```bash
bash install/install.sh --uninstall
```

Unloads the launchd agents and removes the plists. Your log data is left untouched. To remove everything:

```bash
rm -rf ~/.mac-healthkit
```

---

## Project layout

```
mac-healthkit/
├── scripts/
│   ├── mac_check.sh          # on-demand health diagnostic
│   ├── mac_logger.sh         # background CSV logger + weekly disk snapshot (launchd)
│   ├── mac_watch.sh          # threshold watcher + notifications + incident log (launchd)
│   ├── mac_weekly_report.sh  # trend report (last 7 days by default, --all for history)
│   ├── mac_report_gen.sh     # Sunday auto-report: doctor + trends + disk diff (launchd)
│   ├── mac_doctor.sh         # pipeline self-check
│   ├── mac_disk_diff.sh      # ~/Library growth diff
│   └── mac_menu.sh           # interactive menu
├── personas/
│   ├── engineer.sh           # shortcut → mac_check.sh --persona engineer
│   ├── plaintext.sh          # shortcut → mac_check.sh --persona plaintext
│   └── girlypop.sh           # shortcut → mac_check.sh --persona girlypop
└── install/
    ├── install.sh
    ├── com.machealthkit.logger.plist
    ├── com.machealthkit.watch.plist
    └── com.machealthkit.report.plist
```

---

## License

GPL-3.0. Free to use, modify, and redistribute. You may **not** incorporate this into a proprietary or paid product without releasing your modifications under the same license. See [LICENSE](LICENSE) for the full text.
