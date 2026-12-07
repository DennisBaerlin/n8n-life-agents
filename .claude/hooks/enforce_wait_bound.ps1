#Requires -Version 7.6
# PreToolUse-Hook (Bash|PowerShell hinter dem Verteiler lib/guard_dispatch.ps1; Monitor|ScheduleWakeup als eigener Eintrag in
# .claude/settings.json): Die Leitung startet keine Wache ohne Hoechstdauer auf eigener Uhr (Owner-Entscheid: "sicher deine Hoechstdauer
# deterministisch ab"). Hintergrund: Wachen endeten nur bei Erfolg oder nach Stunden; eine Wache ohne Frist liess die Leitung lange schweigen.
# Nur in der Leit-Session (Zeile 1 von .claude/lead_session.txt im eigenen oder Haupt-Checkout = CLAUDE_CODE_HOST_SESSION_ID); alle anderen
# Sessions und alle Vordergrund-Aufrufe bleiben unberuehrt.
#   Bash|PowerShell mit run_in_background=true: Erkennung in lib/wait_bound.ps1 (Get-WaitCommandKind).
#     wait  (gh run watch, check_ci_status -Wait in einer Kette, Schleife mit Sleep, githubstatus-Abfrage, -EncodedCommand/iex, ein Skript
#            ausserhalb des Repos mit solchem Inhalt) -> deny, die Meldung nennt den fertigen erlaubten Aufruf
#            (scripts/dev/watch_bounded.ps1: Frist auf eigener Uhr, hart auf 15 min gedeckelt).
#     starter_work (watch_bounded.ps1 mit einem Befehl ohne Warten, z. B. ein bezahlter Lauf) -> deny: der Starter braeche ihn ab.
#     bounded (genau ein Aufruf von watch_bounded.ps1 mit Wartebefehl oder check_ci_status.ps1 -Wait, Frist bis 15 min) -> frei, solange
#            keine andere begrenzte Wache dieser Session lebt (Protokoll transcript_path, Get-LiveBoundedWatches); sonst deny "ZWEITE WACHE"
#            mit dem TaskStop-Weg. Grund: ein aelterer Wecker weckte die Leitung ohne Anlass. Dieselbe Rechnung wie answer_guard Regel 3.
#     session_watch (genau session_watch.ps1 -Follow, benannte Ausnahme: laeuft dauerhaft, weckt nur bei Ereignissen) und work (Bau,
#            Suite, Push) -> frei.
#   Monitor: keine pruefbare Hoechstdauer -> deny, Verweis auf watch_bounded.ps1.
#   ScheduleWakeup: delaySeconds ueber 900 -> deny (hoechstens 900 = 15 min); sonst frei, solange keine Hintergrund-Wache und kein anderer
#            faelliger ScheduleWakeup lebt (ein ScheduleWakeup laesst sich nicht stoppen und sperrt darum nur einen weiteren ScheduleWakeup).
# Faellt der Hook selbst aus (Ausnahme, nicht lesbare Eingabe, kaputte Leitungs-Datei): deny mit sichtbarem Grund, aber nur wo eine Wache
# gestartet wuerde (run_in_background, Monitor, ScheduleWakeup) oder die Eingabe unlesbar ist; jeder andere Aufruf laeuft weiter. Grund: der
# Verteiler wuerde bei einem Absturz sonst alle Shell-Aufrufe der Leitung sperren, ein stilles Durchlassen oeffnete die Luecke genau dort.
# Ein Vordergrund-Aufruf laeuft trotzdem weiter und hinterlaesst den Fehler als Zeile in .local/wait_guard_errors.log (nicht still).
# Grenzen: zur Laufzeit zusammengesetzte Befehle und tiefere Skript-Ebenen erkennt der Hook nicht (siehe lib/wait_bound.ps1); die zweite
# Linie ist scripts/lib/answer_guard.ps1 Regel 3 (zaehlt nur erkannte begrenzte Wachen als lebend).
# Test: scripts/dev/wait_bound_hook_test.ps1. ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
param([string]$HookInput)   # vom Verteiler lib/guard_dispatch.ps1; direkt gestartet (Monitor|ScheduleWakeup): stdin
$inp = if ($PSBoundParameters.ContainsKey('HookInput')) { $HookInput } else { [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd() }

function Write-Deny([string]$Reason) {
  $out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $Reason } } | ConvertTo-Json -Compress -Depth 5
  [Console]::Out.Write($out)
  exit 0
}

# Roh-Erkennung ohne JSON: wuerde dieser Aufruf eine Wache starten? Gilt, wenn das Lesen selbst scheitert.
$rawWake = ($inp -match '"run_in_background"\s*:\s*true') -or ($inp -match '"tool_name"\s*:\s*"(Monitor|ScheduleWakeup)"')
$FailMsg = 'WACH-SPERRE AUSGEFALLEN ({0}): Ohne Pruefung kein Start einer Wache. Das ist ein Hook-Fehler, nicht umgehen: der Prozess-Session melden (.claude/hooks/enforce_wait_bound.ps1).'
try {
  # Leitung?
  $dirs = @(Split-Path $PSScriptRoot -Parent)
  try {
    $common = (& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
    if ($common) { $dirs += (Join-Path (Split-Path ([string]$common) -Parent) '.claude') }
  } catch { }
  $id = $env:CLAUDE_CODE_HOST_SESSION_ID
  if (-not $id) { exit 0 }
  $isLead = $false
  foreach ($d in ($dirs | Select-Object -Unique)) {
    $lead = Join-Path $d 'lead_session.txt'
    if (Test-Path -LiteralPath $lead) {
      $first = @(Get-Content -LiteralPath $lead -ErrorAction Stop | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0]
      if ($first -and $first -eq $id) { $isLead = $true }
    }
  }
  if (-not $isLead) { exit 0 }

  try { $j = $inp | ConvertFrom-Json -ErrorAction Stop } catch { Write-Deny ($FailMsg -f 'Eingabe nicht lesbar') }
  $tool = [string]$j.tool_name
  $root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
  if ($dirs.Count -gt 1) { $root = Split-Path $dirs[1] -Parent }   # Haupt-Checkout: dort liegen die Skripte der Leitung
  . (Join-Path $PSScriptRoot 'lib\wait_bound.ps1')

  # Eine Wache zur Zeit: jede weitere weckte die Leitung spaeter ohne Anlass. Was zaehlt: Get-LiveBoundedWatches (nie strenger als
  # answer_guard Regel 3). Protokoll nicht lesbar = keine lebende Wache (nie festsitzen).
  $assertSingle = {
    param([switch]$NewIsWakeup)
    $live = @(try { Get-LiveBoundedWatches ([string]$j.transcript_path) -NewIsWakeup:$NewIsWakeup } catch { })
    if (-not $live.Count) { return }
    $w = $live[0]
    if ($w.Name -eq 'ScheduleWakeup') {
      Write-Deny ("ZWEITE WACHE: Es lebt schon ein ScheduleWakeup dieser Session ($($w.Delay) s, weckt um $($w.Due.ToLocalTime().ToString('HH:mm'))). Er weckt dich; ein zweiter weckte dich spaeter ohne Anlass. Keinen zweiten stellen und den Zug beenden; eine Wache auf GitHub (check_ci_status.ps1 -Wait) bleibt daneben frei.")
    }
    $id = @($w.TaskIds | Where-Object { $_ })[0]
    $what = ([string]$w.Command).Trim()
    if ($what.Length -gt 120) { $what = $what.Substring(0, 120) + '...' }
    $when = if ($w.Started) { ' seit ' + $w.Started.ToLocalTime().ToString('HH:mm') } else { '' }
    $end = if ($w.Until) { ', endet spaetestens ' + $w.Until.ToLocalTime().ToString('HH:mm') } else { '' }
    $stop = if ($id) { "TaskStop mit task_id '$id'" } else { 'TaskStop auf sie' }
    Write-Deny ("ZWEITE WACHE: Es lebt schon eine begrenzte Wache dieser Session ($what$when$end). Sie weckt dich; eine zweite weckte dich spaeter ohne Anlass. Keine zweite stellen und den Zug beenden. Brauchst du eine andere (etwa auf GitHub statt des Weckers): erst $stop, dann diese starten.")
  }

  if ($tool -eq 'ScheduleWakeup') {
    if (Test-WakeupBounded $j.tool_input.delaySeconds) { & $assertSingle -NewIsWakeup; exit 0 }
    Write-Deny ('WECKER ZU LANG: ScheduleWakeup hoechstens 900 Sekunden (15 Minuten), verlangt waren ' + [string]$j.tool_input.delaySeconds + '. Die Leitung darf nicht laenger schlafen; eine laengere Wartezeit heisst mehrere Wecker nacheinander. Standard-Wecker (im Hintergrund starten, wenn keine andere Wache lebt): ' + (Get-WaitAlarmCommand $root))
  }
  if ($tool -eq 'Monitor') {
    Write-Deny ('MONITOR GESPERRT: Seine Hoechstdauer ist nicht pruefbar, eine Wache der Leitung braucht eine Frist auf eigener Uhr (hoechstens 15 Minuten). Stattdessen im Hintergrund starten (Standard-Wecker, wenn keine andere Wache lebt): ' + (Get-WaitAlarmCommand $root) + '  oder die eigentliche Wache: ' + (Get-WaitFixCommand '' $root))
  }
  if ($tool -notin @('Bash', 'PowerShell')) { exit 0 }
  $bg = $j.tool_input.run_in_background
  if (-not ($bg -eq $true -or "$bg" -eq 'true')) { exit 0 }
  $cmd = [string]$j.tool_input.command
  $roots = @($root) + @($dirs | ForEach-Object { Split-Path $_ -Parent }) | Select-Object -Unique
  $k = Get-WaitCommandKind $cmd ([string]$j.cwd) $roots
  if ($k.Kind -eq 'bounded') { & $assertSingle; exit 0 }
  if ($k.Kind -eq 'starter_work') {
    Write-Deny ('ARBEIT IM WECKER: ' + $k.Reason + '. watch_bounded.ps1 beendet seinen Befehl nach hoechstens 15 Minuten, auch einen bezahlten Lauf oder Bau mittendrin. Arbeit im Hintergrund direkt starten (lange Laeufe ueber scripts\dev\run_watched.ps1), den Wecker nur zum Wecken: ' + (Get-WaitAlarmCommand $root))
  }
  if ($k.Kind -ne 'wait') { exit 0 }
  Write-Deny ('WACHE OHNE ERZWUNGENE HOECHSTDAUER: ' + $k.Reason + '. Eine Wache im Hintergrund endet nur auf der eigenen Uhr eines Skripts (hoechstens 15 Minuten), nicht durch einen Zahlenwert im Befehl. Erlaubt ist genau ein Aufruf von check_ci_status.ps1 -Wait <workflows> oder dieser Starter: ' + (Get-WaitFixCommand $cmd $root) + '  (Exit 3 = noch offen, dann neu entscheiden.) Nur wecken lassen, wenn keine andere Wache lebt: ' + (Get-WaitAlarmCommand $root))
} catch {
  $errText = $_.Exception.Message
  if ($rawWake) { Write-Deny ($FailMsg -f $errText) }
  # Vordergrund-Aufruf: laeuft weiter, der Fehler bleibt als Zeile in .local/wait_guard_errors.log (Zeit, Text) nachlesbar.
  try {
    $logRoot = if ($dirs -and $dirs.Count -gt 1) { Split-Path $dirs[1] -Parent } else { Split-Path (Split-Path $PSScriptRoot -Parent) -Parent }
    $logDir = Join-Path $logRoot '.local'
    New-Item -ItemType Directory -Force $logDir | Out-Null
    Add-Content -LiteralPath (Join-Path $logDir 'wait_guard_errors.log') -Value ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + ($errText -replace '\s+', ' '))
  } catch { }
  exit 0
}
exit 0
