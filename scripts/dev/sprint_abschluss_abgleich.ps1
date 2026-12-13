#Requires -Version 7.6
# sprint_abschluss_abgleich.ps1 -- Sprint-Ende: vergleicht die Regeln am Rechner mit denen bei GitHub und nennt jede Abweichung als
# Fund. Liest GitHub ohne Anmeldung (60 Abrufe je Stunde, dieser Lauf braucht rund zehn) und holt origin/main.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
# Bibliothek: scripts/lib/sprint_abschluss_abgleich.ps1. Test: scripts/dev/sprint_abschluss_abgleich_test.ps1.
# Usage: .\scripts\dev\sprint_abschluss_abgleich.ps1 [-Eintragen]
#        -Eintragen schreibt je Fund eine Zeile ins Backlog; ohne ist der Lauf eine Probe. -MainRoot, -BacklogFile nur fuer den Test.
# Exit-Code 0 = ohne Fund, 1 = Fund, 2 = etwas nicht lesbar oder Fehler (nie als gruen werten).
param([switch]$Eintragen, [string]$MainRoot, [string]$BacklogFile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_abschluss_abgleich.ps1')

try {
    $main = Get-SprintMainRoot $MainRoot
    $r = Invoke-AbschlussAbgleich -MainRoot $main
    Write-Output "Regel-Abgleich: $($r.Funde.Count) Fund(e), $($r.Unlesbar.Count) nicht lesbar."
    foreach ($f in $r.Funde) { Write-Output "  FUND: $f" }
    foreach ($u in $r.Unlesbar) { Write-Output "  NICHT LESBAR: $u" }
    foreach ($h in $r.Hinweise) { Write-Output "  Hinweis: $h" }
    Write-Output "  Nicht vergleichbar (ohne Anmeldung nicht lesbar): $($r.Luecken -join '; ')."
    if ($Eintragen -and $r.Funde.Count) {
        Add-AbschlussFunde @($r.Funde | ForEach-Object { "Regel-Abgleich: $_" }) $main $BacklogFile
    }
    exit (Get-AbschlussExit $r.Funde.Count $r.Unlesbar.Count)
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
