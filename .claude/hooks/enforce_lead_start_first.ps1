#Requires -Version 7.6
# PreToolUse-Hook (Agent|Task): Die Leitung startet keinen Unteragenten, solange kein Paket ihres Sprints laeuft.
# Grund: Nach jeder Unteragenten-Meldung verweigert die App start_session bis zur naechsten getippten Owner-Nachricht
# (docs/reference/sessions.md *Start verweigert*). Hart per 'deny', weil
# Hook-'ask' still durchgewinkt wird (siehe enforce_owner_window.ps1).
#
# Wer gilt als Leitung: die Anmeldung .claude/sprint/lead.json im Haupt-Checkout (sprint_lead.ps1 -Anmelden), gelesen ueber
# scripts/lib/session_role.ps1 (LeadClaim), verglichen mit CLAUDE_CODE_HOST_SESSION_ID.
# Gesperrt, solange das Register ihres Sprints (.claude/sprint/<Sprint>.json) kein Paket im Zustand laeuft oder fertig fuehrt;
# belegt zaehlt nicht (belegt wird vor start_session, dann gilt der Grund der Sperre weiter). Ein Sprint ganz ohne Paket
# bleibt gesperrt: keine Ausnahme, damit vor dem ersten Start nichts durchgeht.
# Fehlt die Kennung, ist Anmeldung oder Register unlesbar -> fail-open (kein Block). Test: scripts/dev/lead_guard_hook_test.ps1.
# ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
$null = [Console]::In.ReadToEnd()

$id = $env:CLAUDE_CODE_HOST_SESSION_ID
if (-not $id) { exit 0 }

try {
  $common = [string](& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
  if ($LASTEXITCODE -ne 0 -or -not $common) { exit 0 }
  . (Join-Path $PSScriptRoot '..\..\scripts\lib\session_role.ps1')
  $main = Split-Path $common.Trim() -Parent
  $role = Get-SessionRole -MainRoot $main -SessionId $id
  if (-not $role.LeadClaim -or -not $role.LeadSprint) { exit 0 }
  $regFile = Join-Path (Join-Path (Join-Path $main '.claude') 'sprint') "$($role.LeadSprint).json"
  $text = Read-SessionRoleText $regFile
  if ($null -ne $text) {
    $reg = $text | ConvertFrom-Json -DateKind String
    if (@($reg.pakete | Where-Object { $_ -and "$($_.state)" -cin 'laeuft', 'fertig' }).Count) { exit 0 }
  }
} catch { exit 0 }

$reason = 'UNTERAGENT GESPERRT: Kein Paket deines Sprints laeuft. Nach einer Unteragenten-Meldung verweigert die App start_session bis zur naechsten getippten Owner-Nachricht. Erst Zuschnitt und Start-Frage in einem Zug, Inhalte selbst per Grep/Read pruefen, Pakete mit sprint_start.ps1 starten (Skill /sprint-lead).'
$out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $reason } } | ConvertTo-Json -Compress -Depth 5
[Console]::Out.Write($out)
exit 0
