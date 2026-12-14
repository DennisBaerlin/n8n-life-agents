#Requires -Version 7.6
# sprint_end_cleanup_card.ps1 -- Sprint-Ende: die Liste zum Aufraeumen (Sessions, Arbeitsordner, Zweige lokal und bei GitHub). Zeigt nur
# an; einen Arbeitsordner entfernt allein scripts/dev/sprint_end_remove_worktree.ps1. Die Liste liegt danach auch als cleanup.txt im
# Sprint-Archiv: Ohne sie schreibt sprint_end_archive.ps1 keine Uebergabe.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
# Bibliothek: scripts/lib/sprint_end_cleanup.ps1. Test: scripts/dev/sprint_end_cleanup_test.ps1.
# Usage: .\scripts\dev\sprint_end_cleanup_card.ps1 [-LeadId local_...] [-NoFetch] [-Sprint s12]
#        -NoFetch nimmt den zuletzt geholten Stand von GitHub. -Sprint ueberschreibt die Zeile "Sprint:" des Stands.
#        -MainRoot, -AppRoot nur fuer den Test.
# Exit-Code 0 = Liste erstellt, 2 = Fehler.
param([string]$LeadId, [switch]$NoFetch, [string]$Sprint, [string]$MainRoot, [string]$AppRoot)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_end_cleanup.ps1')

try {
    $main = Get-SprintMainRoot $MainRoot
    # Wer die Leitung ist, sagt bis G1 Zeile 1 von .claude/lead_session.txt (wie in den Sperren).
    $leadFile = Join-Path $main '.claude\lead_session.txt'
    if (-not $LeadId) { $LeadId = @((Read-SprintCloseText $leadFile) -split "\r?\n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0] }
    $own = "$(git -C $PSScriptRoot rev-parse --show-toplevel)".Trim()
    $out = @(Get-SprintCloseCard -Main $main -Sessions (Get-SprintEndSessions $main $AppRoot) -StandText (Read-SprintCloseText (Get-SprintCloseStandFile $main '')) `
        -Protected (Read-SprintCloseProtected $main) -LeadId $LeadId -OwnDir $own -Fetch (-not $NoFetch) -AppRoot $AppRoot)
    $out
    Write-Output "Abgelegt: $(Save-SprintCloseArchiveText $main $Sprint 'cleanup.txt' $out)"
    exit 0
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
