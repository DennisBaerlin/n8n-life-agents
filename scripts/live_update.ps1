#Requires -Version 7.6
# live_update.ps1 -- Live-Update nach einem Release: Die Leitung startet es selbst, sobald das Release unterschrieben und
# veroeffentlicht ist (docs/reference/sessions.md *Release-Ablauf*). Startet `lifeagents update --version <Tag>` im master
# (losgeloest, Ausgabe in ein eigenes Update-Protokoll), prueft binnen -StartSeconds, ob das Protokoll entsteht, wartet dann mit
# eigener Uhr, bis `lifeagents version` den Tag meldet, und zeigt danach `lifeagents doctor`.
# Vor dem Versionswechsel sichert das Update selbst (provisioning/lib/upgrade_guard.sh). Zugang: LIVE_INSTANCE_* aus der .env des
# Haupt-Checkouts ueber scripts/lib/live_read.ps1; Host, Nutzer und Schluessel erscheinen in keiner Ausgabe.
# Usage:
#   .\scripts\live_update.ps1 -Tag v0.54.0                  Update starten, Anlauf pruefen, warten (Standard 20 min), doctor
#   .\scripts\live_update.ps1 -Tag v0.54.0 -WaitOnly        nur warten und doctor (nach Exit 3, startet kein zweites Update)
#   Test statt Produktiv-System: -Local [-Project <name>] (lokaler Test-Verbund; ohne Release-Pruefung auf GitHub)
# Voraussetzungen: git-Tag vorhanden, GitHub-Release veroeffentlicht (kein Entwurf; `gh`), master laeuft.
# Exit-Code: 0 = Tag live und doctor ohne ROT; 1 = abgelehnt, Ziel nicht erreichbar, nicht angelaufen (kein Protokoll) oder laut
# Protokoll abgebrochen; 2 = Tag live, doctor meldet ROT; 3 = Frist um, Tag noch nicht live (das Update laeuft im Container
# weiter; danach -WaitOnly).
# Test: scripts/dev/live_update_test.ps1.
param(
    [Parameter(Mandatory)][string]$Tag,
    [ValidateRange(1, 30)][int]$MaxMinutes = 20,
    [ValidateRange(10, 120)][int]$StartSeconds = 90,
    [switch]$WaitOnly,
    [switch]$Local,
    [string]$Project = 'lifeagents'
)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\live_update.ps1')

function Write-Fail([string]$Text) { Write-Host $Text -ForegroundColor Red }

if (-not (Test-LiveUpdateTag $Tag)) { Write-Fail "Tag '$Tag' hat nicht das Format vX.Y.Z (oder vX.Y.Z-rc.N)."; exit 1 }
$main = Split-Path ([string](& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir)) -Parent
& git -C $main rev-parse -q --verify "refs/tags/$Tag" *> $null
if ($LASTEXITCODE -ne 0) { Write-Fail "Tag $Tag gibt es im Repo nicht (git fetch --tags?)."; exit 1 }

if ($Local) { $t = New-LiveTarget 'local' $Project }
else {
    if (-not $WaitOnly) {
        $rel = & gh release view $Tag --json isDraft 2>$null
        if ($LASTEXITCODE -ne 0) { Write-Fail "GitHub-Release $Tag nicht gefunden: erst Release-Lauf und Signatur (release.yml, Job sign)."; exit 1 }
        if (($rel | ConvertFrom-Json).isDraft) { Write-Fail "Release $Tag ist noch ein Entwurf: erst den Job sign in release.yml abwarten (er laeuft ohne eigenen Klick)."; exit 1 }
    }
    $acc = Get-LiveAccess $main
    if (-not $acc) { Write-Fail 'LIVE_INSTANCE_HOST oder LIVE_INSTANCE_SSH_KEY fehlt in der .env des Haupt-Checkouts.'; exit 1 }
    $t = New-LiveTarget 'ssh' $Project $acc
}

$probe = {
    $r = Invoke-LiveRemote $t (Get-LiveVersionCommand $t.Project)
    if ($r.Rc -ne 0) { return $null }
    ConvertFrom-LiveVersionOutput $r.Lines
}

try { Get-LiveRuntime $t | Out-Null } catch { Write-Fail "Ziel nicht bereit: $($_.Exception.Message)"; exit 1 }
$before = & $probe
Write-Host "Live vorher: $(if ($before) { $before } else { 'keine Versionsangabe' })"

$log = ''
$logProbe = {
    $r = Invoke-LiveRemote $t (Get-LiveUpdateLogCommand $t.Project $log)
    ConvertFrom-LiveUpdateLog $r.Rc $r.Lines
}
function Write-Aborted([string]$Why) { Write-Fail "Update abgebrochen: $Why (Protokoll im master: $log)" }

if ($before -eq $Tag) { Write-Host "$Tag ist schon live; kein Update gestartet." -ForegroundColor Green }
elseif (-not $WaitOnly) {
    $log = Get-LiveUpdateLogPath ([datetime]::UtcNow)
    $r = Invoke-LiveRemote $t (Get-LiveUpdateCommand $t.Project $Tag $log)
    if ($r.Rc -ne 0) { Write-Fail "Update-Start abgelehnt (Exit $($r.Rc)); nichts gestartet."; exit 1 }
    Write-Host "$(Get-Date -Format 'HH:mm') Update auf $Tag angestossen; pruefe den Anlauf (hoechstens $StartSeconds s)."
    $s = Wait-LiveUpdateStart -Probe $logProbe -MaxSeconds $StartSeconds
    switch ($s.Result) {
        'ohne-protokoll' {
            Write-Fail "FEHLSTART: Nach $($s.Seconds) s gibt es im master kein Protokoll $log. Das Update ist nicht angelaufen, live ist weiter $(if ($before) { $before } else { 'der alte Stand' }). Zustand pruefen (laeuft der master, ist Platz frei?), dann erneut: .\scripts\live_update.ps1 -Tag $Tag"
            exit 1
        }
        'fehlgeschlagen' { Write-Aborted $s.Detail; exit 1 }
        'unklar' { Write-Host "Protokoll nach $($s.Seconds) s nicht lesbar; warte auf die Version." -ForegroundColor Yellow }
        default { Write-Host "$(Get-Date -Format 'HH:mm') Update laeuft (Protokoll im master: $log); warte hoechstens $MaxMinutes min." }
    }
}

$failure = {
    if (-not $log) { return $null }
    $s = & $logProbe
    if ($s.State -eq 'fehler') { $s.Detail }
}
$w = Wait-LiveVersion -Tag $Tag -Probe $probe -Failure $failure -MaxSeconds ($MaxMinutes * 60) -OnChange {
    param($v) Write-Host "$(Get-Date -Format 'HH:mm') Live: $(if ($v) { $v } else { 'nicht lesbar (Abbild-Wechsel?)' })"
}
if ($w.Failure) { Write-Aborted $w.Failure; exit 1 }
if (-not $w.Reached) {
    Write-Host "Frist um nach $([int]($w.Seconds / 60)) min: Live meldet $(if ($w.Last) { $w.Last } else { 'keine Version' }), nicht $Tag. Das Update laeuft im Container weiter; erneut warten: .\scripts\live_update.ps1 -Tag $Tag -WaitOnly" -ForegroundColor Yellow
    exit 3
}
Write-Host "$Tag ist live (nach $([int]$w.Seconds) s). doctor:" -ForegroundColor Green
$d = Invoke-LiveRemote $t (Get-LiveDoctorCommand $t.Project)
$d.Lines
if ($d.Rc -ne 0) { Write-Fail "doctor meldet $($d.Rc) ROT."; exit 2 }
exit 0
