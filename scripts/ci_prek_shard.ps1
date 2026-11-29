#Requires -Version 5.1
# ci_prek_shard.ps1 -- Teil k von n der Commit-Haken fuer ci.yml: die Haken-IDs der Stufe pre-commit (wie prek sie selbst
# auflistet, `run --dry-run -v`) reihum auf n Teile, dann `prek run --all-files` mit genau diesen IDs. Ein neuer Haken landet so
# immer in genau einem Teil. Mehrere Runner statt Parallelitaet auf einem: die Haken sind rechenlastig, auf einem Runner mit vier
# Kernen bremsen sie sich gegenseitig (gemessen: 18,5 statt 20,6 Min trotz priority-Gruppe).
# Usage:  .\scripts\ci_prek_shard.ps1 -Shard 2/4            # Teil 2 von 4 fahren (Exit = Exit von prek)
#         .\scripts\ci_prek_shard.ps1 -Shard 2/4 -List      # nur die IDs des Teils als JSON (Selbsttest: scripts/dev/ci_prek_shard_test.ps1)
# SKIP (Umgebung) gilt wie bei prek selbst. Voraussetzung: prek im PATH.
param([Parameter(Mandatory)][string]$Shard, [switch]$List)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
if ($Shard -notmatch '^([1-9][0-9]*)/([1-9][0-9]*)$' -or [int]$Matches[1] -gt [int]$Matches[2]) { throw "Shard '$Shard' ungueltig (k/n mit 1 <= k <= n)." }
$k = [int]$Matches[1]; $n = [int]$Matches[2]
Push-Location (git -C $PSScriptRoot rev-parse --show-toplevel)
try {
    $dry = @(& prek run --all-files --hook-stage pre-commit --dry-run -v 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw "prek --dry-run scheiterte:`n$($dry -join "`n")" }
    $ids = @($dry | ForEach-Object { if ($_ -match '^- hook id:\s*(\S+)') { $Matches[1] } } | Select-Object -Unique)
    if (-not $ids) { throw 'prek --dry-run nannte keinen Haken.' }
    $mine = @(for ($i = 0; $i -lt $ids.Count; $i++) { if ($i % $n -eq $k - 1) { $ids[$i] } })
    if ($List) { ConvertTo-Json -InputObject @($mine) -Compress; exit 0 }
    Write-Host "Teil $k/$n`: $($mine.Count) von $($ids.Count) Haken"
    & prek run --all-files --hook-stage pre-commit --show-diff-on-failure -v @mine
    exit $LASTEXITCODE
} finally { Pop-Location }
