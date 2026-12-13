#Requires -Version 7.6
# sprint_abschluss_ordner_weg.ps1 -- entfernt genau einen Arbeitsordner, wenn dabei nichts verloren geht. Eigene Datei, damit genau auf
# diesem Aufruf die Erlauben-Karte liegen kann (Frage-Regel in .claude/settings.json). Ohne die Regel haelt nichts einen Aufruf
# ohne das Ja des Owners auf; bis sie eingetragen ist, ruft nichts Verdrahtetes das Skript auf.
# Ohne -Entfernen nur ein Probelauf: nennt Gruende oder was geschaehe, aendert nichts. Es gibt keinen Zwang-Schalter.
# Mit -Entfernen: Plan-Dateien, die es nur dort gibt, nach .local/sprint-archiv/<sprint>/arbeitsordner/ kopieren und vergleichen,
# dann git worktree remove ohne --force, dann die eingespielten Zweige des Ordners mit branch -d. Zweige bei GitHub fasst es nie an.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
# Bibliothek: scripts/lib/sprint_abschluss_aufraeumen.ps1. Test: scripts/dev/sprint_abschluss_karte_test.ps1.
# Usage: .\scripts\dev\sprint_abschluss_ordner_weg.ps1 -Pfad <Ordner>              (Probelauf)
#        .\scripts\dev\sprint_abschluss_ordner_weg.ps1 -Pfad <Ordner> -Entfernen
#        -Sprint s12 ueberschreibt die Zeile "Sprint:" des Stands; -MainRoot, -AppRoot nur fuer den Test.
# Exit-Code 0 = entfernt (Probelauf: waere entfernbar), 1 = bleibt (Gruende in der Ausgabe), 2 = Fehler.
param([Parameter(Mandatory)][string]$Pfad, [switch]$Entfernen, [string]$Sprint, [string]$MainRoot, [string]$AppRoot)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_abschluss_aufraeumen.ps1')

try {
    $main = Get-SprintMainRoot $MainRoot
    $path = ConvertTo-AbschlussPfad $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Pfad)
    $own = "$(git -C $PSScriptRoot rev-parse --show-toplevel)".Trim()
    $stand = Read-AbschlussText (Get-AbschlussStandFile $main '')
    $u = Get-AbschlussOrdnerUrteil -Main $main -Path $path -Sessions (Get-SprintEndSessions $main $AppRoot) -StandText $stand `
        -Audit (Get-AbschlussAudit $main) -Eigener $own -AppRoot $AppRoot
    if ($u.Gruende.Count) {
        Write-Output "BLEIBT: $path"
        foreach ($g in $u.Gruende) { Write-Output "  - $g" }
        foreach ($f in $u.Plaene) { Write-Output "  Plan nur in diesem Ordner: $f" }
        exit 1
    }
    $ziel = if ($u.Plaene.Count) { Join-Path (Get-AbschlussArchivDir $main (Get-AbschlussSprint $main '' $Sprint).Name) "arbeitsordner\$(Split-Path $path -Leaf)" }
    foreach ($f in $u.Plaene) { Write-Output "Plan nur in diesem Ordner: $f -> $ziel" }
    if (-not $Entfernen) {
        Write-Output "Probelauf, nichts geändert. Mit -Entfernen: $($u.Plaene.Count) Plan-Datei(en) ins Archiv, Ordner $path entfernen, Zweige mit branch -d: $(if ($u.Zweige.Count) { $u.Zweige -join ', ' } else { 'keine' })."
        exit 0
    }
    $problems = @(Copy-AbschlussPlaene $path $u.Plaene $ziel)
    if ($problems.Count) {
        Write-Output "BLEIBT: $path"
        foreach ($g in $problems) { Write-Output "  - $g" }
        exit 1
    }
    $out = @(& git -C $main worktree remove $path 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { Write-Output "BLEIBT: $path -- git lehnt ab: $($out -join ' ')"; exit 1 }
    Write-Output "ENTFERNT: $path"
    foreach ($b in $u.Zweige) {
        $out = @(& git -C $main branch -d $b 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -eq 0) { Write-Output "  Zweig gelöscht: $b" } else { Write-Output "  Zweig bleibt: $b -- $($out -join ' ')" }
    }
    exit 0
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
