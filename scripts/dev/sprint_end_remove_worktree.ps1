#Requires -Version 7.6
# sprint_end_remove_worktree.ps1 -- entfernt einen oder mehrere Arbeitsordner, wenn dabei nichts verloren geht. Eigene Datei, damit genau
# auf diesem Aufruf die Erlauben-Karte liegen kann (Frage-Regel in .claude/settings.json); alle Ordner der Aufraeum-Karte in einem Aufruf,
# damit eine Karte je Sprint genuegt. Ohne die Regel haelt nichts einen Aufruf ohne das Ja des Owners auf; bis sie eingetragen ist, ruft
# nichts Verdrahtetes das Skript auf.
# Ohne -Remove nur ein Probelauf: nennt Gruende oder was geschaehe, aendert nichts. Es gibt keinen Zwang-Schalter.
# Mit -Remove je Ordner: Plan-Dateien, die es nur dort gibt, nach .local/sprint-archive/<sprint>/worktrees/ kopieren und vergleichen,
# dann git worktree remove ohne --force, dann die eingespielten Zweige des Ordners mit branch -d. Zweige bei GitHub fasst es nie an.
# Jeder Ordner bekommt sein eigenes Urteil; ein bleibender Ordner oder ein Fehler bei einem haelt die uebrigen nicht auf.
# Noch nicht in Betrieb: Die Sprint-Ende-Pruefung, die gilt, ist scripts/dev/sprint_end_check.ps1.
# Bibliothek: scripts/lib/sprint_end_cleanup.ps1. Test: scripts/dev/sprint_end_cleanup_test.ps1.
# Usage: .\scripts\dev\sprint_end_remove_worktree.ps1 -Path <Ordner>[,<Ordner>...]              (Probelauf)
#        .\scripts\dev\sprint_end_remove_worktree.ps1 -Path <Ordner>[,<Ordner>...] -Remove
#        Mehrere Ordner als Komma-Liste voller Pfade (pwsh -File uebergibt -Path a,b als einen Text, darum teilt das Skript selbst);
#        ein einzelner Ordner darf relativ sein. Ein vorhandener Ordner mit Komma im Namen bleibt ganz.
#        -Sprint s12 ueberschreibt die Zeile "Sprint:" des Stands; -MainRoot, -AppRoot nur fuer den Test.
# Exit-Code 0 = alle entfernt (Probelauf: alle waeren entfernbar), 1 = mindestens einer bleibt, 2 = mindestens ein Fehler.
param([Parameter(Mandatory)][string[]]$Path, [switch]$Remove, [string]$Sprint, [string]$MainRoot, [string]$AppRoot)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_end_cleanup.ps1')

# -> Code (0 entfernt bzw. entfernbar, 1 bleibt) und Lines. Als Objekt: Write-Output und return mischten sich sonst im Ergebnis.
function Invoke-RemoveOne([string]$Target) {
    $L = [System.Collections.Generic.List[string]]::new()
    $done = { param($Code) [pscustomobject]@{ Code = $Code; Lines = $L.ToArray() } }
    # Urteil von worktree_audit fuer genau diesen Ordner, unmittelbar vor dem Entfernen: Ein frueher entfernter Ordner derselben Liste
    # oder ein Commit dazwischen gilt damit schon. Kein Urteil (kein Worktree, Liste nicht lesbar) haelt den Ordner.
    $audit = Get-SprintCloseAudit $main @($Target)
    $u = Get-SprintCloseWorktreeVerdict -Main $main -Path $Target -Sessions $sessions -StandText $stand -Protected $protected `
        -Audit $audit -OwnDir $own -AppRoot $AppRoot
    if ($u.Reasons.Count) {
        $L.Add("BLEIBT: $Target")
        foreach ($g in $u.Reasons) { $L.Add("  - $g") }
        foreach ($f in $u.Plans) { $L.Add("  Plan nur in diesem Ordner: $f") }
        return (& $done 1)
    }
    $destination = if ($u.Plans.Count) { Join-Path (Get-SprintCloseArchiveDir $main (Get-SprintCloseInfo $main '' $Sprint).Name) "worktrees\$(Split-Path $Target -Leaf)" }
    foreach ($f in $u.Plans) { $L.Add("Plan nur in diesem Ordner: $f -> $destination") }
    if (-not $Remove) {
        $L.Add("Probelauf, nichts geändert. Mit -Remove: $($u.Plans.Count) Plan-Datei(en) ins Archiv, Ordner $Target entfernen, Zweige mit branch -d: $(if ($u.Branches.Count) { $u.Branches -join ', ' } else { 'keine' }).")
        return (& $done 0)
    }
    $problems = @(Copy-SprintClosePlans $Target $u.Plans $destination)
    if ($problems.Count) {
        $L.Add("BLEIBT: $Target")
        foreach ($g in $problems) { $L.Add("  - $g") }
        return (& $done 1)
    }
    $out = @(& git -C $main worktree remove $Target 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { $L.Add("BLEIBT: $Target -- git lehnt ab: $($out -join ' ')"); return (& $done 1) }
    $L.Add("ENTFERNT: $Target")
    foreach ($b in $u.Branches) {
        $out = @(& git -C $main branch -d $b 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -eq 0) { $L.Add("  Zweig gelöscht: $b") } else { $L.Add("  Zweig bleibt: $b -- $($out -join ' ')") }
    }
    return (& $done 0)
}

try {
    $main = Get-SprintMainRoot $MainRoot
    $own = "$(git -C $PSScriptRoot rev-parse --show-toplevel)".Trim()
    $stand = Read-SprintCloseText (Get-SprintCloseStandFile $main '')
    $protected = Read-SprintCloseProtected $main
    $sessions = Get-SprintEndSessions $main $AppRoot
} catch {
    Write-Output "FEHLER: $($_.Exception.Message)"
    exit 2
}
# In einer Liste muss jedes Stueck ein voller Pfad sein: Sonst koennte ein Teil eines Namens mit Komma einen anderen, echten Ordner
# treffen; ein relatives Stueck verwirft darum den ganzen Eintrag. Ein voller Pfad, der sich nicht aufloesen laesst, ist ein Fehler fuer
# sich, die uebrigen laufen weiter. Doppelt genannte Ordner (anders geschrieben) zaehlen einmal.
$worst = 0
$targets = [System.Collections.Generic.List[string]]::new()
foreach ($item in $Path) {
    $parts = if (Test-Path -LiteralPath $item -PathType Container) { @($item) } else { @($item -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    if ($parts.Count -gt 1 -and @($parts | Where-Object { -not [System.IO.Path]::IsPathFullyQualified($_) }).Count) {
        Write-Output "FEHLER: ${item}: in einer Komma-Liste muss jeder Ordner ein voller Pfad sein; nichts aus diesem Eintrag geprüft."
        $worst = 2
        continue
    }
    foreach ($p in $parts) {
        try { $full = ConvertTo-SprintClosePath $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) }
        catch { Write-Output "FEHLER: ${p}: $($_.Exception.Message)"; $worst = 2; continue }
        if (-not ($targets -contains $full)) { $targets.Add($full) }
    }
}
if (-not $targets.Count -and -not $worst) { Write-Output 'FEHLER: -Path ohne Ordner.'; exit 2 }
foreach ($target in $targets) {
    try {
        $r = Invoke-RemoveOne $target
        foreach ($l in $r.Lines) { Write-Output $l }
        $worst = [Math]::Max($worst, $r.Code)
    } catch {
        Write-Output "FEHLER: ${target}: $($_.Exception.Message)"
        $worst = 2
    }
}
exit $worst
