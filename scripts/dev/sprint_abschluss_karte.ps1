#Requires -Version 7.6
# sprint_abschluss_karte.ps1 -- Sprint-Ende: die Liste zum Aufraeumen (Sessions, Arbeitsordner, Zweige lokal und bei GitHub). Zeigt nur
# an; einen Arbeitsordner entfernt allein scripts/dev/sprint_abschluss_ordner_weg.ps1.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
# Bibliothek: scripts/lib/sprint_abschluss_aufraeumen.ps1. Test: scripts/dev/sprint_abschluss_karte_test.ps1.
# Usage: .\scripts\dev\sprint_abschluss_karte.ps1 [-LeitungId local_...] [-NoFetch]
#        -NoFetch nimmt den zuletzt geholten Stand von GitHub. -MainRoot, -AppRoot nur fuer den Test.
# Exit-Code 0 = Liste erstellt, 2 = Fehler.
param([string]$LeitungId, [switch]$NoFetch, [string]$MainRoot, [string]$AppRoot)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_abschluss_aufraeumen.ps1')

try {
    $main = Get-SprintMainRoot $MainRoot
    # Wer die Leitung ist, sagt bis G1 Zeile 1 von .claude/lead_session.txt (wie in den Sperren).
    $leadFile = Join-Path $main '.claude\lead_session.txt'
    if (-not $LeitungId) { $LeitungId = @((Read-AbschlussText $leadFile) -split "\r?\n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0] }
    $own = "$(git -C $PSScriptRoot rev-parse --show-toplevel)".Trim()
    Get-AbschlussKarte -Main $main -Sessions (Get-SprintEndSessions $main $AppRoot) -StandText (Read-AbschlussText (Get-AbschlussStandFile $main '')) `
        -LeitungId $LeitungId -Eigener $own -Fetch (-not $NoFetch) -AppRoot $AppRoot
    exit 0
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
