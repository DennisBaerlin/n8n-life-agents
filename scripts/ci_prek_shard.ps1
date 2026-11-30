#Requires -Version 5.1
# ci_prek_shard.ps1 -- Teil k von n der prek-Haken fuer ci.yml: die Haken der Stufen pre-commit und manual (wie prek sie selbst
# auflistet, `run --dry-run -v`), nach Gewicht auf n Teile verteilt (der schwerste Haken in den leichtesten Teil), dann
# `prek run --all-files` je Stufe mit genau diesen IDs. Stufe manual = schwere Vollpruefungen, die lokal nicht mehr vor jedem
# Push laufen, sondern nur hier (und in scripts/pre_push_check.ps1); main bekommt nur, was hier gruen ist (main_push_guard).
# Ein neuer Haken landet so immer in genau einem Teil. Mehrere Runner statt Parallelitaet auf einem: die Haken sind
# rechenlastig, auf einem Runner mit vier Kernen bremsen sie sich gegenseitig.
# Manual-Haken, die Docker (Linux) oder Hugo brauchen, laufen in einem eigenen Job: $Elsewhere nennt ihn, der Selbsttest prueft,
# dass das Skript des Hakens dort steht.
# Usage:  .\scripts\ci_prek_shard.ps1 -Shard 2/6            # Teil 2 von 6 fahren (Exit = 0 nur wenn jede Stufe gruen)
#         .\scripts\ci_prek_shard.ps1 -Shard 2/6 -List      # nur die IDs des Teils als JSON (Selbsttest: scripts/dev/ci_prek_shard_test.ps1)
#         .\scripts\ci_prek_shard.ps1 -Elsewhere            # $Elsewhere als JSON (Haken -> Workflow-Datei, Skript)
# SKIP (Umgebung) gilt wie bei prek selbst. Voraussetzung: prek im PATH.
param([string]$Shard, [switch]$List, [switch]$Elsewhere)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ElsewhereMap = [ordered]@{
    'db-test'             = @{ Workflow = 'free-gates.yml'; Script = 'scripts/db_test.ps1' }
    'schema-upgrade-test' = @{ Workflow = 'ci.yml'; Script = 'scripts/dev/schema_upgrade_test.ps1' }
    'apt-repo-test'       = @{ Workflow = 'ci.yml'; Script = 'scripts/dev/apt_repo_test.ps1' }
    'site-verify'         = @{ Workflow = 'ci.yml'; Script = 'scripts/build_site.ps1' }
}
if ($Elsewhere) { $ElsewhereMap | ConvertTo-Json -Compress; exit 0 }
if ($Shard -notmatch '^([1-9][0-9]*)/([1-9][0-9]*)$' -or [int]$Matches[1] -gt [int]$Matches[2]) { throw "Shard '$Shard' ungueltig (k/n mit 1 <= k <= n)." }
$k = [int]$Matches[1]; $n = [int]$Matches[2]
# Sekunden je Haken auf dem Windows-Runner, gemessen (`- duration:` aus prek -v, alle sechs Teile des ci-Laufs 46456473395);
# Haken unter 5 s zaehlen 2. Nur fuer die Verteilung: eine falsche Zahl macht die Teile ungleich, nie unvollstaendig. Die echte
# Dauer meldet job-budget; zum Nachmessen die `- duration:`-Zeilen der prek-part-Protokolle eines gruenen Laufs uebernehmen.
$Weight = @{
    'privacy-review-hook-test' = 272; 'hook-autoload-lint-test' = 216; 'workflow-drift-test' = 168; 'ps-lint' = 112; 'privacy-lint-test' = 104
    'release-pin-guard-test' = 84; 'main-push-guard-test' = 83; 'ui-text-review-stamp-test' = 80; 'sqlfluff-lint' = 80; 'shellcheck' = 80
    'standin-lint-test' = 60; 'owner-window-hook-test' = 59; 'app-window-hook-test' = 45; 'size-lint-test' = 42; 'hook-path-lint' = 42
    'backup-migration-lint-test' = 40; 'core-literal-lint' = 38; 'lead-guard-hook-test' = 37; 'layout-lint' = 37; 'threshold-literal-lint-test' = 31
    'hook-autoload-lint' = 30; 'push-branch-test' = 29; 'case-abort-test' = 29; 'substrate-reservation-test' = 28; 'config-fallback-lint-test' = 26
    'capabilities-catalog' = 25; 'run-watched-test' = 24; 'skill-ref-lint-test' = 23; 'ui-literal-lint-test' = 22; 'session-hook-test' = 22
    'ui-literal-lint' = 20; 'installer-shell-lint-test' = 20; 'secret-stdin-lint-test' = 19; 'desktop-paths-lint-test' = 18; 'docker-volume-cleanup-test' = 17
    'release-images-test' = 16; 'ci-prek-shard-test' = 16; 'worktree-audit-test' = 15; 'session-status-hook-test' = 15; 'privacy-lint' = 15
    'post-merge-regenerate-test' = 15; 'docker-cleanup-test' = 15; 'contract-lint' = 15; 'ps-glue-lint-test' = 14; 'pre-push-check-test' = 14
    'derived-input-lint-test' = 14; 'config-fallback-lint' = 14; 'version-pin-lint-test' = 13; 'reset-dev-guard-test' = 13; 'release-notes-check-test' = 13
    'ps51-env-test' = 13; 'lage-test' = 12; 'secret-stdin-test' = 11; 'locale-lint' = 10; 'dbtest-reuse-test' = 10; 'git-sandbox-test' = 9
    'gate-wiring-lint-test' = 9; 'workflow-lint' = 8; 'doc-lint' = 8; 'comment-lint-test' = 8; 'secret-stdin-lint' = 7; 'ps-glue-lint' = 7
    'mock-lint' = 7; 'cron-toggle-lint-test' = 7; 'session-watch-test' = 6; 'role-test-lint' = 6; 'prop-test-lint-test' = 6; 'date-placeholder-test' = 6
    'config-catalog' = 6; 'test-stack-test' = 5; 'layout-lint-test' = 5; 'cron-toggle-lint' = 5
    # Noch ohne CI-Messung: Schaetzwerte, beim naechsten Nachmessen ersetzen.
    'guard-gate-test' = 130; 'container-lock-test' = 30
}
function Get-StageIds([string]$Stage) {
    $dry = @(& prek run --all-files --hook-stage $Stage --dry-run -v 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw "prek --dry-run ($Stage) scheiterte:`n$($dry -join "`n")" }
    return @($dry | ForEach-Object { if ($_ -match '^- hook id:\s*(\S+)') { $Matches[1] } } | Select-Object -Unique)
}
Push-Location (git -C $PSScriptRoot rev-parse --show-toplevel)
try {
    $commitIds = @(Get-StageIds 'pre-commit')
    if (-not $commitIds) { throw 'prek --dry-run nannte keinen Commit-Haken.' }
    $manualIds = @(Get-StageIds 'manual' | Where-Object { -not $ElsewhereMap.Contains($_) -and $commitIds -notcontains $_ })
    $ids = @($commitIds) + @($manualIds)
    $bins = @(for ($i = 0; $i -lt $n; $i++) { [pscustomobject]@{ Sum = 0; Ids = New-Object System.Collections.Generic.List[string] } })
    $order = @(for ($i = 0; $i -lt $ids.Count; $i++) { [pscustomobject]@{ Id = $ids[$i]; Pos = $i; W = $(if ($Weight.ContainsKey($ids[$i])) { $Weight[$ids[$i]] } else { 2 }) } })
    foreach ($h in ($order | Sort-Object @{ Expression = 'W'; Descending = $true }, Pos)) {
        $b = $bins | Sort-Object Sum, { [array]::IndexOf($bins, $_) } | Select-Object -First 1
        $b.Ids.Add($h.Id); $b.Sum += $h.W
    }
    # Im Teil wieder in der Reihenfolge der Konfiguration (die priority-Gruppen gelten weiter).
    $mineCommit = @($commitIds | Where-Object { $bins[$k - 1].Ids.Contains($_) })
    $mineManual = @($manualIds | Where-Object { $bins[$k - 1].Ids.Contains($_) })
    if ($List) { ConvertTo-Json -InputObject @($mineCommit + $mineManual) -Compress; exit 0 }
    Write-Host "Teil $k/$n`: $($mineCommit.Count) Commit- und $($mineManual.Count) Voll-Haken von $($ids.Count), Richtwert $($bins[$k - 1].Sum) s"
    $rc = 0
    if ($mineCommit) { & prek run --all-files --hook-stage pre-commit --show-diff-on-failure -v @mineCommit; if ($LASTEXITCODE) { $rc = 1 } }
    if ($mineManual) { & prek run --all-files --hook-stage manual --show-diff-on-failure -v @mineManual; if ($LASTEXITCODE) { $rc = 1 } }
    exit $rc
} finally { Pop-Location }
