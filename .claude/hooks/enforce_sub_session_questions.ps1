#Requires -Version 7.6
# PreToolUse-Hook (AskUserQuestion|mcp__ccd_turn__wrap_up): Eine von der Leitung gestartete Session fragt den Owner nicht
# selbst (Skill /sprint-package). Die Regel allein reicht nicht: sonst kommt eine
# Frage direkt beim Owner an. Hart per 'deny', weil Hook-'ask' still durchgewinkt wird (siehe enforce_owner_window.ps1).
#
# Wer gilt als Unter-Session: Rolle work fuer CLAUDE_CODE_HOST_SESSION_ID (Register-Eintrag im Zustand laeuft im Haupt-Checkout,
# scripts/lib/session_role.ps1).
# Geprueft wird: AskUserQuestion immer; wrap_up nur mit Frage oder Knoepfen (ask, actions), der Bericht allein laeuft durch.
# Nicht betroffen: Sessions, die der Owner selbst startet; Freigabe-Karten der App (Plan, Berechtigung), die kein Tool-Aufruf sind.
# Fehlt die Kennung oder die Liste -> fail-open (kein Block). Test: scripts/dev/lead_guard_hook_test.ps1.
# ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
$inp = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd()
try { $j = $inp | ConvertFrom-Json } catch { exit 0 }

$id = $env:CLAUDE_CODE_HOST_SESSION_ID
if (-not $id) { exit 0 }

try {
  $common = [string](& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
  if ($LASTEXITCODE -ne 0 -or -not $common) { exit 0 }
  . (Join-Path $PSScriptRoot '..\..\scripts\lib\session_role.ps1')
  if ((Get-SessionRole -MainRoot (Split-Path $common.Trim() -Parent) -SessionId $id).Role -cne 'work') { exit 0 }
} catch { exit 0 }

if ([string]$j.tool_name -ne 'AskUserQuestion') {
  $hasAsk = [bool][string]$j.tool_input.ask
  $hasActions = @($j.tool_input.actions | Where-Object { $_ -and "$_" -notmatch '^\s*\[\s*\]\s*$' }).Count -gt 0
  if (-not ($hasAsk -or $hasActions)) { exit 0 }
}

$reason = 'FRAGE GESPERRT: Diese Session hat die Leitung gestartet. Fragen an den Owner laufen per SendMessage an die Leitung (Session-ID im Brief), die Antwort kommt im Wortlaut zurueck. Am Zug-Ende: Bericht ohne ask und ohne actions. Lokale Commits auf dem eigenen Branch brauchen keine Frage; Merge, Push und Release entscheidet die Leitung (Skill /sprint-package).'
$out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $reason } } | ConvertTo-Json -Compress -Depth 5
[Console]::Out.Write($out)
exit 0
