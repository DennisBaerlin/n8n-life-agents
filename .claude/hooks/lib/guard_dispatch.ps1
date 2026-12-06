#Requires -Version 7.6
# Verteiler hinter .claude/hooks/guard_gate.sh: ein PowerShell-Prozess fragt die Waechter nacheinander statt je Waechter einer.
# Modus shell: $ShellGuards, Modus edit: dev_cycle_guard (Pruefstempel), enforce_app_window und sprint_end_guard (Sprint-Ende-Sperre). Jeder Waechter bekommt den einmal gelesenen stdin-Text als
# -HookInput und laeuft per & in eigenem Script-Scope (seine Funktionen und Variablen bleiben dort; $env:-Aenderungen sieht
# der naechste). Seine Ausgabe faengt [Console]::SetOut ab. Das erste deny geht unveraendert hinaus, sonst die erste
# andere Ausgabe, sonst '{}': das Tor wertet eine leere Ausgabe als "nicht gelaufen" (deny).
# Strenger als Einzelprozesse je Waechter (dort ist ein Absturz laut Hook-Doku "non-blocking", der Befehl laeuft):
# fehlt ein Waechter, wirft er oder endet er mit Exit ungleich 0, gilt deny.
# $ShellGuards nennt die Dateien mit Endung: hook_path_lint (C) zaehlt einen Waechter dadurch als eingetragen,
# scripts/lib/hook_runner.ps1 liest die Liste fuer die Hook-Tests.
# Reihenfolge: enforce_no_push zuerst (billig, sperrt bei liegender Push-Sperre ohne den teuren Stempel-Check), dann die
# Charta-Sperren (enforce_owner_rules, reiner Textabgleich bis auf Merge/Push), die Wach-Sperre (enforce_wait_bound, nur Leitung und
# nur run_in_background, sonst sofort frei), die beiden
# Fenster-Waechter zuletzt (ihre Bibliothek loescht beim Laden GIT_* aus der Prozess-Umgebung).
# Test: scripts/dev/guard_gate_test.ps1. ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
param([string]$Mode = 'shell')
$ShellGuards = @('enforce_no_push.ps1', 'enforce_owner_rules.ps1', 'enforce_wait_bound.ps1', 'sprint_end_guard.ps1', 'dev_cycle_guard.ps1', 'enforce_owner_window.ps1', 'enforce_app_window.ps1')
# Ausdruecklich UTF-8: [Console]::In nimmt unter Git-Bash die OEM-Codepage, Umlaute in tool_input kaemen verstuemmelt an.
$inp = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd()
$guards = if ($Mode -eq 'edit') { @('dev_cycle_guard.ps1', 'enforce_app_window.ps1', 'sprint_end_guard.ps1') } else { $ShellGuards }
$stdout = [Console]::Out
function Write-Deny([string]$Reason) {
  $out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $Reason } } | ConvertTo-Json -Compress -Depth 5
  $stdout.Write($out)
  exit 0
}
$hooks = Split-Path $PSScriptRoot -Parent
$first = ''
foreach ($g in $guards) {
  $path = Join-Path $hooks $g
  if (-not (Test-Path -LiteralPath $path)) { Write-Deny "Waechter .claude/hooks/$g fehlt; ohne Pruefung keine Freigabe. Der Leitung melden, nicht umgehen." }
  $buf = New-Object System.IO.StringWriter
  $res = ''; $err = ''
  $global:LASTEXITCODE = 0
  try {
    [Console]::SetOut($buf)
    # Kein 2>$null: stderr geht ungelesen an das Tor wie bei einem Einzelprozess.
    $res = (& $path -HookInput $inp | Out-String)
  } catch { $err = $_.Exception.Message } finally { [Console]::SetOut($stdout) }
  $code = $LASTEXITCODE
  $text = ($buf.ToString() + $res).Trim()
  if ($text -match '"permissionDecision"\s*:\s*"deny"') { $stdout.Write($text); exit 0 }
  if ($err) { Write-Deny "Waechter $g ist abgestuerzt ($err); ohne Pruefung keine Freigabe. Der Leitung melden, nicht umgehen." }
  if ($code -ne 0) { Write-Deny "Waechter $g endete mit Exit $code; ohne Pruefung keine Freigabe. Der Leitung melden, nicht umgehen." }
  if ($text -and -not $first) { $first = $text }
}
if ($first) { $stdout.Write($first) } else { $stdout.Write('{}') }
exit 0
