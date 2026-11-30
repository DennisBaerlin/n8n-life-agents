#Requires -Version 5.1
# ci_prek_shard.ps1 -- Teil k von n der Commit-Haken fuer ci.yml: die Haken-IDs der Stufe pre-commit (wie prek sie selbst
# auflistet, `run --dry-run -v`), nach Gewicht auf n Teile verteilt (der schwerste Haken in den leichtesten Teil), dann
# `prek run --all-files` mit genau diesen IDs. Ein neuer Haken landet so immer in genau einem Teil. Mehrere Runner statt
# Parallelitaet auf einem: die Haken sind rechenlastig, auf einem Runner mit vier Kernen bremsen sie sich gegenseitig.
# Usage:  .\scripts\ci_prek_shard.ps1 -Shard 2/6            # Teil 2 von 6 fahren (Exit = Exit von prek)
#         .\scripts\ci_prek_shard.ps1 -Shard 2/6 -List      # nur die IDs des Teils als JSON (Selbsttest: scripts/dev/ci_prek_shard_test.ps1)
# SKIP (Umgebung) gilt wie bei prek selbst. Voraussetzung: prek im PATH.
param([Parameter(Mandatory)][string]$Shard, [switch]$List)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
if ($Shard -notmatch '^([1-9][0-9]*)/([1-9][0-9]*)$' -or [int]$Matches[1] -gt [int]$Matches[2]) { throw "Shard '$Shard' ungueltig (k/n mit 1 <= k <= n)." }
$k = [int]$Matches[1]; $n = [int]$Matches[2]
# Richtwert Sekunden je Haken auf dem Windows-Runner (prek -v im ci-Lauf 46321563275); nur die schweren, alle anderen zaehlen 10.
# Nur fuer die Verteilung: eine falsche Zahl macht die Teile ungleich, nie unvollstaendig. Die echte Dauer meldet job-budget.
$Weight = @{
    'workflow-drift-test' = 300; 'privacy-review-hook-test' = 245; 'guard-gate-test' = 130; 'container-lock-test' = 30; 'hook-autoload-lint-test' = 176; 'shellcheck' = 161
    'release-pin-guard-test' = 151; 'ps-lint' = 133; 'privacy-lint-test' = 115; 'sqlfluff-lint' = 79; 'capabilities-catalog' = 65
    'main-push-guard-test' = 63; 'owner-window-hook-test' = 61; 'hook-autoload-lint' = 61; 'size-lint-test' = 54; 'app-window-hook-test' = 51
}
Push-Location (git -C $PSScriptRoot rev-parse --show-toplevel)
try {
    $dry = @(& prek run --all-files --hook-stage pre-commit --dry-run -v 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw "prek --dry-run scheiterte:`n$($dry -join "`n")" }
    $ids = @($dry | ForEach-Object { if ($_ -match '^- hook id:\s*(\S+)') { $Matches[1] } } | Select-Object -Unique)
    if (-not $ids) { throw 'prek --dry-run nannte keinen Haken.' }
    $bins = @(for ($i = 0; $i -lt $n; $i++) { [pscustomobject]@{ Sum = 0; Ids = New-Object System.Collections.Generic.List[string] } })
    $order = @(for ($i = 0; $i -lt $ids.Count; $i++) { [pscustomobject]@{ Id = $ids[$i]; Pos = $i; W = $(if ($Weight.ContainsKey($ids[$i])) { $Weight[$ids[$i]] } else { 10 }) } })
    foreach ($h in ($order | Sort-Object @{ Expression = 'W'; Descending = $true }, Pos)) {
        $b = $bins | Sort-Object Sum, { [array]::IndexOf($bins, $_) } | Select-Object -First 1
        $b.Ids.Add($h.Id); $b.Sum += $h.W
    }
    # Im Teil wieder in der Reihenfolge der Konfiguration (die priority-Gruppen gelten weiter).
    $mine = @($ids | Where-Object { $bins[$k - 1].Ids.Contains($_) })
    if ($List) { ConvertTo-Json -InputObject @($mine) -Compress; exit 0 }
    Write-Host "Teil $k/$n`: $($mine.Count) von $($ids.Count) Haken, Richtwert $($bins[$k - 1].Sum) s"
    & prek run --all-files --hook-stage pre-commit --show-diff-on-failure -v @mine
    exit $LASTEXITCODE
} finally { Pop-Location }
