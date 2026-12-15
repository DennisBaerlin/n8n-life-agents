#Requires -Version 7.6
# sprint_integ_worktree.ps1 -- legt den Sammel-Ordner eines Sprints an: Zweig integ/<sprint> als Arbeitsordner
# <Haupt-Checkout>\.claude\worktrees\integ-<sprint>, dazu die .env des Haupt-Checkouts (ohne sie bricht jeder Testlauf dort ab).
# Der Name ist fest: Abzweig (scripts/lib/sprint_start.ps1, Get-SprintBase), Einspielen (sprint_merge.ps1) und Messreihe
# (scripts/lib/sprint_end_series.ps1) suchen nur integ/<sprint>.
# Gibt es den Zweig schon, wird er ausgecheckt; gibt es nur origin/integ/<sprint> (frischer Checkout, lokaler Zweig geloescht),
# wird der lokale Zweig von dort angelegt (Stand des letzten Abrufs, kein git fetch hier); sonst ab -From (Vorgabe main). -From
# bei vorhandenem Zweig: Exit 1. Lehnt ab, wenn die .env im Haupt-Checkout fehlt, der Ordner schon da ist oder der Zweig in einem
# anderen Ordner ausgecheckt ist; ueberschreibt nie eine vorhandene .env.
# Test: scripts/dev/sprint_integ_worktree_test.ps1.
# Usage: .\scripts\dev\sprint_integ_worktree.ps1 -Sprint s13 [-From <ref>]
#        -MainRoot nur fuer den Test.
# Exit-Code 0 = angelegt; 1 = abgelehnt oder Fehlbedienung; 2 = Fehler, etwa git (Grund auf stderr).
param([string]$Sprint, [string]$From, [string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')
# Ablehnung (Exit 1) von einem Fehler (Exit 2) trennen, wie sprint_merge.ps1.
class SprintIntegRejected : System.Exception { SprintIntegRejected([string]$m) : base($m) {} }
function Stop-SprintInteg([string]$Message) { throw [SprintIntegRejected]::new($Message) }

try {
    if ($Sprint -cnotmatch '^s[0-9]{1,3}\z') { Stop-SprintInteg "-Sprint '$Sprint' ungültig (erwartet s<Zahl>, z. B. s13)." }
    $main = Get-SprintMainRoot $MainRoot
    $branch = "integ/$Sprint"
    $dir = Join-Path $main ".claude\worktrees\integ-$Sprint"
    $envFile = Join-Path $main '.env'
    if (-not [System.IO.File]::Exists($envFile)) { Stop-SprintInteg ".env fehlt im Haupt-Checkout ($envFile); erst anlegen (scripts/setup_dev_env.ps1), dann den Sammel-Ordner." }
    if (Test-Path -LiteralPath $dir) { Stop-SprintInteg "Ordner $dir gibt es schon; nichts geändert." }
    $list = @(& git -C $main worktree list --porcelain)
    if ($LASTEXITCODE -ne 0) { throw 'git worktree list fehlgeschlagen.' }
    $path = ''
    foreach ($line in $list) {
        if ("$line".StartsWith('worktree ', [StringComparison]::Ordinal)) { $path = "$line".Substring(9) }
        elseif ("$line" -ceq "branch refs/heads/$branch") { Stop-SprintInteg "Zweig $branch ist schon in $path ausgecheckt; nichts geändert." }
    }
    $null = & git -C $main rev-parse --verify --quiet "refs/heads/$branch" 2>$null
    $exists = $LASTEXITCODE -eq 0
    $null = & git -C $main rev-parse --verify --quiet "refs/remotes/origin/$branch" 2>$null
    $onOrigin = $LASTEXITCODE -eq 0
    $remote = -not $exists -and $onOrigin
    # Ein zweiter Sammel-Zweig ab main neben dem bei GitHub verloere das schon Eingespielte, und das Hochladen scheiterte; ebenso ein
    # lokaler, der hinter origin liegt (etwa nach Einspielen aus einem anderen Clone).
    if ($exists -and $onOrigin) {
        $null = & git -C $main merge-base --is-ancestor "refs/remotes/origin/$branch" "refs/heads/$branch" 2>$null
        if ($LASTEXITCODE -eq 1) { Stop-SprintInteg "Lokaler Zweig $branch enthält origin/$branch nicht (Stand des letzten Abrufs): erst zusammenführen oder klären; nichts geändert." }
        if ($LASTEXITCODE -ne 0) { throw "git merge-base fehlgeschlagen (Exit $LASTEXITCODE)." }
    }
    if (($exists -or $remote) -and $From) { Stop-SprintInteg "Zweig $branch gibt es schon$(if ($remote) { ' bei origin' }); -From weglassen, er wird so genommen." }
    $base = if ($remote) { "origin/$branch" } elseif ($From) { $From } else { 'main' }
    $gitArgs = if ($exists) { @('worktree', 'add', '-q', $dir, $branch) } else { @('worktree', 'add', '-q', '--no-track', '-b', $branch, $dir, $base) }
    $out = @(& git -C $main @gitArgs 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "git $($gitArgs -join ' ') fehlgeschlagen: $(@($out | ForEach-Object { "$_" }) -join ' | ')" }
    # Copy ohne Ueberschreiben: Bringt der Zweig eine eigene .env mit, bleibt sie, und der Aufruf meldet es.
    $target = Join-Path $dir '.env'
    if ([System.IO.File]::Exists($target)) { Stop-SprintInteg "In $dir liegt schon eine .env (aus dem Zweig); nicht überschrieben. Ordner ist angelegt, .env prüfen." }
    [System.IO.File]::Copy($envFile, $target, $false)
    $head = "$(& git -C $dir rev-parse --short=12 HEAD)".Trim()
    Write-Output "Sammel-Ordner angelegt: $dir (Zweig $branch $(if ($exists) { 'ausgecheckt' } else { "neu ab $base$(if ($remote) { ', Stand des letzten Abrufs' })" }), Stand $head), .env kopiert."
} catch [SprintIntegRejected] {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
} catch {
    [Console]::Error.WriteLine("FEHLER: $($_.Exception.Message)")
    exit 2
}
exit 0
