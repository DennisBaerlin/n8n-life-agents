#Requires -Version 7.6
# sprint_end_archive.ps1 -- Sprint-Ende, letzter Schritt: Stand, Tagebuch, Register und Plaene ins Archiv und die Uebergabe-Datei
# schreiben. Vorher muss die Kette des Tagebuchs sauber sein, und Zahlen, Vergleich und Aufraeum-Liste des Sprints liegen im Archiv
# (sprint_end_numbers.ps1, sprint_end_compare.ps1, sprint_end_cleanup_card.ps1), jeder abgelegt nach dem letzten Einspielen des Sprints;
# fehlt einer oder ist er aelter, keine Uebergabe. Kopiert nur, ueberschreibt im Archiv nichts.
# Oben in der Uebergabe: offene Backlog-Zeilen mit der Quelle 'Rest s<n>' (liegen gebliebener Teil eines Sprint-Umfangs), dann die
# offenen Arbeitspakete. Gesehen wird nur, was eingetragen ist, nicht ob die Liste vollstaendig ist.
# Bibliothek: scripts/lib/sprint_end_archive.ps1. Test: scripts/dev/sprint_end_archive_test.ps1.
# Usage: .\scripts\dev\sprint_end_archive.ps1 [-Sprint s12]
#        -Sprint ueberschreibt die Zeile "Sprint:" des Stands; -MainRoot, -BacklogFile nur fuer den Test.
# Exit-Code 0 = archiviert und Uebergabe geschrieben, 1 = Tagebuch fehlerhaft (nichts archiviert), 2 = Stand, Tagebuch, Backlog,
#        Zahlen, Vergleich oder Aufraeum-Liste fehlt oder ist aelter als das letzte Einspielen, oder Fehler.
param([string]$Sprint, [string]$MainRoot, [string]$BacklogFile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_end_archive.ps1')

try {
    $r = Invoke-SprintCloseArchive -MainRoot $MainRoot -Sprint $Sprint -BacklogFile $BacklogFile
    $r.Lines
    exit $r.Code
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
