#Requires -Version 7.6
# live_update.ps1 -- Live-Update nach einem Release: Die Leitung startet es selbst, sobald das Release unterschrieben und
# veroeffentlicht ist (docs/reference/sessions.md *Release-Ablauf*). Startet `lifeagents update --version <Tag>` im master
# (losgeloest), wartet mit eigener Uhr, bis `lifeagents version` den Tag meldet, und zeigt danach `lifeagents doctor`.
# Vor dem Versionswechsel sichert das Update selbst (provisioning/lib/upgrade_guard.sh). Zugang: LIVE_INSTANCE_* aus der .env des
# Haupt-Checkouts ueber scripts/lib/live_read.ps1; Host, Nutzer und Schluessel erscheinen in keiner Ausgabe.
# Usage:
#   .\scripts\live_update.ps1 -Tag v0.54.0                  Update starten, warten (Standard 20 min), doctor
#   .\scripts\live_update.ps1 -Tag v0.54.0 -WaitOnly        nur warten und doctor (nach Exit 3, startet kein zweites Update)
#   Test statt Produktiv-System: -Local [-Project <name>] (lokaler Test-Verbund; ohne Release-Pruefung auf GitHub)
# Voraussetzungen: git-Tag vorhanden, GitHub-Release veroeffentlicht (kein Entwurf; `gh`), master laeuft.
# Exit-Code: 0 = Tag live und doctor ohne ROT; 1 = abgelehnt oder Ziel nicht erreichbar (nichts gestartet); 2 = Tag live, doctor
# meldet ROT; 3 = Frist um, Tag noch nicht live (das Update laeuft im Container weiter; danach -WaitOnly).
# Test der Bausteine: scripts/dev/live_update_test.ps1.
param(
    [Parameter(Mandatory)][string]$Tag,
    [ValidateRange(1, 30)][int]$MaxMinutes = 20,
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
        if ($LASTEXITCODE -ne 0) { Write-Fail "GitHub-Release $Tag nicht gefunden: erst Release-Lauf und Signatur (sign_release.ps1)."; exit 1 }
        if (($rel | ConvertFrom-Json).isDraft) { Write-Fail "Release $Tag ist noch ein Entwurf: erst unterschreiben und veroeffentlichen (sign_release.ps1)."; exit 1 }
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

if ($before -eq $Tag) { Write-Host "$Tag ist schon live; kein Update gestartet." -ForegroundColor Green }
elseif (-not $WaitOnly) {
    $r = Invoke-LiveRemote $t (Get-LiveUpdateCommand $t.Project $Tag)
    if ($r.Rc -ne 0) { Write-Fail "Update-Start abgelehnt (Exit $($r.Rc)); nichts gestartet."; exit 1 }
    Write-Host "$(Get-Date -Format 'HH:mm') Update auf $Tag gestartet; warte hoechstens $MaxMinutes min."
}

$w = Wait-LiveVersion -Tag $Tag -Probe $probe -MaxSeconds ($MaxMinutes * 60) -OnChange {
    param($v) Write-Host "$(Get-Date -Format 'HH:mm') Live: $(if ($v) { $v } else { 'nicht lesbar (Abbild-Wechsel?)' })"
}
if (-not $w.Reached) {
    Write-Host "Frist um nach $([int]($w.Seconds / 60)) min: Live meldet $(if ($w.Last) { $w.Last } else { 'keine Version' }), nicht $Tag. Das Update laeuft im Container weiter; erneut warten: .\scripts\live_update.ps1 -Tag $Tag -WaitOnly" -ForegroundColor Yellow
    exit 3
}
Write-Host "$Tag ist live (nach $([int]$w.Seconds) s). doctor:" -ForegroundColor Green
$d = Invoke-LiveRemote $t (Get-LiveDoctorCommand $t.Project)
$d.Lines
if ($d.Rc -ne 0) { Write-Fail "doctor meldet $($d.Rc) ROT."; exit 2 }
exit 0
