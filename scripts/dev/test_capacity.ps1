#Requires -Version 5.1
# Zeigt und setzt, wie viel dieser Rechner parallel prueft: Plaetze fuer n8n-Test-Substrate und Worker von db_test.ps1
# (Mechanik und Reihenfolge Umgebung > Einstellung > abgeleitet: scripts/lib/test_capacity.ps1). Die Einstellung liegt in
# .local/test_capacity.json im Haupt-Checkout und gilt fuer alle Worktrees und Hooks.
#
# Usage:
#   .\scripts\dev\test_capacity.ps1                          # aktuelle Werte samt Herkunft
#   .\scripts\dev\test_capacity.ps1 -Substrates 4            # Grenze fest setzen
#   .\scripts\dev\test_capacity.ps1 -DbWorkers 6             # db_test-Worker fest setzen
#   .\scripts\dev\test_capacity.ps1 -Substrates 0            # Einstellung entfernen -> wieder aus Docker abgeleitet
# Exit 0; Fehlbedienung (negativer Wert) wirft.
param([int]$Substrates = -1, [int]$DbWorkers = -1)

$ErrorActionPreference = 'Stop'
if ($Substrates -lt -1 -or $DbWorkers -lt -1) { throw 'Werte ab 0 (0 = Einstellung entfernen).' }
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_capacity.ps1')
. (Join-Path $PSScriptRoot '..\lib\db_test_parallel.ps1')

$file = Get-TestCapacityFile
if ($Substrates -ge 0 -or $DbWorkers -ge 0) {
    $s = Read-TestCapacitySettings $file
    foreach ($kv in @(@('substrates', $Substrates), @('db_workers', $DbWorkers))) {
        if ($kv[1] -gt 0) { $s[$kv[0]] = $kv[1] } elseif ($kv[1] -eq 0) { $s.Remove($kv[0]) }
    }
    New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
    $o = [ordered]@{}; foreach ($k in ($s.Keys | Sort-Object)) { $o[$k] = $s[$k] }
    [System.IO.File]::WriteAllText($file, ($o | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "Gespeichert in $file" -ForegroundColor Green
}

$set = Read-TestCapacitySettings $file
$d = Get-DockerResources
$from = { param($envName, $key) if ([int][Environment]::GetEnvironmentVariable($envName) -gt 0) { "Umgebung $envName" } elseif ($set.ContainsKey($key)) { 'Einstellung' } else { 'aus Docker abgeleitet' } }
Write-Host ("Docker: {0} Kerne, {1:N1} GB Speicher" -f $d.Cpu, ($d.MemBytes / 1GB))
Write-Host ("Substrat-Plaetze: {0} ({1})" -f (Get-SubstrateMaxParallel -Settings $set -Docker $d), (& $from 'N8NTEST_MAX_PARALLEL' 'substrates'))
$w = Get-DbTestWorkerCount -Setting (Get-DbTestWorkerSetting -Settings $set) -Cpu $d.Cpu -MemBytes $d.MemBytes
Write-Host ("db_test-Worker:   {0} ({1})" -f $w, (& $from 'DBTEST_WORKERS' 'db_workers'))
exit 0
