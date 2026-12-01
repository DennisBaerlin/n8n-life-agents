#Requires -Version 7.6
# Parallel-Grenzen aus scripts/lib/test_capacity.ps1 an erfundenen Docker-Werten: Umgebung > Einstellung > abgeleitet, Ableitung
# aus Speicher und Kernen (8 GB wie heute = 2 Plaetze, mehr Speicher = mehr Plaetze ohne Code-Aenderung), Einstellungsdatei
# lesen/kaputt. Kein Docker.
# Usage: .\scripts\dev\test_capacity_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_capacity.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
function D([int]$Cpu, [double]$Gb) { [pscustomobject]@{ Cpu = $Cpu; MemBytes = [long]($Gb * 1GB) } }

$v = Get-SubstrateSlotsFromDocker -Cpu 12 -MemBytes ([long](7.6 * 1GB))
Check 'heutiger Rechner (12 Kerne, 7,6 GB) = 2 Plaetze' ($v -eq 2) "$v"
$v = Get-SubstrateSlotsFromDocker -Cpu 12 -MemBytes 16GB
Check '16 GB = 4 Plaetze (Kerne deckeln: 12/3)' ($v -eq 4) "$v"
$v = Get-SubstrateSlotsFromDocker -Cpu 24 -MemBytes 16GB
Check '16 GB, 24 Kerne = 7 Plaetze (Speicher deckelt)' ($v -eq 7) "$v"
$v = Get-SubstrateSlotsFromDocker -Cpu 4 -MemBytes 4GB
Check 'kleiner Rechner faellt nie unter 2' ($v -eq 2) "$v"
$v = Get-SubstrateSlotsFromDocker
Check 'Docker unbekannt = 2' ($v -eq 2) "$v"

$v = Get-SubstrateMaxParallel -EnvValue '5' -Settings @{ substrates = 3 } -Docker (D 12 32)
Check 'Umgebung gewinnt' ($v -eq 5) "$v"
$v = Get-SubstrateMaxParallel -EnvValue '' -Settings @{ substrates = 3 } -Docker (D 12 32)
Check 'Einstellung vor Ableitung' ($v -eq 3) "$v"
$v = Get-SubstrateMaxParallel -EnvValue '' -Settings @{} -Docker (D 12 16)
Check 'ohne beides abgeleitet' ($v -eq 4) "$v"
Check 'db-Worker: Umgebung' ((Get-DbTestWorkerSetting -EnvValue '3' -Settings @{ db_workers = 5 }) -eq 3) ''
Check 'db-Worker: Einstellung' ((Get-DbTestWorkerSetting -EnvValue '' -Settings @{ db_workers = 5 }) -eq 5) ''
Check 'db-Worker: ohne beides 0 (= ableiten)' ((Get-DbTestWorkerSetting -EnvValue '' -Settings @{}) -eq 0) ''

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) "test_capacity_$PID.json"
try {
    [System.IO.File]::WriteAllText($tmp, '{"substrates":4,"db_workers":0}', (New-Object System.Text.UTF8Encoding($false)))
    $s = Read-TestCapacitySettings $tmp
    Check 'Datei: Wert gelesen, 0 zaehlt als nicht gesetzt' ($s['substrates'] -eq 4 -and -not $s.ContainsKey('db_workers')) "$($s.Keys -join ',')"
    [System.IO.File]::WriteAllText($tmp, '{kaputt', (New-Object System.Text.UTF8Encoding($false)))
    $s = Read-TestCapacitySettings $tmp 6>$null
    Check 'kaputte Datei = keine Einstellung' ($s.Count -eq 0) "$($s.Count)"
    Check 'fehlende Datei = keine Einstellung' ((Read-TestCapacitySettings "$tmp.fehlt").Count -eq 0) ''
} finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
