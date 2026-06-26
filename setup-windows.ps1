<#
work-journal onboarding — Windows. Idempotent: re-run any time.
Installs ActivityWatch + Python (winget), registers the Task Scheduler jobs, creates the
journal data dir, and (optionally) a private cloud-backup repo.

  powershell -ExecutionPolicy Bypass -File setup-windows.ps1
  powershell -ExecutionPolicy Bypass -File setup-windows.ps1 -WithBackup

Claude Code is the preferred summary backend but is NOT installed here (it needs your own
account/login); the script checks for it and continues either way. Runs on Windows PowerShell 5.1.
#>
param([switch]$WithBackup)
$ErrorActionPreference = 'Continue'

$REPO = $PSScriptRoot
$JDIR = if ($env:WORK_JOURNAL_DIR) { $env:WORK_JOURNAL_DIR } else { Join-Path $env:USERPROFILE 'work-journal' }

function Say([string]$m)  { Write-Host "`n> $m" -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "  [ok] $m" -ForegroundColor Green }
function Warn([string]$m) { Write-Host "  [!] $m"  -ForegroundColor Yellow }

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
function Write-TextFile([string]$Path, [string]$Text) { [System.IO.File]::WriteAllText($Path, $Text, $Utf8NoBom) }

function Test-Winget([string]$Id) { winget list --id $Id -e --accept-source-agreements *> $null; return ($LASTEXITCODE -eq 0) }
function Ensure-Winget([string]$Id, [string]$Label) {
  if (Test-Winget $Id) { Ok "$Label already installed"; return }
  winget install --id $Id -e -s winget --silent --accept-package-agreements --accept-source-agreements
  if ($LASTEXITCODE -ne 0) { Warn "$Label install returned exit $LASTEXITCODE (may already be present)" } else { Ok "$Label installed" }
}

function Setup-Backup {
  if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { Warn "gh (GitHub CLI) not found — skipping backup. 'winget install -s winget GitHub.cli', 'gh auth login', then re-run with -WithBackup."; return }
  gh auth status *> $null
  if ($LASTEXITCODE -ne 0) { Warn "gh not authenticated — run 'gh auth login', then re-run with -WithBackup."; return }
  git -C $JDIR rev-parse --git-dir *> $null
  if ($LASTEXITCODE -eq 0) { Ok "data dir is already a git repo — leaving it as-is"; return }

  $login = (gh api user --jq .login).Trim()
  # NOTE: .gitignore does NOT support inline comments — patterns must be on their own lines.
  $gi = @"
# Private journal-data backup. Tracks daily/ weekly/ monthly/ only.
# raw/  = ephemeral hourly scratch log, distilled into daily/ (not backed up)
# logs/ = scheduler stdout/stderr, operational noise
raw/
logs/
.DS_Store
"@
  Write-TextFile (Join-Path $JDIR '.gitignore') $gi
  git -C $JDIR init -b main | Out-Null
  # unattended-safe credential helper: clear inherited helpers, use the gh token only.
  git -C $JDIR config credential.helper ""
  git -C $JDIR config --add credential.helper '!gh auth git-credential'
  if (-not (git config --global user.name))  { git -C $JDIR config user.name  $login }
  if (-not (git config --global user.email)) { git -C $JDIR config user.email "$login@users.noreply.github.com" }
  gh repo view "$login/work-journal-data" *> $null
  if ($LASTEXITCODE -ne 0) { gh repo create "$login/work-journal-data" --private | Out-Null }
  git -C $JDIR remote add origin "https://github.com/$login/work-journal-data.git" 2>$null
  git -C $JDIR add -A
  git -C $JDIR commit -q -m ("journal sync ({0}) {1}" -f $env:COMPUTERNAME, (Get-Date -Format 'yyyy-MM-dd HH:mm'))
  # If the repo already has history (another machine set it up), replay our commit onto it so all
  # machines share one history; per-device subdirs (daily\<device>\…) mean our files never collide
  # with theirs. A fresh init that ignored the remote would create an unrelated history.
  git -C $JDIR fetch -q origin *> $null
  git -C $JDIR rev-parse --verify -q origin/main *> $null
  if ($LASTEXITCODE -eq 0) {
    git -C $JDIR rebase -q origin/main *> $null
    if ($LASTEXITCODE -ne 0) { git -C $JDIR rebase --abort *> $null; Warn "could not merge existing work-journal-data history — resolve manually, then re-run."; return }
  }
  git -C $JDIR push -u origin main
  if ($LASTEXITCODE -ne 0) { Warn "initial push failed — check gh auth/network; the next scheduled sync will retry."; return }
  Ok "backed up to https://github.com/$login/work-journal-data (private)"
}

# --- 1. prerequisites ---
Say 'Checking prerequisites'
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Error "git is required (you used it to clone this). Install Git for Windows: https://git-scm.com/download/win"; exit 1 }
Ok 'git'
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { Write-Error "winget is required. Install 'App Installer' from the Microsoft Store, then re-run."; exit 1 }
Ok 'winget'

# --- 2. ActivityWatch + Python ---
Say 'ActivityWatch'
Ensure-Winget 'ActivityWatch.ActivityWatch' 'ActivityWatch'

Say 'Python 3'
# Non-negotiable dependency (like ActivityWatch). Don't gate on Get-Command python — Windows ships
# WindowsApps 'python'/'python3' alias STUBS that satisfy Get-Command but only open the Store, so a
# name check falsely reports "found" and skips the install. Ensure-Winget checks via 'winget list'
# (by package id), which the alias can't fool, and is idempotent.
Ensure-Winget 'Python.Python.3.12' 'Python'
Warn 'if Python was just installed, open a new terminal so it is on PATH (scheduled tasks pick it up at next logon).'

# --- 3. Claude (preferred, not required) ---
Say 'Claude CLI (summary backend — preferred, not required)'
if (Get-Command claude -ErrorAction SilentlyContinue) {
  Ok 'claude found'
} else {
  Warn 'claude not found. Tasks will register, but summaries stay empty until a backend exists.'
  Warn 'Install Claude Code + run "claude login", or repoint the Invoke-Gen function at another CLI (e.g. ollama).'
}

# --- 4. data dir ---
Say 'Journal data directory'
foreach ($d in @('raw','daily','weekly','monthly','logs')) { New-Item -ItemType Directory -Force -Path (Join-Path $JDIR $d) | Out-Null }
Ok $JDIR

# --- 5. Task Scheduler jobs (mirror the launchd triggers) ---
Say 'Registering Task Scheduler jobs'
$ps  = (Get-Command powershell.exe).Source
$eng = Join-Path $REPO 'bin\journal.ps1'
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)

function Reg-Task([string]$Name, [string]$Arg, $Trigger) {
  $action = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$eng`" $Arg" -WorkingDirectory $REPO
  Register-ScheduledTask -TaskName $Name -TaskPath '\work-journal\' -Action $action -Trigger $Trigger -Settings $settings -RunLevel Limited -Force | Out-Null
  Ok "task work-journal\$Name"
}

try {
  # -StartWhenAvailable makes a run missed while asleep fire on wake (mirrors launchd).
  Reg-Task 'hourly'        'hourly'  (New-ScheduledTaskTrigger -Once -At ([datetime]::Today) -RepetitionInterval (New-TimeSpan -Hours 1))
  Reg-Task 'catchup-logon' 'catchup' (New-ScheduledTaskTrigger -AtLogOn)
  # Midnight: finalise the day that just ended (captures late-night work). -StartWhenAvailable
  # plus the logon task mean a machine off at 00:00 still writes the prior day on next boot.
  Reg-Task 'catchup-daily' 'catchup' (New-ScheduledTaskTrigger -Daily -At '00:00')
  Reg-Task 'weekly'        'weekly'  (New-ScheduledTaskTrigger -Weekly -DaysOfWeek Friday -At '17:30')
  # Monthly: New-ScheduledTaskTrigger has no monthly option, so on Windows the monthly summary
  # is produced by the catchup task's "finalise last month if missing" backstop (runs daily),
  # rather than a dedicated 1st-of-month trigger. Same result, ~a day's latency at month rollover.
} catch {
  Warn "task registration failed: $($_.Exception.Message)"
  Warn 'if this is Access Denied, re-run this script from an elevated (Administrator) PowerShell.'
}

# --- 6. optional backup ---
if (-not $WithBackup -and [Environment]::UserInteractive) {
  $ans = Read-Host 'Set up a private cloud backup repo (work-journal-data) on your GitHub now? [y/N]'
  if ($ans -match '^[Yy]') { $WithBackup = $true }
}
if ($WithBackup) { Say 'Cloud backup (private work-journal-data repo)'; Setup-Backup }

Say 'Done'
Write-Host @"
  Journal data: $JDIR
  Logs:         scheduled-task output (Task Scheduler > work-journal)
  Schedules:    hourly :00 - catchup logon+midnight - weekly Fri 17:30 - monthly via catchup backstop

  Make sure ActivityWatch is running (it auto-starts at login; launch it once from the Start menu now).

  Optional richer signal (see README):
    * Browser pages - install the ActivityWatch web-watcher browser extension.
"@
