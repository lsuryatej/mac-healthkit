# mac-healthkit — Product context

## Register
product

## Users
The owner of one Apple Silicon Mac who wants to know, over weeks and months, how the machine is
holding up: battery wear, storage, memory, what keeps it awake, which app or tab misbehaves.
Technically comfortable (runs Terminal, uses several browsers and Electron apps, runs dev tools),
but reads the dashboard as a person checking a health app, not as an SRE watching graphs.

Typical moment: a few times a week, on the Mac itself, often on battery, a calm minute of reading.
Not a live monitor; it never needs to be left open.

## Product purpose
"Apple Health for your Mac." Longitudinal: months of history, trends, projections and a plain-English
verdict. It owns what live monitors structurally can't (they keep minutes of in-memory history).

## Tone
Plain English first, numbers second. Verdict-first: say what it means, then show the evidence.
Honest about uncertainty ("collecting data", "needs 6 weeks"), never alarmist, never scolding.
Suggestions are optional and specific; the tool never changes system settings itself.

## Anti-references
- iStat Menus / Vorssaint style live gauges, sparklines-everywhere, menu-bar readouts (the user already has Vorssaint).
- CleanMyMac scare UX: red badges, "your Mac is at risk", one-click "fix everything".
- Generic SaaS analytics: hero-metric tiles, identical card grids, gradient accents.
- Neon-on-black "hacker" monitor dashboards.

## Strategic principles
- Zero dependencies, fully offline, local data only. A single self-contained HTML file.
- The tool must cost almost nothing to run (≤ 10 s CPU per hour, no daemon).
- Every number on screen comes from the SQLite store via `mhk export`; nothing is invented in the UI.
