#!/usr/bin/env bash
# Install/refresh the work-journal launchd agents (hourly, catchup, weekly, monthly) by
# rendering the *.plist.tmpl files for THIS machine — home dir, repo path, bash binary,
# journal data dir, and label prefix. Idempotent: re-run any time (e.g. after the repo moves).
#
# Overridable via env: JOURNAL_LABEL_PREFIX (default com.work-journal),
#                      WORK_JOURNAL_DIR    (default $HOME/work-journal).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
LA="$HOME/Library/LaunchAgents"
PREFIX="${JOURNAL_LABEL_PREFIX:-com.work-journal}"
JDIR="${WORK_JOURNAL_DIR:-$HOME/work-journal}"
BASH_BIN="$(command -v bash)"
mkdir -p "$LA" "$JDIR/logs"

# Boot out legacy labels from the pre-portable layout (one-time migration; harmless if absent).
for legacy in daily hourly catchup weekly monthly; do
  launchctl bootout "gui/$(id -u)/com.johans-iom.work-journal.$legacy" 2>/dev/null || true
  rm -f "$LA/com.johans-iom.work-journal.$legacy.plist"
done

render() {  # $1 = agent name (matches launchd/<name>.plist.tmpl)
  sed -e "s|@@BASH@@|$BASH_BIN|g" -e "s|@@REPO@@|$REPO|g" -e "s|@@HOME@@|$HOME|g" \
      -e "s|@@JDIR@@|$JDIR|g" -e "s|@@PREFIX@@|$PREFIX|g" "$HERE/$1.plist.tmpl"
}

for p in hourly catchup weekly monthly; do
  label="$PREFIX.$p"
  render "$p" > "$LA/$label.plist"
  launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$LA/$label.plist"
  echo "loaded $label"
done

echo "--- active work-journal agents ---"
launchctl list | grep -i 'work-journal' || echo "(none listed — check logs)"
