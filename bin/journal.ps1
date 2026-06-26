<#
work-journal synthesis dispatcher (Windows / PowerShell mirror of journal.sh).
  hourly             append a synthesis block to raw\<today>.md   (live running log, best-effort)
  daily [DATE]       synthesise daily\<DATE>.md DIRECTLY from ActivityWatch for that day
  weekly             roll this ISO-week's daily\*.md into weekly\<week>.md
  monthly [YM|prev]  roll a calendar month's daily\*.md into monthly\<YYYY-MM>.md
  catchup            finalise yesterday + refresh today + backfill missing recent days + ensure weekly/monthly
  rebuild [DATE]     rebuild raw\<DATE>.md as one block per active hour

daily reads ActivityWatch directly (AW retains data locally), so it is inherently backfillable
and does NOT depend on the hourly task having fired. Runs on built-in Windows PowerShell 5.1.
Journal data lives in $env:WORK_JOURNAL_DIR (default %USERPROFILE%\work-journal).
#>

$ErrorActionPreference = 'Continue'

# --- resolve tools & paths (env-overridable, mirroring journal.sh) ---
$base = if ($env:WORK_JOURNAL_DIR) { $env:WORK_JOURNAL_DIR } elseif ($env:USERPROFILE) { $env:USERPROFILE + '\work-journal' } else { Join-Path $HOME 'work-journal' }
$script:Dir     = $base
# Per-device namespacing (mirrors journal.sh): a shared work-journal-data repo holds each machine's
# summaries under its own subdir (daily\<device>\…) so two machines never collide on one date's
# filename. Override the hostname slug with $env:JOURNAL_DEVICE. raw\ is local-only (gitignored),
# so it stays flat and can't collide.
$script:Device = if ($env:JOURNAL_DEVICE) { $env:JOURNAL_DEVICE } else {
  $h = if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { [System.Net.Dns]::GetHostName() }
  ($h.ToLower() -replace '[^a-z0-9._-]','-').Trim('-')
}
if (-not $script:Device) { $script:Device = 'device' }
$script:Raw     = Join-Path $base 'raw'
$script:Daily   = Join-Path (Join-Path $base 'daily')   $script:Device
$script:Weekly  = Join-Path (Join-Path $base 'weekly')  $script:Device
$script:Monthly = Join-Path (Join-Path $base 'monthly') $script:Device
foreach ($p in @($script:Raw, $script:Daily, $script:Weekly, $script:Monthly)) {
  New-Item -ItemType Directory -Force -Path $p | Out-Null
}

# Windows: PowerShell decodes native-command stdout via [Console]::OutputEncoding and encodes
# piped stdin via $OutputEncoding, both defaulting to the OEM codepage (CP850). claude/python
# emit and expect UTF-8, so without this the captured summaries get mojibake (an em-dash lands
# as "ΓÇö"). Force UTF-8 to match macOS's native behaviour. Guarded for hosts with no console.
try {
  [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
  $OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

$script:Aw = Join-Path $PSScriptRoot 'aw-summary.py'
# Windows ships 'python'/'python3' App-execution-alias STUBS in WindowsApps that satisfy
# Get-Command but only open the Microsoft Store (exit 9009) - and they often shadow the real
# interpreter on PATH. So skip any WindowsApps candidate, verify the rest actually run, and fall
# back to the winget per-user install dir in case the alias is ahead of it on PATH.
function Find-Python {
  if ($env:JOURNAL_PYTHON) { return $env:JOURNAL_PYTHON }
  $cands = @()
  foreach ($n in 'python','python3') { $cands += (Get-Command $n -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source }) }
  $cands += (Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python3*\python.exe') -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
  foreach ($c in $cands) {
    if (-not $c -or $c -like '*\WindowsApps\*') { continue }
    & $c --version *> $null
    if ($LASTEXITCODE -eq 0) { return $c }
  }
  return 'python'  # last resort; surfaces a clear failure rather than silently picking the stub
}
$script:Python = Find-Python
$script:Claude = if ($env:CLAUDE_BIN) { $env:CLAUDE_BIN }
                 elseif (Get-Command claude -ErrorAction SilentlyContinue) { (Get-Command claude).Source }
                 else { 'claude' }

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
function Write-TextFile([string]$Path, [string]$Text) { [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom) }
function Add-TextFile([string]$Path, [string]$Text)   { [System.IO.File]::AppendAllText($Path, $Text, $script:Utf8NoBom) }

# --- prompts (kept inline, intentionally identical to journal.sh's) ---
$script:HourlyPrompt = @'
You maintain a work-activity journal for a security engineer. Input is an ActivityWatch aggregate of one hour (time per app, window titles, browser domains/pages, terminal paths). Output 2-5 terse bullets of what they actually worked on — outcomes/activities, ops-framed. Drop noise (login windows, new tabs, Finder, idle). No preamble, no heading, just "- " bullets.
'@
$script:DailyPrompt = @'
You maintain a work-activity journal for a security engineer. Input is per-hour ActivityWatch aggregates for one day (apps, window titles, browser domains/pages, terminal paths). Produce a daily summary: one short narrative line, then the up-to-10 most significant/bragworthy bullets — merge across the hours, order sensibly, keep evidence (repo, ticket, domain, tool). Drop noise. Ops-framed and terse. No preamble, and no title heading (the file already supplies one).
'@
$script:WeeklyPrompt = @'
You maintain a work-activity journal for a security engineer. Input is the daily summaries for one week. Produce a weekly summary: the up-to-10 most significant accomplishments grouped sensibly (incidents, projects/changes, reviews, BAU). Terse and evidenceable. No preamble, and no title heading (the file already supplies one); group with ## sections.
'@
$script:MonthlyPrompt = @'
You maintain a work-activity journal for a security engineer. Input is the daily summaries for one calendar month. Produce a monthly summary: a short narrative line, then the most significant accomplishments and recurring themes grouped sensibly (incidents, projects/changes, reviews, BAU). Terse and evidenceable. No preamble, and no title heading (the file already supplies one); group with ## sections.
'@

# $1 model alias, $2 prompt, $3 stdin text. Returns generated content, or $null on claude failure.
# Strips the trailing animal-emoji sign-off the global instructions force (matches journal.sh's awk).
function Invoke-Gen {
  param([string]$Model, [string]$Prompt, [string]$InputText)
  $sys = 'Output only the requested journal content: no preamble, no sign-off.'
  $lines = @($InputText | & $script:Claude -p --model $Model --append-system-prompt $sys $Prompt)
  if ($LASTEXITCODE -ne 0) { return $null }
  $e = $lines.Count - 1
  while ($e -ge 0 -and $lines[$e] -notmatch '[A-Za-z0-9]') { $e-- }
  if ($e -lt 0) { return '' }
  return ($lines[0..$e] -join "`n")
}

# metadata line for a generated file: when it was written and by which model.
function Get-Stamp([string]$Model) { '_Updated {0} · model: {1}_' -f (Get-Date -Format 'yyyy-MM-dd HH:mm'), $Model }

# ISO-8601 week label (YYYY-Wnn), matching `date +%G-W%V`.
function Get-IsoWeekLabel([datetime]$d) {
  $cal = [System.Globalization.CultureInfo]::InvariantCulture.Calendar
  $dow = [int]$cal.GetDayOfWeek($d)           # Sunday=0..Saturday=6
  if ($dow -eq 0) { $dow = 7 }                # ISO: Monday=1..Sunday=7
  $thursday = $d.AddDays(4 - $dow)            # the Thursday of this ISO week fixes the year
  $week = $cal.GetWeekOfYear($thursday, [System.Globalization.CalendarWeekRule]::FirstFourDayWeek, [DayOfWeek]::Monday)
  '{0}-W{1:D2}' -f $thursday.Year, $week
}

# Commit & push the journal-data repo if $Dir is one. Best-effort: never breaks generation.
function Sync-Repo {
  git -C $script:Dir rev-parse --git-dir *> $null
  if ($LASTEXITCODE -ne 0) { return }          # not a git repo: nothing to do
  git -C $script:Dir add -A
  git -C $script:Dir diff --cached --quiet
  if ($LASTEXITCODE -eq 0) { return }          # nothing changed
  git -C $script:Dir commit -q -m ("journal sync ({0}) {1}" -f $script:Device, (Get-Date -Format 'yyyy-MM-dd HH:mm'))
  if ($LASTEXITCODE -ne 0) { Write-Host '[journal] sync: commit failed'; return }
  # Pull other machines' commits before pushing so concurrent machines don't reject each other.
  # Per-device paths mean the rebase never conflicts; if it somehow does, abort and retry next run.
  git -C $script:Dir fetch -q origin *> $null
  git -C $script:Dir rev-parse --verify -q origin/main *> $null
  if ($LASTEXITCODE -eq 0) {
    git -C $script:Dir rebase -q origin/main *> $null
    if ($LASTEXITCODE -ne 0) {
      git -C $script:Dir rebase --abort *> $null
      Write-Host '[journal] sync: rebase conflict; will retry next run'; return
    }
  }
  git -C $script:Dir push -q
  if ($LASTEXITCODE -ne 0) { Write-Host '[journal] sync: push failed (will retry next run)'; return }
  Write-Host '[journal] sync: pushed'
}

function Invoke-Daily {
  param([string]$D)
  $agg = & $script:Python $script:Aw '--day' $D
  if ($LASTEXITCODE -ne 0) { Write-Host "[journal] no AW activity for $D; skip daily"; return }
  $out = Invoke-Gen 'sonnet' $script:DailyPrompt ($agg -join "`n")
  if ($null -eq $out) { Write-Host "[journal] daily $D FAILED (claude)"; return }
  $path = Join-Path $script:Daily "$D.md"
  Write-TextFile $path ("# Daily summary — {0}`n{1}`n`n{2}`n" -f $D, (Get-Stamp 'sonnet'), $out)
  Write-Host "[journal] daily written: $path"
}

# Roll a set of dailies (concatenated in $InputText) into one Opus summary file.
function Invoke-Roll {
  param([string]$Kind, [string]$Title, [string]$Prompt, [string]$OutPath, [string]$InputText)
  if ([string]::IsNullOrWhiteSpace($InputText)) { Write-Host "[journal] no dailies for $Kind; skip"; return }
  $out = Invoke-Gen 'opus' $Prompt $InputText
  if ($null -eq $out) { Write-Host "[journal] $Kind FAILED (claude)"; return }
  Write-TextFile $OutPath ("# {0}`n{1}`n`n{2}`n" -f $Title, (Get-Stamp 'opus'), $out)
  Write-Host "[journal] $Kind written: $OutPath"
}

function Invoke-Weekly {
  $wk = Get-IsoWeekLabel (Get-Date)
  $buf = ''
  foreach ($i in 6..0) {
    $d = (Get-Date).AddDays(-$i).ToString('yyyy-MM-dd')
    $f = Join-Path $script:Daily "$d.md"
    if (Test-Path $f) { $buf += (Get-Content -Raw $f) }
  }
  Invoke-Roll 'weekly' "Weekly summary — $wk" $script:WeeklyPrompt (Join-Path $script:Weekly "$wk.md") $buf
}

function Invoke-Monthly {
  param([string]$Mo)
  if (-not $Mo) { $Mo = (Get-Date).ToString('yyyy-MM') }
  $buf = ''
  Get-ChildItem -Path $script:Daily -Filter "$Mo-*.md" -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object { $buf += (Get-Content -Raw $_.FullName) }
  Invoke-Roll 'monthly' "Monthly summary — $Mo" $script:MonthlyPrompt (Join-Path $script:Monthly "$Mo.md") $buf
}

# --- dispatch ---
$cmd = if ($args.Count -ge 1) { [string]$args[0] } else { '' }
switch ($cmd) {

  'hourly' {
    $agg = & $script:Python $script:Aw 60
    if ($LASTEXITCODE -ne 0) { Write-Host '[journal] no activity last hour; skip'; exit 0 }
    $out = Invoke-Gen 'sonnet' $script:HourlyPrompt ($agg -join "`n")
    if ($null -eq $out) { Write-Host '[journal] hourly FAILED (claude)'; exit 0 }
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $f = Join-Path $script:Raw "$today.md"
    if (-not (Test-Path $f)) { Write-TextFile $f "# Raw hourly log — $today`n" }
    Add-TextFile $f ("`n## {0} · sonnet`n{1}`n" -f (Get-Date -Format 'HH:mm'), $out)
    Write-Host "[journal] hourly appended to $f"
  }

  'daily' {
    $d = if ($args.Count -ge 2) { [string]$args[1] } else { (Get-Date).ToString('yyyy-MM-dd') }
    Invoke-Daily $d; Sync-Repo
  }

  'weekly' { Invoke-Weekly; Sync-Repo }

  'monthly' {
    $a = if ($args.Count -ge 2) { [string]$args[1] } else { '' }
    switch ($a) {
      'prev'  { $m = (Get-Date).AddDays(-((Get-Date).Day)).ToString('yyyy-MM') }  # robust previous month
      ''      { $m = (Get-Date).ToString('yyyy-MM') }
      default { $m = $a }
    }
    Invoke-Monthly $m; Sync-Repo
  }

  'rebuild' {
    $d = if ($args.Count -ge 2) { [string]$args[1] } else { (Get-Date).ToString('yyyy-MM-dd') }
    $agg = & $script:Python $script:Aw '--day' $d
    if ($LASTEXITCODE -ne 0) { Write-Host "[journal] no AW activity for $d; nothing to rebuild"; exit 0 }
    $f = Join-Path $script:Raw "$d.md"
    Write-TextFile $f "# Raw hourly log — $d`n"
    $blocks = [ordered]@{}; $cur = $null
    foreach ($line in $agg) {
      if ($line -match '^\[(\d\d):00\]') { $cur = $Matches[1]; $blocks[$cur] = @() }
      if ($cur) { $blocks[$cur] += $line }
    }
    $count = 0
    foreach ($h in $blocks.Keys) {
      $out = Invoke-Gen 'sonnet' $script:HourlyPrompt (($blocks[$h]) -join "`n")
      if ($null -eq $out) { continue }
      Add-TextFile $f ("`n## {0}:00 · sonnet`n{1}`n" -f $h, $out)
      $count++
    }
    Write-Host "[journal] rebuilt $f ($count hours)"
  }

  'catchup' {
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $yest  = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
    # backfill any missing day from 7..2 days ago; those are closed, so only if absent
    foreach ($i in 7..2) {
      $d = (Get-Date).AddDays(-$i).ToString('yyyy-MM-dd')
      if (-not (Test-Path (Join-Path $script:Daily "$d.md"))) { Invoke-Daily $d }
    }
    # ALWAYS (re)finalise yesterday — the midnight close-out. Forcing it (vs skip-if-exists)
    # completes a partial written while yesterday was in progress, and covers a machine that was
    # off/asleep at 00:00 (the logon run lands here and writes the prior day). Cheap Sonnet.
    Invoke-Daily $yest
    # refresh today unless written in the last hour (no-op at midnight: today is ~empty)
    $tf = Join-Path $script:Daily "$today.md"
    $fresh = (Test-Path $tf) -and (((Get-Date) - (Get-Item $tf).LastWriteTime).TotalMinutes -lt 60)
    if (-not $fresh) { Invoke-Daily $today }
    $wk = Get-IsoWeekLabel (Get-Date)
    if (-not (Test-Path (Join-Path $script:Weekly "$wk.md"))) { Invoke-Weekly }
    $lastmo = (Get-Date).AddDays(-((Get-Date).Day)).ToString('yyyy-MM')
    if (-not (Test-Path (Join-Path $script:Monthly "$lastmo.md"))) { Invoke-Monthly $lastmo }
    Sync-Repo
  }

  default {
    Write-Error 'usage: journal.ps1 {hourly | daily [YYYY-MM-DD] | weekly | monthly [YYYY-MM|prev] | catchup | rebuild [YYYY-MM-DD]}'
    exit 1
  }
}
