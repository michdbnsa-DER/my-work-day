#!/usr/bin/env bash
# work-journal onboarding — macOS. Idempotent: re-run any time.
# Installs ActivityWatch + Python, wires the launchd schedules, creates the journal data dir,
# and (optionally) a private cloud-backup repo.
#
#   ./setup-macos.sh                 # local-only journal
#   ./setup-macos.sh --with-backup   # also create a private work-journal-data repo on your GitHub
#
# Claude Code is the preferred summary backend but is NOT installed here (it needs your own
# account/login); the script checks for it and continues either way.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JDIR="${WORK_JOURNAL_DIR:-$HOME/work-journal}"
WITH_BACKUP=0
for a in "$@"; do [ "$a" = "--with-backup" ] && WITH_BACKUP=1; done

say()  { printf '\n\033[1m▶ %s\033[0m\n' "$1"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
warn() { printf '  \033[33m⚠\033[0m %s\n' "$1"; }

setup_backup() {
  command -v gh >/dev/null || { warn "gh (GitHub CLI) not found — skipping backup. Install gh, run 'gh auth login', then re-run with --with-backup."; return 0; }
  gh auth status >/dev/null 2>&1 || { warn "gh not authenticated — run 'gh auth login', then re-run with --with-backup."; return 0; }
  if git -C "$JDIR" rev-parse --git-dir >/dev/null 2>&1; then ok "data dir is already a git repo — leaving it as-is"; return 0; fi

  local login; login="$(gh api user --jq .login)"
  # NOTE: .gitignore does NOT support inline comments — patterns must be on their own lines.
  cat > "$JDIR/.gitignore" <<'EOF'
# Private journal-data backup. Tracks daily/ weekly/ monthly/ only.
# raw/  = ephemeral hourly scratch log, distilled into daily/ (not backed up)
# logs/ = scheduler stdout/stderr, operational noise
raw/
logs/
.DS_Store
EOF
  git -C "$JDIR" init -b main >/dev/null
  # unattended-safe credential helper: clear inherited helpers (GCM can pop a GUI prompt that
  # hangs under launchd), use the gh token only.
  git -C "$JDIR" config credential.helper ""
  git -C "$JDIR" config --add credential.helper '!gh auth git-credential'
  [ -n "$(git config --global user.name  2>/dev/null)" ] || git -C "$JDIR" config user.name  "$login"
  [ -n "$(git config --global user.email 2>/dev/null)" ] || git -C "$JDIR" config user.email "$login@users.noreply.github.com"
  gh repo view "$login/work-journal-data" >/dev/null 2>&1 || gh repo create "$login/work-journal-data" --private >/dev/null
  git -C "$JDIR" remote add origin "https://github.com/$login/work-journal-data.git" 2>/dev/null || true
  git -C "$JDIR" add -A
  git -C "$JDIR" commit -q -m "journal sync ($(hostname -s 2>/dev/null || hostname)) $(date '+%Y-%m-%d %H:%M')" || true
  # If the repo already has history (another machine set it up), replay our commit onto it so all
  # machines share one history; per-device subdirs (daily/<device>/…) mean our files never collide
  # with theirs. A fresh init that ignored the remote would create an unrelated history.
  if git -C "$JDIR" fetch -q origin 2>/dev/null && git -C "$JDIR" rev-parse --verify -q origin/main >/dev/null 2>&1; then
    git -C "$JDIR" rebase -q origin/main 2>/dev/null || { git -C "$JDIR" rebase --abort 2>/dev/null || true; warn "could not merge existing work-journal-data history — resolve manually, then re-run."; return 0; }
  fi
  git -C "$JDIR" push -u origin main || { warn "initial push failed — check gh auth/network; the next scheduled sync will retry."; return 0; }
  ok "backed up to https://github.com/$login/work-journal-data (private)"
}

say "Checking prerequisites"
command -v git >/dev/null || { echo "git is required. Install the Xcode CLT: xcode-select --install"; exit 1; }
ok "git"
if ! command -v brew >/dev/null; then
  echo "Homebrew is required to install ActivityWatch + Python."
  echo "Install it (official): https://brew.sh — then re-run this script."
  exit 1
fi
ok "brew"

say "ActivityWatch"
if [ -d "/Applications/ActivityWatch.app" ] || brew list --cask activitywatch >/dev/null 2>&1; then
  ok "already installed"
else
  brew install --cask activitywatch
  ok "installed"
fi

say "Python 3"
if command -v python3 >/dev/null; then ok "$(python3 --version)"; else brew install python3; ok "installed"; fi

say "Claude CLI (summary backend — preferred, not required)"
if command -v claude >/dev/null; then
  ok "claude found"
else
  warn "claude not found. Schedules will install, but summaries stay empty until a backend exists."
  warn "Install Claude Code + run 'claude login', or repoint the gen() function at another CLI (e.g. ollama)."
fi

say "Journal data directory"
mkdir -p "$JDIR"/{raw,daily,weekly,monthly,logs}
ok "$JDIR"

say "Launching ActivityWatch"
open -a ActivityWatch 2>/dev/null && ok "launched — grant Accessibility / Screen-Recording when AW prompts" \
  || warn "couldn't auto-launch; open ActivityWatch from Applications once and grant permissions."

say "Installing launchd schedules"
"$REPO/launchd/install.sh"

if [ "$WITH_BACKUP" = 0 ] && [ -t 0 ]; then
  printf '\nSet up a private cloud backup repo (work-journal-data) on your GitHub now? [y/N] '
  read -r ans || ans=N
  [[ "${ans:-N}" =~ ^[Yy]$ ]] && WITH_BACKUP=1
fi
[ "$WITH_BACKUP" = 1 ] && { say "Cloud backup (private work-journal-data repo)"; setup_backup; }

say "Done"
cat <<EOF
  Journal data: $JDIR
  Logs:         $JDIR/logs/    (tail -f catchup.log)
  Schedules:    hourly :00 · catchup login+midnight · weekly Fri 17:30 · monthly 1st 09:30

  Optional richer signal (see README):
    • Browser pages — install the ActivityWatch web-watcher browser extension.
    • Terminal work — install aw-watcher-tmux (tmux users).
EOF
