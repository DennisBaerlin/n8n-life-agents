#Requires -Version 7.6
# ci_prek_shard.ps1 -- Teil k von n der prek-Haken fuer ci.yml: die Haken der Stufen pre-commit und manual (wie prek sie selbst
# auflistet, `prek list`), nach Gewicht auf n Teile verteilt (der schwerste Haken in den leichtesten Teil), dann
# `prek run --all-files` je Stufe mit genau diesen IDs. Stufe manual = schwere Vollpruefungen, die lokal nicht mehr vor jedem
# Push laufen, sondern nur hier (und in scripts/pre_push_check.ps1); main bekommt nur, was hier gruen ist (main_push_guard).
# Ein neuer Haken landet so immer in genau einem Teil. Mehrere Runner statt Parallelitaet auf einem: die Haken sind
# rechenlastig, auf einem Runner mit vier Kernen bremsen sie sich gegenseitig.
# Haken mit eigener Umgebung (python, node, golang ...) liegen alle zusammen in Teil 1, damit nur ein Runner je Lauf sie
# installiert. `prek list` installiert nichts; `prek run --dry-run` dagegen installiert alle Umgebungen (ci_download_lint (D)).
# Manual-Haken, die Docker (Linux) oder Hugo brauchen, laufen in einem eigenen Job: $Elsewhere nennt ihn, der Selbsttest prueft,
# dass das Skript des Hakens dort steht.
# Usage:  .\scripts\ci_prek_shard.ps1 -Shard 2/6            # Teil 2 von 6 fahren (Exit = 0 nur wenn jede Stufe gruen)
#         .\scripts\ci_prek_shard.ps1 -Shard 2/6 -Prepare   # nur die Umgebungen des Teils installieren (mit Wiederholung)
#         .\scripts\ci_prek_shard.ps1 -Shard 2/6 -List      # nur die IDs des Teils als JSON (Selbsttest: scripts/dev/ci_prek_shard_test.ps1)
#         .\scripts\ci_prek_shard.ps1 -Fingerprint          # Kennung des Inhalts von PREK_HOME (Schluessel des Zwischenspeichers)
#         .\scripts\ci_prek_shard.ps1 -Elsewhere            # $Elsewhere als JSON (Haken -> Workflow-Datei, Skript)
# SKIP (Umgebung) gilt wie bei prek selbst. Voraussetzung: prek im PATH.
param([string]$Shard, [switch]$List, [switch]$Prepare, [switch]$Fingerprint, [switch]$Elsewhere)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'lib\ci_retry.ps1')
$ElsewhereMap = [ordered]@{
    'db-test'             = @{ Workflow = 'free-gates.yml'; Script = 'scripts/db_test.ps1' }
    'schema-upgrade-test' = @{ Workflow = 'ci.yml'; Script = 'scripts/dev/schema_upgrade_test.ps1' }
    'apt-repo-test'       = @{ Workflow = 'ci.yml'; Script = 'scripts/dev/apt_repo_test.ps1' }
    'site-verify'         = @{ Workflow = 'ci.yml'; Script = 'scripts/build_site.ps1' }
}
if ($Elsewhere) { $ElsewhereMap | ConvertTo-Json -Compress; exit 0 }
if ($Fingerprint) {
    if (-not $env:PREK_HOME) { throw 'PREK_HOME ist nicht gesetzt.' }
    # prek benennt jede installierte Umgebung und jede Kopie eines Hook-Repos mit eigenem Ordner: gleiche Namen, gleicher Inhalt.
    $names = @(foreach ($d in 'repos', 'hooks', 'tools') {
            $p = Join-Path $env:PREK_HOME $d
            if (Test-Path -LiteralPath $p) { Get-ChildItem -LiteralPath $p -Directory | ForEach-Object { "$d/$($_.Name)" } }
        })
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes((($names | Sort-Object) -join "`n")))
    (($hash | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 16)
    exit 0
}
if ($Shard -notmatch '^([1-9][0-9]*)/([1-9][0-9]*)$' -or [int]$Matches[1] -gt [int]$Matches[2]) { throw "Shard '$Shard' ungueltig (k/n mit 1 <= k <= n)." }
$k = [int]$Matches[1]; $n = [int]$Matches[2]
# Sekunden je Haken auf dem Windows-Runner, gemessen (`- duration:` aus prek -v, alle sechs Teile des ci-Laufs 49885020897);
# Haken unter 5 s zaehlen 2. Nur fuer die Verteilung: eine falsche Zahl macht die Teile ungleich, nie unvollstaendig. Die echte
# Dauer meldet job-budget; zum Nachmessen die `- duration:`-Zeilen der prek-part-Protokolle eines Laufs uebernehmen.
$Weight = @{
    'privacy-lint-test' = 312; 'privacy-review-hook-test' = 283; 'ratchet-guard-test' = 196; 'sprint-evidence-test' = 178
    'ui-text-review-stamp-test' = 160; 'sprint-end-cleanup-test' = 157; 'process-test' = 146; 'ps-lint' = 139; 'sprint-merge-test' = 136
    'workflow-drift-test' = 127; 'owner-window-hook-test' = 117; 'main-push-guard-test' = 111; 'lead-guard-hook-test' = 105; 'lage-test' = 104
    'ci-suite-paths-lint-test' = 101; 'hook-path-lint' = 101; 'release-pin-guard-test' = 101; 'wait-bound-hook-test' = 100
    'ps-edition-lint-test' = 99; 'sprint-start-test' = 97; 'guard-gate-test' = 84; 'push-branch-test' = 82; 'app-window-hook-test' = 80
    'worktree-audit-test' = 77; 'shellcheck' = 75; 'hook-replay-test' = 71; 'pr-merge-test' = 69; 'preview-review-stamp-test' = 61
    'watch-bounded-test' = 60; 'journal-test' = 55; 'capabilities-catalog' = 49; 'live-update-test' = 44; 'ci-download-lint-test' = 42
    'review-form-check-test' = 42; 'size-lint-test' = 39; 'sprint-end-numbers-test' = 39; 'sqlfluff-lint' = 37; 'account-label-lint-test' = 36
    'ci-images-test' = 34; 'rule-changes-test' = 32; 'standin-lint-test' = 31; 'session-hook-test' = 30; 'workflow-run-test' = 30
    'session-status-hook-test' = 29; 'workflow-lint' = 28; 'config-fallback-lint-test' = 27; 'contract-lint' = 27; 'skill-ref-lint-test' = 27
    'hook-filter-lint-test' = 26; 'routine-check-test' = 26; 'substrate-reservation-test' = 24; 'threshold-literal-lint-test' = 24
    'ui-literal-lint-test' = 24; 'layout-lint' = 23; 'rule-guards-test' = 23; 'run-watched-test' = 23; 'answer-guard-test' = 22
    'knowledge-check-test' = 22; 'sprint-end-archive-test' = 21; 'test-stack-test' = 21; 'case-abort-test' = 20; 'ci-tempo-lint-test' = 19
    'app-window-commit-guard-test' = 18; 'post-merge-regenerate-test' = 18; 'locale-lint' = 17; 'owner-rules-hook-test' = 17
    'ps-glue-lint-test' = 17; 'inline-allowlist-lint-test' = 16; 'pre-push-check-test' = 16; 'git-sandbox-test' = 15; 'secret-stdin-lint-test' = 15
    'desktop-paths-lint-test' = 14; 'installer-shell-lint-test' = 14; 'ps-glue-lint' = 14; 'release-notes-check-test' = 14
    'backup-migration-lint-test' = 13; 'ci-suite-paths-lint' = 13; 'next-step-marker-test' = 13; 'ui-literal-lint' = 13; 'account-label-lint' = 12
    'container-lock-test' = 12; 'threshold-literal-lint' = 12; 'comment-lint-test' = 11; 'cron-toggle-lint-test' = 11
    'docker-volume-cleanup-test' = 11; 'mock-lint' = 11; 'release-text-test' = 11; 'secret-stdin-lint' = 11; 'secret-stdin-test' = 11
    'size-lint' = 11; 'commit-checked-test' = 10; 'derived-input-lint-test' = 10; 'installer-shell-lint' = 10; 'prop-test-lint-test' = 10
    'comment-lint' = 9; 'core-literal-lint' = 9; 'lint-git-fail-test' = 9; 'dbtest-reuse-test' = 8; 'gate-wiring-lint-test' = 8
    'hook-filter-lint' = 8; 'pwsh-traps-test' = 8; 'release-images-test' = 8; 'reset-dev-guard-test' = 8; 'run-free-gates-filter-test' = 8
    'sprint-end-compare-test' = 8; 'ci-wait-test' = 7; 'config-fallback-lint' = 7; 'doc-lint' = 7; 'github-public-test' = 7
    'hook-path-lint-first' = 7; 'sprint-approval-test' = 7; 'test-filter-hit-test' = 7; 'lead-handover-guard-test' = 6
    'n8ntest-state-file-test' = 6; 'sprint-way-test' = 6; 'names-test' = 5; 'sprint-end-data-test' = 5
    # Noch ohne CI-Messung: 0,4 x die lokale Zeit (dort etwa 2- bis 6-mal so langsam wie auf dem Runner).
    'privacy-review-stamp-test' = 100
}
# Sprachen, fuer die prek keine Umgebung baut.
$NoEnvLanguages = @('system', 'script', 'pygrep', 'fail', 'docker', 'docker_image', 'docker-image')
# Haken, die selbst prek in einem Wegwerf-Repo starten und dafuer die Umgebung eines Python-Hakens brauchen.
$AlsoNeedsEnv = @('shellcheck-full-test')
# Richtwert in Sekunden fuer das Installieren der Umgebungen (gemessen 54-96 s je Runner), damit Teil 1 nicht zu schwer wird.
$EnvSetupSec = 70

function Get-StageHooks([string]$Stage) {
    $json = Invoke-CiRetry -What "prek list ($Stage)" -Attempts 3 {
        $out = @(& prek list --hook-stage $Stage --output-format json)
        if ($LASTEXITCODE -ne 0) { throw "prek list ($Stage) Exit $LASTEXITCODE" }
        $out
    }
    $hooks = ($json -join "`n") | ConvertFrom-Json
    $seen = @{}
    foreach ($h in $hooks) {
        if ($seen.ContainsKey($h.id)) { continue }   # zwei Haken unter einer ID (alias): prek faehrt beide ueber die ID
        $seen[$h.id] = $true
        $h
    }
}

Push-Location (git -C $PSScriptRoot rev-parse --show-toplevel)
try {
    $commitHooks = @(Get-StageHooks 'pre-commit')
    if (-not $commitHooks) { throw 'prek list nannte keinen Commit-Haken.' }
    $commitIds = @($commitHooks | ForEach-Object { $_.id })
    $manualHooks = @(Get-StageHooks 'manual' | Where-Object { -not $ElsewhereMap.Contains($_.id) -and $commitIds -notcontains $_.id })
    $manualIds = @($manualHooks | ForEach-Object { $_.id })
    $ids = @($commitIds) + @($manualIds)
    $envIds = @(@($commitHooks) + @($manualHooks) | Where-Object { $NoEnvLanguages -notcontains $_.language -or $AlsoNeedsEnv -contains $_.id } | ForEach-Object { $_.id })
    $bins = @(for ($i = 0; $i -lt $n; $i++) { [pscustomobject]@{ Sum = 0; Ids = New-Object System.Collections.Generic.List[string] } })
    $order = @(for ($i = 0; $i -lt $ids.Count; $i++) { [pscustomobject]@{ Id = $ids[$i]; Pos = $i; W = $(if ($Weight.ContainsKey($ids[$i])) { $Weight[$ids[$i]] } else { 2 }) } })
    # Teil 1 beginnt mit allen Haken, die eine Umgebung brauchen.
    foreach ($h in @($order | Where-Object { $envIds -contains $_.Id })) { $bins[0].Ids.Add($h.Id); $bins[0].Sum += $h.W }
    if ($envIds) { $bins[0].Sum += $EnvSetupSec }
    foreach ($h in (@($order | Where-Object { $envIds -notcontains $_.Id }) | Sort-Object @{ Expression = 'W'; Descending = $true }, Pos)) {
        $b = $bins | Sort-Object Sum, { [array]::IndexOf($bins, $_) } | Select-Object -First 1
        $b.Ids.Add($h.Id); $b.Sum += $h.W
    }
    # Im Teil wieder in der Reihenfolge der Konfiguration (die priority-Gruppen gelten weiter).
    $mineCommit = @($commitIds | Where-Object { $bins[$k - 1].Ids.Contains($_) })
    $mineManual = @($manualIds | Where-Object { $bins[$k - 1].Ids.Contains($_) })
    if ($List) { ConvertTo-Json -InputObject @($mineCommit + $mineManual) -Compress; exit 0 }
    if ($Prepare) {
        $mineEnv = @($mineCommit + $mineManual | Where-Object { $envIds -contains $_ })
        # Ohne ID wuerde prepare-hooks alles installieren.
        if (-not $mineEnv) { Write-Host "Teil $k/$n`: keine Umgebung zu installieren"; exit 0 }
        Write-Host "Teil $k/$n`: Umgebungen fuer $($mineEnv -join ', ')"
        Invoke-CiRetry -What 'prek prepare-hooks' -Attempts 4 -DelaySec 10 {
            & prek prepare-hooks @mineEnv | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "prek prepare-hooks Exit $LASTEXITCODE" }
        }
        exit 0
    }
    Write-Host "Teil $k/$n`: $($mineCommit.Count) Commit- und $($mineManual.Count) Voll-Haken von $($ids.Count), Richtwert $($bins[$k - 1].Sum) s"
    $rc = 0
    if ($mineCommit) { & prek run --all-files --hook-stage pre-commit --show-diff-on-failure -v @mineCommit; if ($LASTEXITCODE) { $rc = 1 } }
    if ($mineManual) { & prek run --all-files --hook-stage manual --show-diff-on-failure -v @mineManual; if ($LASTEXITCODE) { $rc = 1 } }
    exit $rc
} finally { Pop-Location }
