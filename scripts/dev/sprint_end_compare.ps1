#Requires -Version 7.6
# sprint_end_compare.ps1 -- Sprint-Ende: vergleicht die Regeln am Rechner mit denen bei GitHub und nennt jede Abweichung als
# Fund. Liest GitHub ohne Anmeldung (60 Abrufe je Stunde, dieser Lauf braucht rund zehn) und holt origin/main.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
# Bibliothek: scripts/lib/sprint_end_compare.ps1. Test: scripts/dev/sprint_end_compare_test.ps1.
# Usage: .\scripts\dev\sprint_end_compare.ps1 [-Record]
#        -Record schreibt je Fund eine Zeile ins Backlog; ohne ist der Lauf eine Probe. -MainRoot, -BacklogFile nur fuer den Test.
# Exit-Code 0 = ohne Fund, 1 = Fund, 2 = etwas nicht lesbar oder Fehler (nie als gruen werten).
param([switch]$Record, [string]$MainRoot, [string]$BacklogFile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_end_compare.ps1')

try {
    $main = Get-SprintMainRoot $MainRoot
    $r = Invoke-SprintCloseCompare -MainRoot $main
    Write-Output "Regel-Abgleich: $($r.Findings.Count) Fund(e), $($r.Unreadable.Count) nicht lesbar."
    foreach ($f in $r.Findings) { Write-Output "  FUND: $f" }
    foreach ($u in $r.Unreadable) { Write-Output "  NICHT LESBAR: $u" }
    foreach ($h in $r.Notes) { Write-Output "  Hinweis: $h" }
    Write-Output "  Nicht vergleichbar (ohne Anmeldung nicht lesbar): $($r.Gaps -join '; ')."
    if ($Record -and $r.Findings.Count) {
        Add-SprintCloseFindings @($r.Findings | ForEach-Object { "Regel-Abgleich: $_" }) $main $BacklogFile
    }
    exit (Get-SprintCloseExitCode $r.Findings.Count $r.Unreadable.Count)
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
