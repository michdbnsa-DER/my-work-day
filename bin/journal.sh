#!/usr/bin/env bash
# work-journal synthesis dispatcher.
#   hourly             append a synthesis block to raw/<today>.md   (live running log, best-effort)
#   daily [DATE]       synthesise daily/<DATE>.md DIRECTLY from ActivityWatch for that day
#   weekly             roll this ISO-week's daily/*.md into weekly/<week>.md
#   monthly [YM|prev]  roll a calendar month's daily/*.md into monthly/<YYYY-MM>.md
#   catchup            finalise yesterday + refresh today + backfill missing recent days + ensure weekly/monthly
#   rebuild [DATE]     rebuild raw/<DATE>.md as one block per active hour
#
# daily reads ActivityWatch directly (AW retains data locally), so it is inherently
# backfillable and does NOT depend on the hourly cron having fired — important on a laptop
# that sleeps / powers off. Journal data lives in $WORK_JOURNAL_DIR (default ~/work-journal).
set -euo pipefail
# launchd hands us a minimal PATH; prepend the usual tool locations (both brew prefixes,
# user-local bin) so python3/claude/git resolve regardless of whose machine this is.
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"   # scope claude's workspace to this repo (avoids scanning $HOME and tripping TCC)
PY="${JOURNAL_PYTHON:-$(command -v python3 || echo python3)}"
CLAUDE="${CLAUDE_BIN:-$(command -v claude || echo claude)}"
AW="$HERE/aw-summary.py"

DIR="${WORK_JOURNAL_DIR:-$HOME/work-journal}"
# Per-device namespacing: a shared work-journal-data repo holds each machine's summaries under its
# own subdir (daily/<device>/…) so two machines never collide on one date's filename, and git
# merges cleanly. Override the auto hostname slug with JOURNAL_DEVICE. raw/ is local-only
# (gitignored) so it stays flat — it never reaches the repo and can't collide.
slug() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9._-' '-' | sed 's/^-*//; s/-*$//'; }
DEVICE="${JOURNAL_DEVICE:-$(slug "$(hostname -s 2>/dev/null || hostname)")}"; [ -n "$DEVICE" ] || DEVICE="device"
RAW="$DIR/raw"; DAILY="$DIR/daily/$DEVICE"; WEEKLY="$DIR/weekly/$DEVICE"; MONTHLY="$DIR/monthly/$DEVICE"
mkdir -p "$RAW" "$DAILY" "$WEEKLY" "$MONTHLY"

# $1 model alias, $2 prompt; stdin piped through. Strip the trailing animal-emoji sign-off
# the global CLAUDE.md forces (append-system-prompt can't override it).
gen() {
  "$CLAUDE" -p --model "$1" --append-system-prompt 'Output only the requested journal content: no preamble, no sign-off.' "$2" \
    | awk '{l[NR]=$0} END{e=NR; while(e>0 && l[e] !~ /[A-Za-z0-9]/) e--; for(i=1;i<=e;i++) print l[i]}'
}

# metadata line for a generated file: when it was written and by which model. $1 = model alias.
stamp() { printf '_Updated %s · model: %s_' "$(date '+%Y-%m-%d %H:%M')" "$1"; }

HOURLY_PROMPT='You maintain a work-activity journal for a security engineer. Input is an ActivityWatch aggregate of one hour (time per app, window titles, browser domains/pages, terminal paths). Output 2-5 terse bullets of what they actually worked on — outcomes/activities, ops-framed. Drop noise (login windows, new tabs, Finder, idle). No preamble, no heading, just "- " bullets.'
DAILY_PROMPT='You maintain a work-activity journal for a security engineer. Input is per-hour ActivityWatch aggregates for one day (apps, window titles, browser domains/pages, terminal paths). Produce a daily summary: one short narrative line, then the up-to-10 most significant/bragworthy bullets — merge across the hours, order sensibly, keep evidence (repo, ticket, domain, tool). Drop noise. Ops-framed and terse. No preamble, and no title heading (the file already supplies one).'
WEEKLY_PROMPT='You maintain a work-activity journal for a security engineer. Input is the daily summaries for one week. Produce a weekly summary: the up-to-10 most significant accomplishments grouped sensibly (incidents, projects/changes, reviews, BAU). Terse and evidenceable. No preamble, and no title heading (the file already supplies one); group with ## sections.'
MONTHLY_PROMPT='You maintain a work-activity journal for a security engineer. Input is the daily summaries for one calendar month. Produce a monthly summary: a short narrative line, then the most significant accomplishments and recurring themes grouped sensibly (incidents, projects/changes, reviews, BAU). Terse and evidenceable. No preamble, and no title heading (the file already supplies one); group with ## sections.'

run_daily() {  # $1 = YYYY-MM-DD
  local d="$1" agg out
  agg="$("$PY" "$AW" --day "$d")" || { echo "[journal] no AW activity for $d; skip daily"; return 0; }
  out="$(printf '%s\n' "$agg" | gen sonnet "$DAILY_PROMPT")" || { echo "[journal] daily $d FAILED (claude)"; return 0; }
  printf '# Daily summary — %s\n%s\n\n%s\n' "$d" "$(stamp sonnet)" "$out" > "$DAILY/$d.md"
  echo "[journal] daily written: $DAILY/$d.md"
}

# Roll a set of dailies (piped in on stdin) into one Opus summary file.
#   $1 kind label (for log lines)  $2 title  $3 prompt  $4 output path
run_roll() {
  local kind="$1" title="$2" prompt="$3" out_path="$4" tmp out; tmp="$(mktemp)"; cat > "$tmp"
  [ -s "$tmp" ] || { echo "[journal] no dailies for $kind; skip"; rm -f "$tmp"; return 0; }
  out="$(gen opus "$prompt" < "$tmp")" || { echo "[journal] $kind FAILED (claude)"; rm -f "$tmp"; return 0; }
  printf '# %s\n%s\n\n%s\n' "$title" "$(stamp opus)" "$out" > "$out_path"
  rm -f "$tmp"; echo "[journal] $kind written: $out_path"
}

run_weekly() {
  local wk d; wk="$(date +%G-W%V)"
  # `|| true` per iteration: a missing file makes `[ -f ]` (the iteration's last command) exit 1,
  # which under `set -o pipefail` would make the whole pipeline — and this function — return 1,
  # tripping `set -e` in the caller and skipping sync_repo. Keep the left side of the pipe at 0.
  for i in 6 5 4 3 2 1 0; do d="$(date -v-"${i}"d +%F)"; [ -f "$DAILY/$d.md" ] && cat "$DAILY/$d.md" || true; done \
    | run_roll weekly "Weekly summary — $wk" "$WEEKLY_PROMPT" "$WEEKLY/$wk.md"
}

run_monthly() {  # $1 = YYYY-MM (default current month)
  local mo="${1:-$(date +%Y-%m)}" ff
  # `|| true`: an unmatched glob expands to the literal path, `[ -f ]` fails, and (as in run_weekly)
  # pipefail would propagate that 1 out of the function and trip `set -e`, skipping sync_repo.
  for ff in "$DAILY/$mo"-*.md; do [ -f "$ff" ] && cat "$ff" || true; done \
    | run_roll monthly "Monthly summary — $mo" "$MONTHLY_PROMPT" "$MONTHLY/$mo.md"
}

# Commit & push the journal-data repo if $DIR is one. daily/weekly/monthly are tracked;
# raw/ and logs/ are gitignored. Best-effort: a sync failure (offline, creds, GitHub down)
# logs and returns 0 so it can never break journal generation — unpushed days accumulate
# locally and ride up on the next successful sync (every commit is `git add -A`).
sync_repo() {
  git -C "$DIR" rev-parse --git-dir >/dev/null 2>&1 || return 0   # not a git repo: nothing to do
  git -C "$DIR" add -A || return 0
  if git -C "$DIR" diff --cached --quiet; then return 0; fi        # nothing changed
  if ! git -C "$DIR" commit -q -m "journal sync ($DEVICE) $(date '+%Y-%m-%d %H:%M')"; then
    echo "[journal] sync: commit failed"; return 0
  fi
  # Pull other machines' commits before pushing so concurrent machines don't reject each other.
  # Per-device paths mean the rebase never conflicts; if it somehow does, abort and let the next
  # run retry rather than wedging the working tree.
  if git -C "$DIR" fetch -q origin 2>/dev/null && git -C "$DIR" rev-parse --verify -q origin/main >/dev/null 2>&1; then
    if ! git -C "$DIR" rebase -q origin/main 2>/dev/null; then
      git -C "$DIR" rebase --abort 2>/dev/null || true
      echo "[journal] sync: rebase conflict; will retry next run"; return 0
    fi
  fi
  if ! git -C "$DIR" push -q; then
    echo "[journal] sync: push failed (will retry next run)"; return 0
  fi
  echo "[journal] sync: pushed"
}

case "${1:-}" in
  hourly)
    agg="$("$PY" "$AW" 60)" || { echo "[journal] no activity last hour; skip"; exit 0; }
    out="$(printf '%s\n' "$agg" | gen sonnet "$HOURLY_PROMPT")" || { echo "[journal] hourly FAILED (claude)"; exit 0; }
    f="$RAW/$(date +%F).md"
    [ -f "$f" ] || printf '# Raw hourly log — %s\n' "$(date +%F)" > "$f"
    printf '\n## %s · sonnet\n%s\n' "$(date '+%H:%M')" "$out" >> "$f"
    echo "[journal] hourly appended to $f"
    ;;
  daily)   run_daily "${2:-$(date +%F)}"; sync_repo ;;
  weekly)  run_weekly; sync_repo ;;
  monthly)  # $2 = YYYY-MM | prev | (empty = current month)
    case "${2:-}" in
      prev) m="$(date -v1d -v-1d +%Y-%m)" ;;   # robust previous calendar month
      "")   m="$(date +%Y-%m)" ;;
      *)    m="$2" ;;
    esac
    run_monthly "$m"
    sync_repo
    ;;
  rebuild)  # $2 = date (default today): rebuild raw/<date>.md as one Sonnet block per active hour
    d="${2:-$(date +%F)}"
    agg="$("$PY" "$AW" --day "$d")" || { echo "[journal] no AW activity for $d; nothing to rebuild"; exit 0; }
    f="$RAW/$d.md"; printf '# Raw hourly log — %s\n' "$d" > "$f"
    tmpd="$(mktemp -d)"
    printf '%s\n' "$agg" | awk -v t="$tmpd" '/^\[[0-9][0-9]:00\]/{h=substr($0,2,2);cur=t"/"h".txt"} cur{print >> cur}'
    for hf in "$tmpd"/*.txt; do
      [ -f "$hf" ] || continue
      out="$(gen sonnet "$HOURLY_PROMPT" < "$hf")" || continue
      printf '\n## %s:00 · sonnet\n%s\n' "$(basename "$hf" .txt)" "$out" >> "$f"
    done
    rm -rf "$tmpd"; echo "[journal] rebuilt $f ($(grep -c '^## ' "$f") hours)"
    ;;
  catchup)
    today="$(date +%F)"; yest="$(date -v-1d +%F)"
    # backfill any missing day from 7..2 days ago (oldest first); those are closed, so only if absent
    for i in 7 6 5 4 3 2; do
      d="$(date -v-"${i}"d +%F)"
      [ -f "$DAILY/$d.md" ] || run_daily "$d"
    done
    # ALWAYS (re)finalise yesterday — the midnight close-out. Forcing it (vs skip-if-exists)
    # completes a partial daily written while yesterday was still in progress, and covers a machine
    # that was off/asleep at 00:00 (the login run lands here and writes the prior day). Cheap Sonnet.
    run_daily "$yest"
    # refresh today unless its summary was written in the last hour (no-op at midnight: today is ~empty)
    [ -n "$(find "$DAILY/$today.md" -mmin -60 2>/dev/null)" ] || run_daily "$today"
    # ensure this week's weekly exists (lazy — definitive run is the Friday agent)
    wk="$(date +%G-W%V)"
    [ -f "$WEEKLY/$wk.md" ] || run_weekly
    # finalize last month if missing (laptop may have been off on the 1st)
    lastmo="$(date -v1d -v-1d +%Y-%m)"
    [ -f "$MONTHLY/$lastmo.md" ] || run_monthly "$lastmo"
    sync_repo   # one push sweeping every backfilled day + any weekly/monthly written above
    ;;
  *)
    echo "usage: journal.sh {hourly | daily [YYYY-MM-DD] | weekly | monthly [YYYY-MM|prev] | catchup | rebuild [YYYY-MM-DD]}" >&2; exit 1 ;;
esac
