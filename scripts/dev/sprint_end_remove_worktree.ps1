#Requires -Version 7.6
# sprint_end_remove_worktree.ps1 -- entfernt genau einen Arbeitsordner, wenn dabei nichts verloren geht. Eigene Datei, damit genau auf
# diesem Aufruf die Erlauben-Karte liegen kann (Frage-Regel in .claude/settings.json). Ohne die Regel haelt nichts einen Aufruf
# ohne das Ja des Owners auf; bis sie eingetragen ist, ruft nichts Verdrahtetes das Skript auf.
# Ohne -Remove nur ein Probelauf: nennt Gruende oder was geschaehe, aendert nichts. Es gibt keinen Zwang-Schalter.
# Mit -Remove: Plan-Dateien, die es nur dort gibt, nach .local/sprint-archive/<sprint>/worktrees/ kopieren und vergleichen,
# dann git worktree remove ohne --force, dann die eingespielten Zweige des Ordners mit branch -d. Zweige bei GitHub fasst es nie an.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
# Bibliothek: scripts/lib/sprint_end_cleanup.ps1. Test: scripts/dev/sprint_end_cleanup_test.ps1.
# Usage: .\scripts\dev\sprint_end_remove_worktree.ps1 -Path <Ordner>              (Probelauf)
#        .\scripts\dev\sprint_end_remove_worktree.ps1 -Path <Ordner> -Remove
#        -Sprint s12 ueberschreibt die Zeile "Sprint:" des Stands; -MainRoot, -AppRoot nur fuer den Test.
# Exit-Code 0 = entfernt (Probelauf: waere entfernbar), 1 = bleibt (Gruende in der Ausgabe), 2 = Fehler.
param([Parameter(Mandatory)][string]$Path, [switch]$Remove, [string]$Sprint, [string]$MainRoot, [string]$AppRoot)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_end_cleanup.ps1')

try {
    $main = Get-SprintMainRoot $MainRoot
    $target = ConvertTo-SprintClosePath $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $own = "$(git -C $PSScriptRoot rev-parse --show-toplevel)".Trim()
    $stand = Read-SprintCloseText (Get-SprintCloseStandFile $main '')
    $u = Get-SprintCloseWorktreeVerdict -Main $main -Path $target -Sessions (Get-SprintEndSessions $main $AppRoot) -StandText $stand `
        -Audit (Get-SprintCloseAudit $main) -OwnDir $own -AppRoot $AppRoot
    if ($u.Reasons.Count) {
        Write-Output "BLEIBT: $target"
        foreach ($g in $u.Reasons) { Write-Output "  - $g" }
        foreach ($f in $u.Plans) { Write-Output "  Plan nur in diesem Ordner: $f" }
        exit 1
    }
    $destination = if ($u.Plans.Count) { Join-Path (Get-SprintCloseArchiveDir $main (Get-SprintCloseInfo $main '' $Sprint).Name) "worktrees\$(Split-Path $target -Leaf)" }
    foreach ($f in $u.Plans) { Write-Output "Plan nur in diesem Ordner: $f -> $destination" }
    if (-not $Remove) {
        Write-Output "Probelauf, nichts geändert. Mit -Remove: $($u.Plans.Count) Plan-Datei(en) ins Archiv, Ordner $target entfernen, Zweige mit branch -d: $(if ($u.Branches.Count) { $u.Branches -join ', ' } else { 'keine' })."
        exit 0
    }
    $problems = @(Copy-SprintClosePlans $target $u.Plans $destination)
    if ($problems.Count) {
        Write-Output "BLEIBT: $target"
        foreach ($g in $problems) { Write-Output "  - $g" }
        exit 1
    }
    $out = @(& git -C $main worktree remove $target 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { Write-Output "BLEIBT: $target -- git lehnt ab: $($out -join ' ')"; exit 1 }
    Write-Output "ENTFERNT: $target"
    foreach ($b in $u.Branches) {
        $out = @(& git -C $main branch -d $b 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -eq 0) { Write-Output "  Zweig gelöscht: $b" } else { Write-Output "  Zweig bleibt: $b -- $($out -join ' ')" }
    }
    exit 0
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
