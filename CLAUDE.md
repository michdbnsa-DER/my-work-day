# CLAUDE.md — work-journal

Repo-specific context for Claude Code sessions. Human-facing onboarding/usage lives in
[README.md](README.md); this file is the stuff that isn't obvious from the code and would
otherwise cost a future session time to rediscover.

## What it is

Reads ActivityWatch (`localhost:5600`, read-only) and synthesises a layered work journal —
hourly→`raw/`, daily→`daily/`, weekly→`weekly/`, monthly→`monthly/` — with `claude -p` on a
schedule. macOS runs `bin/journal.sh` under launchd; Windows runs `bin/journal.ps1` under Task
Scheduler; `bin/aw-summary.py` is the shared aggregator. Full tier/cadence table is in the README.

## Invariants — keep these true

1. **Two engines, one behaviour.** `journal.sh` (bash) and `journal.ps1` (PowerShell) must stay
   behaviourally identical — change one, change the other. They duplicate the four prompts and the
   dispatch logic deliberately. Cross-cutting *data* logic belongs in the shared `aw-summary.py`,
   not in one engine.
2. **One LLM chokepoint.** All model calls go through `gen()` / `Invoke-Gen`. The backend is
   swappable (Claude today, possibly Ollama later) — never scatter `claude` invocations elsewhere.
3. **Code repo ≠ data repo.** *This* repo is code-only and public/shareable. Journal output lives
   in `$WORK_JOURNAL_DIR` (default `~/work-journal`), which is optionally its own **private**
   `work-journal-data` repo. **Never commit journal content into this repo.**
4. **`daily` reads ActivityWatch directly** (so it's backfillable for any past date); `raw` is the
   incremental hourly log. Don't make `daily` depend on `raw` having fired.
5. **Every generated file carries the `_Updated … · model:_` stamp.** Keep it.
6. **Per-device namespacing.** `daily`/`weekly`/`monthly` are written under a `<device>/` subdir
   (hostname slug, override `JOURNAL_DEVICE`) so multiple machines share one `work-journal-data`
   repo without colliding on a date's filename; each machine's weekly/monthly roll up only *its
   own* dailies. `raw/` stays flat (local-only, gitignored). See the multi-machine gotcha.

## Gotchas (these actually bit us)

- **`.gitignore` has no inline comments.** A pattern like `raw/  # note` matches nothing — comments
  must be on their own lines. This shipped a real bug (raw/ got committed) before it was caught.
- **`journal.sh` uses BSD `date -v`** (macOS-only). Do not copy those flags anywhere that must run
  under GNU date / Git Bash. The PowerShell engine uses native `Get-Date` instead.
- **launchd runs scripts fresh from disk each fire.** Editing `journal.sh` is live immediately;
  you only re-run `launchd/install.sh` when the *plists/templates* change.
- **Unattended push uses `gh` as the git credential helper** — SSH/port-22 is firewalled in this
  environment, so the data repo is HTTPS and sets `credential.helper ""` then
  `!gh auth git-credential` (stops GCM popping a GUI prompt that would hang under launchd).
- **`for … [ -f ] && cat; done | run_roll` must end each iteration on exit 0** (the trailing
  `|| true`). With `set -o pipefail`, a missing daily / unmatched month glob makes the loop's last
  command exit 1, the pipeline returns 1, and `run_weekly`/`run_monthly` returns 1 — which, as the
  last command in catchup's `[ -f … ] || run_monthly`, trips `set -e` and **silently skips
  `sync_repo`**. Symptom: generation logs look normal but there's no `sync: pushed` line, so the
  backup quietly stops pushing for any whole month whose *prior* month has no dailies. Bit us; the
  PowerShell engine builds a string buffer instead of a pipeline, so it's immune.
- **Windows monthly rides the catchup backstop** — `New-ScheduledTaskTrigger` can't do "1st of
  month". By design, not an omission.
- **Multi-machine sync = per-device dirs + rebase, never `reset --soft`.** `sync` does `commit →
  fetch → rebase origin/main → push`, and `setup_backup` adopts an existing remote the same way
  (commit local, then rebase onto `origin/main`). Do NOT adopt via `reset --soft origin/main` +
  `add -A`: the adopting machine's worktree lacks the *other* machines' files, so the commit
  records them as deletions and wipes them on push. Caught by a two-machine sim, invisible in
  review. Per-device paths mean the rebase never actually conflicts.
- **Labels are generic** (`com.work-journal.*`); `install.sh` migrates the legacy
  `com.johans-iom.*` agents. Don't reintroduce a personal label prefix.

## Conventions

- bash: `#!/usr/bin/env bash`, `set -euo pipefail`, errexit-safe guards
  (`cmd || { echo …; return 0; }`, `if ! cmd; then …`).
- Tool paths are discovered (`command -v` / `Get-Command`) and env-overridable
  (`WORK_JOURNAL_DIR`, `CLAUDE_BIN`, `JOURNAL_PYTHON`, `JOURNAL_LABEL_PREFIX`, `JOURNAL_DEVICE`).
- **Best-effort everywhere.** A claude/push/AW failure logs one line and exits clean — it must
  never abort a scheduled run.
- Output is terse and ops-framed. Prompts force "no preamble, no sign-off"; an awk (bash) / line
  strip (PS) then removes the trailing animal-emoji sign-off the global instructions inject.

## Verifying changes (cheap signals first)

- `bash -n <script>` · `python3 -m py_compile bin/aw-summary.py`.
- PowerShell parses without a Windows host: `pwsh` → `[Parser]::ParseFile(...)` AST check.
- **macOS end-to-end is free** — the catchup agent runs at login; read
  `~/work-journal/logs/catchup.log` instead of spending model calls to "confirm it works".
- `aw-summary.py` is read-only and safe to run live: `python3 bin/aw-summary.py 60` / `--day DATE`.
- **Windows can only be truly smoke-tested on a real Windows host** — the `.ps1` parses clean on
  macOS but `ScheduledTasks`/`winget` don't exist there.

## Don't

- Don't re-run heavy verification when the catchup log already shows green.
- Don't commit journal data into this repo.
- Don't let the two engines drift.
