# 📓 work-journal

> Your work, auto-journaled. [ActivityWatch](https://activitywatch.net/) → a Claude-written log of what you *actually* did — every day, week, and month.

It answers "what did I get done this week?" without you writing anything down. A local activity
tracker already knows which apps, windows, sites, and terminals you touched; this turns that raw
signal into a terse, evidence-backed work log on a schedule. Summaries are plain markdown, the
data stays on your machine, and the whole thing runs unattended on **macOS and Windows**.

- 🗓️ **Layered summaries** — hourly running log → daily → weekly → monthly, each distilled from the one below.
- 🔒 **Local & private** — no new data collection; reads ActivityWatch on `localhost`, writes markdown you own.
- ♻️ **Resilient** — reads ActivityWatch directly, so it backfills any day the machine was asleep or off.
- ☁️ **Optional cloud backup** — mirror the journal to a *private* GitHub repo, reachable anywhere.
- 🖥️ **Cross-platform** — launchd on macOS, Task Scheduler on Windows, one shared Python core.
- 🔌 **Pluggable backend** — Claude by default; the LLM call is one function, swap in a local model if you like.

```
                  ┌─ hourly :00 ──▶  raw/<date>.md                  live running log   (Sonnet)
 ActivityWatch ───┼─ daily ───────▶  daily/<device>/<date>.md       per-hour → top 10  (Sonnet)
   (localhost)    ├─ weekly ──────▶  weekly/<device>/<ISO-week>.md  the week's top 10  (Opus)
                  └─ monthly ─────▶  monthly/<device>/<YYYY-MM>.md   month's themes     (Opus)
```

---

## Quick start

**Clone and run one script for your OS.** Both are idempotent — safe to re-run any time.

```sh
# macOS
./setup-macos.sh                 # local-only journal
./setup-macos.sh --with-backup   # …also create a private cloud-backup repo on your GitHub

# Windows (PowerShell)
powershell -ExecutionPolicy Bypass -File setup-windows.ps1
powershell -ExecutionPolicy Bypass -File setup-windows.ps1 -WithBackup
```

The script installs ActivityWatch + Python, wires up the scheduler, creates `~/work-journal/`,
and (with the backup flag) provisions a private `work-journal-data` repo on *your* GitHub
account. On macOS, grant ActivityWatch the permissions it asks for on first launch.

> [!IMPORTANT]
> **Summaries need an LLM backend.** [Claude Code](https://claude.com/claude-code) — `claude` on
> your `PATH`, logged in, with Sonnet/Opus access — is the preferred default, but it is **not**
> installed for you (it needs your own account). It's the one manual prerequisite: without it the
> schedules still run, they just produce empty summaries until a backend is available. See
> [Configuration](#configuration) to point it at a local model instead.

## How it works

Four tiers, each summarising a longer window than the last:

| Tier | Reads | Writes | Model | When |
|------|-------|--------|-------|------|
| **hourly** | last 60 min of ActivityWatch | `raw/<date>.md` (append) | Sonnet | top of every hour |
| **daily** | the whole day, **direct from ActivityWatch** | `daily/<device>/<date>.md` | Sonnet | login + midnight |
| **weekly** | this device's `daily/<device>/*.md` | `weekly/<device>/<ISO-week>.md` | Opus | Fri 17:30 |
| **monthly** | this device's `daily/<device>/*.md` | `monthly/<device>/<YYYY-MM>.md` | Opus | 1st, 09:30¹ |

Every generated file carries an `_Updated <time> · model: <model>_` stamp; the hourly log stamps
each block with `## HH:MM · <model>`.

**Why it survives a laptop.** The daily summary reads ActivityWatch *directly* for the whole day
(AW keeps its data locally), so it never depends on the hourly job having fired and can be
regenerated for any past date. A **catchup** job runs at login and at midnight — at midnight it
finalises the day that just ended (so late-night work is captured), and on every run it backfills
missing recent days, refreshes today, and ensures the current week/month exist. A machine that was
asleep or off simply catches up the next time it's on.

> ¹ On Windows, Task Scheduler can't express "1st of the month", so the monthly summary is
> produced by the catchup job's month-end backstop (which runs daily) instead of a dedicated
> trigger — same result, up to a day's latency at rollover.

**Cloud backup (optional).** With `--with-backup`, `~/work-journal/` becomes its own **private**
git repo (`work-journal-data`). After the daily, weekly, monthly, and catchup runs finalise their
files they `git add -A` + commit + push, so the journal is always mirrored to GitHub. The push is
best-effort — offline runs just ride up on the next successful one. Only `daily/`, `weekly/`, and
`monthly/` are tracked; `raw/` and `logs/` stay local. Pushes go over HTTPS using your `gh`
credential token — no keys stored in the repo.

**Multiple machines, one repo.** Run the journal on several machines (e.g. a Mac and a Windows
box) all backing up to the same `work-journal-data` repo. Each writes under its own
`daily/<device>/…` subdir — `<device>` is a hostname slug, override with `JOURNAL_DEVICE` — so two
machines never collide on a date's filename, and each machine's weekly/monthly roll up only *its
own* days. The sync rebases on the latest remote before pushing, so concurrent machines reconcile
automatically instead of rejecting each other.

## Usage

The setup script wires the schedules for you. To run a tier by hand (e.g. to backfill):

```sh
bin/journal.sh daily             # today, direct from ActivityWatch
bin/journal.sh daily 2026-06-13  # backfill any past day
bin/journal.sh weekly            # this ISO week
bin/journal.sh monthly           # this month  (or: monthly prev | monthly 2026-05)
bin/journal.sh catchup           # backfill recent days + refresh today + ensure week/month
bin/journal.sh rebuild           # rebuild today's hourly log, one block per active hour
```

On Windows, use `bin/journal.ps1` with the same subcommands. Inspect raw activity any time with
the read-only aggregator: `python3 bin/aw-summary.py 60` (last hour) or `--day 2026-06-13`.

```sh
launchd/install.sh                       # (re)install / refresh the macOS schedules
tail -f ~/work-journal/logs/catchup.log  # follow the logs
```

## Configuration

Environment variables (read by the engines and the installers):

| Variable | Default | Purpose |
|----------|---------|---------|
| `WORK_JOURNAL_DIR` | `~/work-journal` | Where journal data is written |
| `JOURNAL_DEVICE` | hostname slug | Per-device subdir under `daily/`,`weekly/`,`monthly/` so machines share one backup repo |
| `CLAUDE_BIN` | first `claude` on `PATH` | The summary-backend command |
| `JOURNAL_PYTHON` | first `python3` on `PATH` | Python used for `aw-summary.py` |
| `JOURNAL_LABEL_PREFIX` | `com.work-journal` | launchd label prefix (macOS) |

- **Models** — Sonnet for hourly/daily, Opus for weekly/monthly. Change them in the `gen` /
  `Invoke-Gen` function in `bin/journal.sh` / `bin/journal.ps1`.
- **Swapping the backend** — the LLM call lives in that single `gen` / `Invoke-Gen` function. To
  use a local model (e.g. Ollama) instead of Claude, repoint that one function; nothing else
  knows or cares which backend produced the text.
- **Richer signal (optional)** — install the ActivityWatch **browser extension** to capture web
  pages, and **`aw-watcher-tmux`** to capture terminal work (macOS/Linux). Both are one-time
  manual add-ons; window + AFK tracking works out of the box.

## Project layout

| Path | What |
|------|------|
| `setup-macos.sh`, `setup-windows.ps1` | One-shot, idempotent onboarding (clone & run) |
| `bin/aw-summary.py` | Read-only ActivityWatch aggregator (shared, cross-platform) |
| `bin/journal.sh` | **macOS** engine — the dispatcher (`hourly`/`daily`/`weekly`/`monthly`/`catchup`/`rebuild`) |
| `bin/journal.ps1` | **Windows** engine — native PowerShell mirror of `journal.sh` |
| `launchd/*.plist.tmpl` | macOS schedule templates, rendered per-machine at install |
| `launchd/install.sh` | Renders the templates and (re)installs the launchd agents |

## Troubleshooting

| Symptom | Likely cause / fix |
|---------|--------------------|
| Files appear but summaries are empty | No backend — install Claude Code and run `claude login` (or set `CLAUDE_BIN`). |
| `daily` says "no AW activity" | ActivityWatch isn't running, or that day has no active time. Check `localhost:5600`. |
| macOS: window titles are blank | Grant ActivityWatch **Accessibility** + **Screen Recording** in System Settings; relaunch AW. |
| Windows: "Access Denied" registering tasks | Re-run the setup script from an **elevated** PowerShell. |
| Backup not pushing | `gh` missing or not authenticated — `gh auth login`, then re-run setup with the backup flag. |

Logs live in `~/work-journal/logs/` (macOS) or the Task Scheduler history (Windows).

## Privacy

work-journal collects **nothing new** — ActivityWatch already runs locally and holds the signal.
Summaries are plain markdown under `WORK_JOURNAL_DIR` and never leave your machine unless you opt
into the backup, which targets a **private** repo on your own account. This code repository
contains no journal data.
