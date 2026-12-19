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
# Die Zahl n der Teile steht nur in der Matrix `shard` von ci.yml; der Selbsttest liest sie dort und prueft mit -Model, dass kein Teil laut
# Modell ueber der Warngrenze des Job-Waechters (scripts/ci_job_budget.ps1) liegt: sonst reisst ein Teil auf einer langsamen Maschine
# (Haken etwa 1,8-mal so lang, der groesste Wert aus wenigen Laeufen) die rote Grenze.
# Usage:  .\scripts\ci_prek_shard.ps1 -Shard k/n            # Teil k von n fahren (Exit = 0 nur wenn jede Stufe gruen)
#         .\scripts\ci_prek_shard.ps1 -Shard k/n -Prepare   # nur die Umgebungen des Teils installieren (mit Wiederholung)
#         .\scripts\ci_prek_shard.ps1 -Shard k/n -List      # nur die IDs des Teils als JSON (Selbsttest: scripts/dev/ci_prek_shard_test.ps1)
#         .\scripts\ci_prek_shard.ps1 -Shard 1/n -Model     # je Teil {part, hooks, weight, sec}: Modellzeit auf einer schnellen Maschine als JSON
#         .\scripts\ci_prek_shard.ps1 -Fingerprint          # Kennung des Inhalts von PREK_HOME (Schluessel des Zwischenspeichers)
#         .\scripts\ci_prek_shard.ps1 -Elsewhere            # $Elsewhere als JSON (Haken -> Workflow-Datei, Skript)
#         .\scripts\ci_prek_shard.ps1 -Weights              # die Tabelle der Gewichte als JSON (Haken -> Gewicht)
# SKIP (Umgebung) gilt wie bei prek selbst. Voraussetzung: prek im PATH.
param([string]$Shard, [switch]$List, [switch]$Model, [switch]$Prepare, [switch]$Fingerprint, [switch]$Elsewhere, [switch]$Weights)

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
# Sekunden je Haken auf dem Windows-Runner (`- duration:` aus prek -v, prek-part-Protokolle), je Haken der Median aus
# drei ci-Laeufen am selben Stand: ein Wert aus nur einem Lauf kann um etwa ein Drittel schwanken. Nur fuer
# die Verteilung: eine falsche Zahl macht die Teile ungleich, nie unvollstaendig. Die echte Dauer meldet job-budget.
# Quelle von ps-lint (179) und privacy-lint-test (212): ci-Laeufe 50347365841, 50347384499, 50347391283 am Stand 12158e11d95a (163/179/241 s und 187/212/241 s).
# Quelle von approval-request-test (101): ci-Laeufe 50373654158, 50375256694, 50375268110, 50379049614 an drei Staenden (121/104/69/99 s, Median 101,5 abgerundet), die Testdatei in allen unveraendert.
# Quelle von sprint-collect-test (3): geschaetzt, noch kein ci-Lauf; lokal 5,2 s (drei Laeufe) gegen 334 s fuer sprint-merge-test (Gewicht 144) auf derselben Maschine, 5,2 * 144 / 334 = 2,2, aufgerundet.
# Jeder Haken, der einen Test startet (entry: *_test.ps1), steht hier, ausser den Haken aus $Elsewhere (eigener Job): ohne Eintrag zaehlt er 2 und die Verteilung sieht ihn nicht, darum
# ist der Selbsttest ci_prek_shard_test dann rot.
$Weight = @{
    'privacy-review-hook-test' = 258; 'privacy-lint-test' = 212; 'privacy-review-stamp-test' = 143
    'ratchet-guard-test' = 146; 'ps-lint' = 179; 'ui-text-review-stamp-test' = 140
    'sprint-evidence-test' = 109; 'sprint-evidence-test-plan' = 113; 'sprint-evidence-test-list' = 110; 'sprint-evidence-test-prior-round' = 112
    'workflow-drift-test' = 160; 'sprint-end-cleanup-test' = 122; 'lage-test' = 154; 'process-test' = 145
    'sprint-merge-test' = 144; 'main-push-guard-test' = 142; 'worktree-audit-test' = 104; 'guard-gate-test' = 81
    'sprint-start-test' = 118; 'owner-window-hook-test' = 117; 'release-pin-guard-test' = 116
    'ci-suite-paths-lint-test' = 96; 'lead-guard-hook-test' = 111; 'shellcheck' = 2; 'hook-path-lint' = 93
    'wait-bound-hook-test' = 98; 'ps-edition-lint-test' = 63; 'app-window-hook-test' = 93; 'push-branch-test' = 93
    'pr-merge-test' = 83; 'approval-request-test' = 101; 'hook-replay-test' = 117; 'review-form-check-test' = 123; 'ci-images-test' = 64
    'watch-bounded-test' = 66; 'journal-test' = 54; 'preview-review-stamp-test' = 35; 'rule-changes-test' = 47
    'sprint-end-numbers-test' = 47; 'sqlfluff-lint' = 57; 'hook-filter-lint-test' = 54; 'capabilities-catalog' = 43
    'live-update-test' = 45; 'config-fallback-lint-test' = 38; 'ci-download-lint-test' = 45; 'layout-lint' = 24
    'size-lint-test' = 39; 'substrate-reservation-test' = 65; 'account-label-lint-test' = 38
    'rule-guards-test' = 24; 'workflow-run-test' = 40; 'run-watched-test' = 31; 'standin-lint-test' = 27
    'routine-check-test' = 31; 'session-hook-test' = 29; 'session-status-hook-test' = 23; 'workflow-lint' = 27
    'owner-rules-hook-test' = 33; 'skill-ref-lint-test' = 46; 'privacy-lint' = 6; 'contract-lint' = 28
    'sprint-end-archive-test' = 28; 'threshold-literal-lint-test' = 35; 'app-window-commit-guard-test' = 25
    'core-literal-lint' = 19; 'git-sandbox-test' = 21; 'secret-stdin-lint-test' = 25
    'installer-shell-lint-test' = 21; 'locale-lint' = 20; 'ui-literal-lint-test' = 22; 'case-abort-test' = 23
    'post-merge-regenerate-test' = 19; 'answer-guard-test' = 27; 'knowledge-check-test' = 20; 'test-stack-test' = 27
    'backup-migration-lint-test' = 14; 'ci-tempo-lint-test' = 21; 'ps-glue-lint-test' = 15; 'dbtest-reuse-test' = 17
    'container-lock-test' = 15; 'pre-push-check-test' = 30; 'release-images-test' = 15; 'ui-literal-lint' = 16
    'desktop-paths-lint-test' = 17; 'inline-allowlist-lint-test' = 18; 'secret-stdin-lint' = 12
    'release-notes-check-test' = 27; 'ps-glue-lint' = 11; 'sprint-end-compare-test' = 11; 'ci-suite-paths-lint' = 15
    'comment-lint-test' = 16; 'commit-checked-test' = 11; 'mock-lint' = 7; 'next-step-marker-test' = 9
    'account-label-lint' = 5; 'docker-volume-cleanup-test' = 19; 'gate-wiring-lint-test' = 15; 'sprint-collect-test' = 3
    'release-text-test' = 9; 'run-free-gates-filter-test' = 6; 'sprint-approval-test' = 11
    'threshold-literal-lint' = 6; 'ci-wait-test' = 12; 'cron-toggle-lint-test' = 8; 'github-public-test' = 10
    'hook-filter-lint' = 11; 'pwsh-traps-test' = 13; 'reset-dev-guard-test' = 8; 'secret-stdin-test' = 10
    'size-lint' = 7; 'sprint-end-data-test' = 8; 'sprint-way-test' = 9; 'derived-input-lint-test' = 10
    'doc-lint' = 7; 'inline-allowlist-lint' = 4; 'installer-shell-lint' = 2; 'prop-test-lint-test' = 7
    'ci-download-lint' = 6; 'ci-prek-shard-test' = 12; 'comment-lint' = 2; 'lint-git-fail-test' = 15
    'session-watch-test' = 6; 'date-placeholder-test' = 11; 'prop-test-lint' = 7; 'role-test-lint' = 4
    'skill-ref-lint' = 2; 'config-catalog' = 5; 'config-fallback-lint' = 6; 'hook-path-lint-first' = 5
    'layout-lint-test' = 7; 'lead-handover-guard-test' = 7; 'stop-test-containers-test' = 5
    'test-filter-hit-test' = 8; 'docker-cleanup-test' = 3; 'local-runs-test' = 7; 'markdownlint-cli2' = 4
    'n8ntest-state-file-test' = 8; 'seed-reconcile-lint-test' = 4; 'session-role-test' = 6; 'ci-hub-lint' = 8
    'cron-toggle-lint' = 4; 'names-test' = 4; 'ps-edition-lint' = 9; 'ui-token-lint' = 7
    # Ab hier: kleine Haken (kleine Gewichte), je Haken nur grob angesetzt; sie stehen hier, weil der Selbsttest ci_prek_shard_test es verlangt.
    'config-test' = 4; 'role-gap-lint-test' = 2; 'paid-guard-test' = 3; 'version-pin-lint-test' = 3
    'precondition-lint-test' = 2; 'choices-marker-test' = 2; 'case-teardown-test' = 2; 'chat-sender-test' = 2
    'tool-call-order-test' = 2; 'judge-prompt-test' = 2; 'router-history-test' = 3; 'lay-metrics-test' = 2
    'judge-card-text-test' = 3; 'suite-cases-test' = 2; 'native-process-test' = 4; 'workflow-lint-node-refs-test' = 2
    'hitl-card-lint-test' = 2; 'github-app-test' = 4; 'ci-required-run-test' = 3; 'db-test-parallel-test' = 3
    'test-capacity-test' = 2; 'db-test-full-run-test' = 2; 'n8n-workflows-test' = 2; 'gate-timing-test' = 3
    'ci-download-test' = 2; 'live-read-test' = 2; 'probe-window-test' = 2; 'docker-volume-static' = 2
    'devenv-test' = 2; 'release-tag-test' = 6; 'js-json-escape-test' = 3; 'gen-config-catalog-test' = 7
    'shellcheck-full-test' = 3; 'auslastung-test' = 4; 'release-ready-test' = 6; 'release-overview-test' = 16
}
if ($Weights) { $Weight | ConvertTo-Json -Compress; exit 0 }
if ($Shard -notmatch '^([1-9][0-9]*)/([1-9][0-9]*)$' -or [int]$Matches[1] -gt [int]$Matches[2]) { throw "Shard '$Shard' ungueltig (k/n mit 1 <= k <= n)." }
$k = [int]$Matches[1]; $n = [int]$Matches[2]
# Sprachen, fuer die prek keine Umgebung baut.
$NoEnvLanguages = @('system', 'script', 'pygrep', 'fail', 'docker', 'docker_image', 'docker-image')
# Haken, die selbst prek in einem Wegwerf-Repo starten und dafuer die Umgebung eines Python-Hakens brauchen.
$AlsoNeedsEnv = @('shellcheck-full-test')
# Richtwert in Sekunden fuer das Installieren der Umgebungen (gemessen 54-96 s je Runner), damit Teil 1 nicht zu schwer wird.
$EnvSetupSec = 70
# Modell der Teil-Dauer auf einer schnellen Maschine (-Model): Anlauf + SecPerWeight x Richtwert. Der Richtwert ist eine Summe von
# Einzel-Dauern, prek faehrt Haken aber gleichzeitig; SecPerWeight ist darum ein Verhaeltnis (Job-Zeit ohne Anlauf zu
# Richtwert) an der oberen Kante der gemessenen Werte (je nach Lauf-Satz 0,35 bis 0,41 im Median je Teil-Lauf), nicht 1. Anlauf = Job minus Schritt `prek run`. Teil 1 traegt $EnvSetupSec im Richtwert und
# skaliert es mit (grob, bewusst nicht herausgerechnet).
# Die Modellzeit ist eine Rechnung aus den festen Gewichten, keine Messung: neue Haken ohne Gewicht zaehlen 2, langsamer werdende aendern
# ihr Gewicht nicht; die echte Dauer meldet job-budget je Lauf.
$StartupSec = 30
$SecPerWeight = 0.41
# prek fuehrt die Haken einer priority gemeinsam aus, die Gruppen nacheinander. Nur die Standard-Gruppe laeuft gleichzeitig (darauf beruht
# SecPerWeight); ein Haken mit anderer priority laeuft allein, seine Zeit zaehlt voll (Gewicht / SecPerWeight im Richtwert). Zwei davon ab
# $SerialHeavyMin s Gewicht kommen nie in denselben Teil, sonst addieren sich ihre vollen Zeiten (Teil mit zwei Haken: 100 s + 100 s hinter der Standard-Gruppe).
$StandardPriority = 10
$SerialHeavyMin = 20

function Get-SerialIds([string]$ConfigPath) {
    $prio = @{}; $id = $null
    foreach ($l in [System.IO.File]::ReadLines($ConfigPath)) {
        if ($l -match '^\s+- id:\s*(\S+)') { $id = $Matches[1]; $prio[$id] = 0 }   # ohne priority-Zeile laeuft der Haken allein (implizite Rangzahl): zaehlt als seriell
        elseif ($id -and $l -match '^\s+priority:\s*(\d+)') { $prio[$id] = [int]$Matches[1] }
    }
    @($prio.Keys | Where-Object { $prio[$_] -ne $StandardPriority })
}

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
    $bins = @(for ($i = 0; $i -lt $n; $i++) { [pscustomobject]@{ Sum = 0; Serial = 0; Ids = New-Object System.Collections.Generic.List[string] } })
    $serialIds = @(Get-SerialIds (Join-Path (Get-Location) '.pre-commit-config.yaml'))
    $order = @(for ($i = 0; $i -lt $ids.Count; $i++) {
            $raw = $(if ($Weight.ContainsKey($ids[$i])) { $Weight[$ids[$i]] } else { 2 })
            $ser = $serialIds -contains $ids[$i]
            [pscustomobject]@{ Id = $ids[$i]; Pos = $i; Heavy = ($ser -and $raw -ge $SerialHeavyMin); W = $(if ($ser) { [int][math]::Ceiling($raw / $SecPerWeight) } else { $raw }) }
        })
    # Teil 1 beginnt mit allen Haken, die eine Umgebung brauchen.
    foreach ($h in @($order | Where-Object { $envIds -contains $_.Id })) { $bins[0].Ids.Add($h.Id); $bins[0].Sum += $h.W; if ($h.Heavy) { $bins[0].Serial++ } }
    if ($envIds) { $bins[0].Sum += $EnvSetupSec }
    foreach ($h in (@($order | Where-Object { $envIds -notcontains $_.Id }) | Sort-Object @{ Expression = 'W'; Descending = $true }, Pos)) {
        $cand = @($bins)
        if ($h.Heavy -and @($bins | Where-Object { $_.Serial -eq 0 })) { $cand = @($bins | Where-Object { $_.Serial -eq 0 }) }
        $b = $cand | Sort-Object Sum, { [array]::IndexOf($bins, $_) } | Select-Object -First 1
        $b.Ids.Add($h.Id); $b.Sum += $h.W
        if ($h.Heavy) { $b.Serial++ }
    }
    # Im Teil wieder in der Reihenfolge der Konfiguration (die priority-Gruppen gelten weiter).
    $mineCommit = @($commitIds | Where-Object { $bins[$k - 1].Ids.Contains($_) })
    $mineManual = @($manualIds | Where-Object { $bins[$k - 1].Ids.Contains($_) })
    if ($Model) {
        ConvertTo-Json -InputObject @(for ($i = 0; $i -lt $n; $i++) {
                [pscustomobject]@{ part = $i + 1; hooks = $bins[$i].Ids.Count; weight = $bins[$i].Sum; sec = [int][math]::Round($StartupSec + $SecPerWeight * $bins[$i].Sum) }
            }) -Compress
        exit 0
    }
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
