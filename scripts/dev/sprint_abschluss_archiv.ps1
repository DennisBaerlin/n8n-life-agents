#Requires -Version 7.6
# sprint_abschluss_archiv.ps1 -- Sprint-Ende, letzter Schritt: Stand, Tagebuch, Register und Plaene ins Archiv und die Uebergabe-Datei
# schreiben. Vorher muss die Kette des Tagebuchs sauber sein. Kopiert nur, ueberschreibt im Archiv nichts.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
# Bibliothek: scripts/lib/sprint_abschluss_archiv.ps1. Test: scripts/dev/sprint_abschluss_archiv_test.ps1.
# Usage: .\scripts\dev\sprint_abschluss_archiv.ps1 [-Sprint s12]
#        -Sprint ueberschreibt die Zeile "Sprint:" des Stands; -MainRoot, -BacklogFile nur fuer den Test.
# Exit-Code 0 = archiviert und Uebergabe geschrieben, 1 = Tagebuch fehlerhaft (nichts archiviert), 2 = Stand, Tagebuch oder Backlog fehlt, oder Fehler.
param([string]$Sprint, [string]$MainRoot, [string]$BacklogFile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_abschluss_archiv.ps1')

try {
    $r = Invoke-AbschlussArchiv -MainRoot $MainRoot -Sprint $Sprint -BacklogFile $BacklogFile
    $r.Lines
    exit $r.Code
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
