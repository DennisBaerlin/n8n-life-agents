#Requires -Version 7.6
# PreToolUse-Hook (SendUserFile|AskUserQuestion|mcp__claude-artifacts__publish_files): Charta 1, eine Vorschau geht erst nach der
# Laien-Pruefung (ui-review) an den Owner. Regeln, Vorschau-Ordner und Meldungen: scripts/lib/preview_review.ps1 (Get-PreviewDenyReason);
# hier nur Eingabe lesen und deny schreiben. Gilt fuer jede Session, auch die Leitung.
# Hart per 'deny' (ein Hook-'ask' winkt die Desktop-App still durch, siehe enforce_owner_window.ps1).
# Nicht abgedeckt, weil kein Werkzeug-Aufruf die Dateien nennt: ein Link im Antwort-Text und preview_start (Mini-App: App-Fenster).
# Fehlt die Bibliothek oder wirft die Pruefung -> deny (fail-closed); andere Werkzeuge und Dateien ausserhalb der Vorschau-Ordner
# laufen ohne Pruefung durch. Test: scripts/dev/preview_review_stamp_test.ps1. ASCII-only + Compact-JSON (OEM-Codepage).
param([string]$HookInput)   # direkt gestartet: stdin
$inp = if ($PSBoundParameters.ContainsKey('HookInput')) { $HookInput } else { [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd() }
try { $j = $inp | ConvertFrom-Json } catch { exit 0 }
$tool = [string]$j.tool_name
if ($tool -notmatch '^(SendUserFile|AskUserQuestion|mcp__claude-artifacts__publish_files)$') { exit 0 }

function Write-Deny([string]$Reason) {
  $out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $Reason } } | ConvertTo-Json -Compress -Depth 5 -EscapeHandling EscapeNonAscii
  [Console]::Out.Write($out)
  exit 0
}
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$reason = ''
try {
  . (Join-Path $repo 'scripts\lib\owner_machine.ps1')
  . (Join-Path $repo 'scripts\lib\preview_review.ps1')
  $main = Get-MainCheckoutRoot $repo
  $cwd = [string]$j.cwd
  if (-not $cwd -or -not (Test-Path -LiteralPath $cwd)) { $cwd = $repo }
  $reason = Get-PreviewDenyReason $tool $j.tool_input $cwd $main
} catch {
  Write-Deny "Die Vorschau-Pruefung (.claude/hooks/enforce_preview_review.ps1) ist abgestuerzt ($($_.Exception.Message)). Ohne Pruefung keine Vorschau an den Owner: der Leitung melden, nicht umgehen."
}
if ($reason) { Write-Deny $reason }
exit 0
