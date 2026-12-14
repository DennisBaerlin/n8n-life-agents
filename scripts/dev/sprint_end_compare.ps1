#Requires -Version 7.6
# sprint_end_compare.ps1 -- Sprint-Ende: vergleicht die Regeln am Rechner mit denen bei GitHub und nennt jede Abweichung als
# Fund. Liest GitHub ohne Anmeldung (60 Abrufe je Stunde, dieser Lauf braucht rund zehn) und holt origin/main. Mit -Record liegt
# die Ausgabe danach auch als compare.txt im Sprint-Archiv: Ohne sie schreibt sprint_end_archive.ps1 keine Uebergabe.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
# Bibliothek: scripts/lib/sprint_end_compare.ps1. Test: scripts/dev/sprint_end_compare_test.ps1.
# Usage: .\scripts\dev\sprint_end_compare.ps1 [-Record] [-Sprint s12]
#        -Record schreibt je Fund eine Zeile ins Backlog und legt compare.txt ab; ohne ist der Lauf eine Probe. -Sprint ueberschreibt die Zeile "Sprint:" des
#        Stands. -MainRoot, -BacklogFile nur fuer den Test.
# Exit-Code 0 = ohne Fund, 1 = Fund, 2 = etwas nicht lesbar oder Fehler (nie als gruen werten).
param([switch]$Record, [string]$Sprint, [string]$MainRoot, [string]$BacklogFile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_end_compare.ps1')

try {
    $main = Get-SprintMainRoot $MainRoot
    $c = Complete-SprintCloseCompare (Invoke-SprintCloseCompare -MainRoot $main) $main $Sprint $Record.IsPresent $BacklogFile
    $c.Lines
    exit $c.Code
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
