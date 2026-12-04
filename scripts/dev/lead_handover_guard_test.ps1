#Requires -Version 7.6
# Test fuer scripts/dev/lead_handover_guard.ps1: Ein Session-Start, der die neue Session zur Leitung macht, wird abgelehnt; Briefs,
# die die Leitung nur erwaehnen, bleiben frei. Ruft das echte Hook-Skript mit erfundenen Hook-Eingaben.
# Usage: .\scripts\dev\lead_handover_guard_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$hook = Join-Path $PSScriptRoot 'lead_handover_guard.ps1'
$fails = 0
function Invoke-Guard([hashtable]$ToolInput) {
    $j = @{ tool_name = 'mcp__ccd_session__start_session'; tool_input = $ToolInput } | ConvertTo-Json -Compress -Depth 4
    return [string](& $hook -Json $j)
}
function Check([string]$Name, [hashtable]$ToolInput, [bool]$Deny) {
    $out = Invoke-Guard $ToolInput
    $denied = $out -match '"permissionDecision":"deny"'
    if ($denied -eq $Deny) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($out)" -ForegroundColor Red; $script:fails++ }
}
Check 'Skill /leitung im Auftrag' @{ prompt = '/leitung - Sprint S7 uebernehmen'; title = 'Sprint S7' } $true
Check 'du bist die Leitung' @{ prompt = 'Lies den Stand. Du bist die Leitung.'; title = 'S7' } $true
Check 'Titel [Leitung]' @{ prompt = 'Stand lesen'; title = '[Leitung] Sprint S7' } $true
Check 'Titel Leitung S7' @{ prompt = 'Stand lesen'; title = 'Leitung S7' } $true
Check 'Leitung fuer Sprint S7' @{ prompt = 'Uebernimm die Leitung fuer Sprint S7.'; title = 'x' } $true
Check 'Leitung für Sprint S7 (Umlaut)' @{ prompt = 'Uebernimm die Leitung für Sprint S7.'; title = 'x' } $true
Check 'im background: du leitest' @{ prompt = 'weiter'; background = 'Du leitest ab jetzt den Sprint.'; title = 'x' } $true
Check 'Bericht an die Leitung bleibt frei' @{ prompt = 'Baue W2. Bericht an die Leitung, kein Push.'; title = 'PowerShell 7 W2' } $false
Check 'Fragen ueber die Leitung bleiben frei' @{ prompt = 'Fragen an den Owner gehen ueber die Leitung.'; title = 'S7 Downloads' } $false
Check 'Pfad leitung-stand.md bleibt frei' @{ prompt = 'Lies .claude/plans/leitung-stand.md'; title = 'Prozess-Session' } $false
Check 'Skill /leitung-Abschnitt als Verweis bleibt frei' @{ prompt = 'Skill `/unter-session`, Fragen ueber die Leitung (Skill leitung Abschnitt 2).'; title = 'S7 Test' } $false
Check 'leere Eingabe: still' @{ } $false
Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
