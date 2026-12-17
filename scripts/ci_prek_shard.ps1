#Requires -Version 7.6
# ci_prek_shard.ps1 -- Teil k von n der prek-Haken fuer ci.yml: die Haken der Stufen pre-commit und manual (wie prek sie selbst
# auflistet, `prek list`), auf n Teile verteilt, dann `prek run --all-files` je Stufe mit genau diesen IDs. Stufe manual = schwere
# Vollpruefungen, die lokal nicht mehr vor jedem Push laufen, sondern nur hier (und in scripts/pre_push_check.ps1); main bekommt nur,
# was hier gruen ist (main_push_guard). Ein neuer Haken landet so immer in genau einem Teil. Mehrere Runner statt Parallelitaet auf
# einem: die Haken sind rechenlastig, auf einem Runner mit vier Kernen bremsen sie sich gegenseitig.
# Verteilt wird nach der Zeit, die prek fuer den Teil braucht, nicht nach der Summe der Gewichte: prek faehrt die Haken je Stufe
# (pre-commit, dann manual) nach Rangzahl (`priority`) gruppiert auf vier Kernen, die Gruppen nacheinander (eine Rangzahl mit einem
# Haken: der Haken laeuft allein). Diese Rechnung traf die 60 Teile, aus denen die Gewichte stammen, auf +-4 %, die Summe der
# Gewichte nicht (Verhaeltnis Zeit zu Summe 0,28-0,61). Ausserhalb dieser Daten stimmt sie schlechter: Teile mit mehreren schweren Haken
# brauchten das 1,5- bis 2,0-fache, ein einzelner schwerer Haken mit vielen Begleitern das 1,46-fache; die Gewichte der schwersten Haken
# stehen deshalb auf dem groessten gemessenen Wert. Der schwerste Haken geht zuerst in den Teil, den er laut Rechnung am wenigsten
# verlaengert; was einen Teil nicht verlaengert, kommt vorab in den Teil mit der kleinsten Summe, damit jeder Teil Mitlaeufer hat. Die
# Untergrenze jedes Teils ist sein schwerster einzelner Haken: mehr Teile als etwa Summe / Untergrenze machen die anderen Teile kuerzer, nicht
# den laengsten; der laengste Teil kann nie kuerzer sein als dieser Haken. Schwere Haken (Gewicht ab $HeavyWeight) liegen in verschiedenen Teilen,
# solange es genug Teile gibt (Konstante und Grund unten).
# Haken mit eigener Umgebung (python, node, golang ...) liegen alle zusammen in Teil 1, damit nur ein Runner je Lauf sie
# installiert (aus dem Zwischenspeicher, 2-6 s; kalt einmalig 54-96 s, das meldet der Job-Waechter als Warnung). `prek list`
# installiert nichts; `prek run --dry-run` dagegen installiert alle Umgebungen (ci_download_lint (D)).
# Manual-Haken, die Docker (Linux) oder Hugo brauchen, laufen in einem eigenen Job: $Elsewhere nennt ihn, der Selbsttest prueft,
# dass das Skript des Hakens dort steht.
# Die Zahl n der Teile steht nur in der Matrix `shard` von ci.yml; der Selbsttest liest sie dort, prueft mit -Model, dass kein Teil laut
# Modell ueber der Warngrenze des Job-Waechters (scripts/ci_job_budget.ps1) liegt (ein zu langer Test-Haken macht ihn rot, an
# der Grenze und am Gewicht aendert das nichts), und dass jeder Haken, der einen Test startet, ein Gewicht hat. Der Selbsttest begrenzt nicht, wie
# schwer der schwerste Haken wird: waechst dieser Test, waechst die Untergrenze mit, bis der Teil die Grenze des Job-Waechters erreicht.
# Als Regressions-Test (kein Ziel) prueft er, dass kein Teil laenger ist als der schwerste einzelne Haken, auch nicht durch Begleiter.
# Usage:  .\scripts\ci_prek_shard.ps1 -Shard k/n            # Teil k von n fahren (Exit = 0 nur wenn jede Stufe gruen)
#         .\scripts\ci_prek_shard.ps1 -Shard k/n -Prepare   # nur die Umgebungen des Teils installieren (mit Wiederholung)
#         .\scripts\ci_prek_shard.ps1 -Shard k/n -List      # nur die IDs des Teils als JSON (Selbsttest: scripts/dev/ci_prek_shard_test.ps1)
#         .\scripts\ci_prek_shard.ps1 -Shard 1/n -Model     # je Teil {part, hooks, weight, sec}: gerechnete Zeit auf einer mittleren Maschine als JSON
#         .\scripts\ci_prek_shard.ps1 -Weights              # die Tabelle der Gewichte als JSON (Haken -> Sekunden)
#         .\scripts\ci_prek_shard.ps1 -Fingerprint          # Kennung des Inhalts von PREK_HOME (Schluessel des Zwischenspeichers)
#         .\scripts\ci_prek_shard.ps1 -Elsewhere            # $Elsewhere als JSON (Haken -> Workflow-Datei, Skript)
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
# Sekunden je Haken auf einer mittleren Maschine (Faktor 1), gemessen aus den prek-part-Protokollen (`- duration:` aus prek -v) mehrerer
# ci-Laeufe (Stand: 6 Laeufe, 60 Teile). Je Teil und Lauf streut die Maschine (Faktor 0,62-1,44, Streuung 0,19), je Haken nur noch 7 %: der
# Faktor je Teil und Lauf kommt aus den Messwerten selbst (Haken-Zeit / Gewicht, wiederholt bis stabil, Mittel 1), je Haken zaehlt der
# groesste Wert der durch den Faktor geteilten Zeiten. Haken unter 5 s zaehlen 2, wenn sie keinen Test starten (entry: *_test.ps1):
# jeder Test-Haken steht hier, der Selbsttest wird sonst rot. Nur fuer die Verteilung: eine falsche Zahl macht die Teile ungleich,
# nie unvollstaendig. Die vier Haken privacy-review-hook-test-1..4 sind ein in vier geteilter Test (der ganze brauchte 396 s im groessten
# Lauf, mehr als die Warngrenze eines Teils); ihre Gewichte sind der groessere Wert aus Rohzeit und durch den Faktor des Teils
# geteilter Zeit eines ci-Laufs (ein Lauf, die Streuung des Faktors von Teil zu Teil war 0,68-1,39). Die echte Dauer meldet job-budget. Der Selbsttest ci-prek-shard-test ruft dieses Skript etwa zwoelfmal auf und
# braucht lokal 9-16 s (das Gewicht 14 passt); wird er langsamer, zeigt job-budget es, dann das Gewicht neu messen.
$Weight = @{
    'privacy-review-stamp-test' = 270; 'sprint-evidence-test' = 227; 'ps-lint' = 179; 'ui-text-review-stamp-test' = 152
    'privacy-review-hook-test-3' = 144; 'privacy-review-hook-test-1' = 132; 'privacy-review-hook-test-2' = 136; 'privacy-review-hook-test-4' = 133
    'sprint-start-test' = 149; 'privacy-lint-test' = 128; 'release-pin-guard-test' = 126
    'workflow-drift-test' = 126; 'app-window-hook-test' = 122; 'ratchet-guard-test' = 119; 'push-branch-test' = 116
    'sprint-end-cleanup-test' = 116; 'worktree-audit-test' = 113; 'lage-test' = 111; 'sprint-merge-test' = 111
    'main-push-guard-test' = 110; 'shellcheck' = 102; 'lead-guard-hook-test' = 99; 'guard-gate-test' = 95
    'wait-bound-hook-test' = 94; 'process-test' = 89; 'owner-window-hook-test' = 86; 'review-form-check-test' = 82
    'hook-path-lint' = 81; 'ci-suite-paths-lint-test' = 80; 'watch-bounded-test' = 73; 'ps-edition-lint-test' = 69
    'pr-merge-test' = 67; 'hook-replay-test' = 65; 'journal-test' = 60; 'live-update-test' = 60
    'ci-download-lint-test' = 58; 'ci-images-test' = 58; 'sprint-end-numbers-test' = 58; 'sqlfluff-lint' = 54
    'substrate-reservation-test' = 53; 'account-label-lint-test' = 51; 'preview-review-stamp-test' = 50
    'size-lint-test' = 49; 'hook-filter-lint-test' = 46; 'rule-changes-test' = 45; 'knowledge-check-test' = 41
    'config-fallback-lint-test' = 39; 'post-merge-regenerate-test' = 38; 'ui-literal-lint-test' = 36
    'workflow-run-test' = 36; 'contract-lint' = 35; 'git-sandbox-test' = 34; 'standin-lint-test' = 33
    'capabilities-catalog' = 32; 'release-notes-check-test' = 32; 'routine-check-test' = 32; 'run-watched-test' = 32
    'session-hook-test' = 32; 'skill-ref-lint-test' = 31; 'rule-guards-test' = 30; 'sprint-end-archive-test' = 30
    'workflow-lint' = 29; 'ci-tempo-lint-test' = 28; 'threshold-literal-lint-test' = 28; 'layout-lint' = 27
    'session-status-hook-test' = 27; 'owner-rules-hook-test' = 26; 'case-abort-test' = 25; 'answer-guard-test' = 24
    'locale-lint' = 24; 'secret-stdin-lint-test' = 24; 'pre-push-check-test' = 22; 'app-window-commit-guard-test' = 21
    'dbtest-reuse-test' = 20; 'session-watch-test' = 19; 'test-stack-test' = 19; 'installer-shell-lint-test' = 18
    'privacy-lint' = 18; 'release-images-test' = 18; 'ui-literal-lint' = 18; 'backup-migration-lint-test' = 17
    'container-lock-test' = 17; 'desktop-paths-lint-test' = 17; 'ci-wait-test' = 16; 'ps-glue-lint-test' = 16
    'pwsh-traps-test' = 16; 'core-literal-lint' = 15; 'docker-volume-cleanup-test' = 15; 'gate-wiring-lint-test' = 15
    'hook-filter-lint' = 15; 'inline-allowlist-lint-test' = 15; 'ci-prek-shard-test' = 14; 'derived-input-lint-test' = 14
    'comment-lint-test' = 13; 'commit-checked-test' = 13; 'release-overview-test' = 13; 'reset-dev-guard-test' = 13
    'config-catalog' = 12; 'run-free-gates-filter-test' = 12; 'secret-stdin-lint' = 12; 'lint-git-fail-test' = 11
    'prop-test-lint-test' = 11; 'release-text-test' = 11; 'sprint-approval-test' = 11; 'config-fallback-lint' = 10
    'layout-lint-test' = 10; 'lead-handover-guard-test' = 10; 'ps-glue-lint' = 10; 'secret-stdin-test' = 10
    'date-placeholder-test' = 9; 'doc-lint' = 9; 'n8ntest-state-file-test' = 9; 'next-step-marker-test' = 9
    'sprint-way-test' = 9; 'account-label-lint' = 8; 'cron-toggle-lint-test' = 8; 'github-public-test' = 8
    'local-runs-test' = 8; 'mock-lint' = 8; 'role-test-lint' = 8; 'size-lint' = 8; 'sprint-end-compare-test' = 8
    'sprint-end-data-test' = 8; 'test-filter-hit-test' = 8; 'ci-suite-paths-lint' = 7; 'cron-toggle-lint' = 7
    'gen-config-catalog-test' = 7; 'paid-guard-test' = 7; 'prop-test-lint' = 7; 'release-ready-test' = 7; 'standin-lint' = 7
    'ui-token-lint' = 7; 'version-pin-lint-test' = 7; 'docker-cleanup-test' = 6; 'hook-path-lint-first' = 6
    'judge-card-text-test' = 6; 'markdownlint-cli2' = 6; 'names-test' = 6; 'seed-reconcile-lint-test' = 6
    'suite-cases-test' = 6; 'config-test' = 5; 'release-tag-test' = 5; 'router-history-test' = 5
    'stop-test-containers-test' = 5; 'ci-required-run-test' = 4; 'github-app-test' = 4; 'hitl-card-lint-test' = 4
    'judge-prompt-test' = 4; 'session-role-test' = 4; 'shellcheck-full-test' = 4; 'auslastung-test' = 3
    'ci-download-test' = 3; 'db-test-full-run-test' = 3; 'db-test-parallel-test' = 3; 'docker-volume-static' = 3
    'gate-timing-test' = 3; 'js-json-escape-test' = 3; 'lay-metrics-test' = 3; 'n8n-workflows-test' = 3
    'native-process-test' = 3; 'case-teardown-test' = 2; 'chat-sender-test' = 2; 'choices-marker-test' = 2
    'live-read-test' = 2; 'probe-window-test' = 2; 'role-gap-lint-test' = 2; 'test-capacity-test' = 2
    'tool-call-order-test' = 2; 'workflow-lint-node-refs-test' = 2; 'devenv-test' = 1; 'precondition-lint-test' = 1
}
# Sprachen, fuer die prek keine Umgebung baut.
$NoEnvLanguages = @('system', 'script', 'pygrep', 'fail', 'docker', 'docker_image', 'docker-image')
# Haken, die selbst prek in einem Wegwerf-Repo starten und dafuer die Umgebung eines Python-Hakens brauchen.
$AlsoNeedsEnv = @('shellcheck-full-test')
# Modell der Teil-Dauer (-Model): Anlauf + SecPerWeight x gerechnete Zeit des Teils. Gerechnet wird wie prek startet: 4 Kerne je Runner
# ($Cores), je Stufe nacheinander, je Rangzahl-Gruppe nacheinander, innerhalb einer Gruppe auf allen Kernen (eine Gruppe mit einem Haken
# heisst: der Haken laeuft allein). Die Rechnung haengt an der gepinnten prek-Version und an
# 4 Kernen je Runner; aendert sich eines davon, stimmt sie still nicht mehr (die Teile werden dann ungleich, nie unvollstaendig).
# SecPerWeight = Median von gemessener Zeit des Schritts `prek run` zu gerechneter Zeit ueber 60 Teile (mittlere Maschine, Faktor 1; die
# Gewichte sind je Haken der groesste Wert, daher unter 1). Anlauf = Job minus Schritt `prek run`, gemessen 17-30 s. Das Modell
# rechnet mit der mittleren Maschine: etwa jeder zweite Lauf liegt darueber, der laengste Teil hat dann wenig Abstand zur Warnlinie des
# Job-Waechters (5 min), Warnungen sind haeufig; wie weit bis rot, zeigt nur ein gemessener Lauf, nicht diese Rechnung. Ein neuer Test-Haken kann den Selbsttest rot machen
# und einen weiteren Teil verlangen (Matrix in ci.yml). Die Modellzeit ist eine Rechnung aus den festen Gewichten, keine Messung:
# langsamer werdende Haken aendern ihr Gewicht nicht; die echte Dauer meldet job-budget je Lauf.
$Cores = 4
$StartupSec = 30
$SecPerWeight = 0.95
# Haken ab diesem Gewicht (sie starten Prozess-Schwaerme) laufen in prek gemessen etwa doppelt so lange, wenn mehrere in einem Teil zugleich
# laufen (vier davon in einem Teil: Faktor 1,5-2,0 gegen die Gewichte). In den 60 Messteilen lag nie mehr als einer in einem Teil, daher kommt
# hoechstens einer je Teil; die Rechnung des Modells gilt nur in diesem Bereich.
$HeavyWeight = 150
if ($Weights) { $Weight | ConvertTo-Json -Compress; exit 0 }
if ($Shard -notmatch '^([1-9][0-9]*)/([1-9][0-9]*)$' -or [int]$Matches[1] -gt [int]$Matches[2]) { throw "Shard '$Shard' ungueltig (k/n mit 1 <= k <= n)." }
$k = [int]$Matches[1]; $n = [int]$Matches[2]

# Zeit eines Teils. Schluessel = (Stufe * 1000 + Rangzahl) * 1000 + Lage in der Konfiguration, aufsteigend sortiert, Zeiten parallel dazu;
# ein weiterer Haken ($CKey >= 0) wird im Durchlauf an seiner Stelle eingereiht, ohne die Listen zu kopieren (die Verteilung ruft das
# je Haken und Teil auf).
function Get-PartWall([double[]]$Keys, [double[]]$Times, [double]$CKey = -1, [double]$CTime = 0) {
    $total = 0.0; $group = -1.0; $nfree = 0; $free = New-Object 'double[]' $Cores
    $i = 0; $len = $Keys.Length; $pending = $CKey -ge 0
    while ($i -lt $len -or $pending) {
        if ($pending -and ($i -ge $len -or $CKey -lt $Keys[$i])) { $key = $CKey; $t = $CTime; $pending = $false } else { $key = $Keys[$i]; $t = $Times[$i]; $i++ }
        $g = [math]::Floor($key / 1000)
        if ($g -ne $group) {
            $mx = 0.0; for ($c = 0; $c -lt $nfree; $c++) { if ($free[$c] -gt $mx) { $mx = $free[$c] } }
            $total += $mx
            $group = $g
            $nfree = $Cores
            for ($c = 0; $c -lt $nfree; $c++) { $free[$c] = 0.0 }
        }
        $m = 0
        for ($c = 1; $c -lt $nfree; $c++) { if ($free[$c] -lt $free[$m]) { $m = $c } }
        $free[$m] += $t
    }
    $mx = 0.0; for ($c = 0; $c -lt $nfree; $c++) { if ($free[$c] -gt $mx) { $mx = $free[$c] } }
    return $total + $mx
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
    # Rangzahl je Haken aus der Konfiguration (prek list nennt sie nicht); hook_filter_lint verlangt eine je Haken.
    $priority = @{}
    foreach ($blk in ([regex]::Split([System.IO.File]::ReadAllText((Join-Path (Get-Location) '.pre-commit-config.yaml')), '(?m)^\s+- id:\s*') | Select-Object -Skip 1)) {
        $hid = ($blk -split '\r?\n', 2)[0].Trim()
        $m = [regex]::Match($blk, '(?m)^\s+priority:\s*(\d+)')
        if ($m.Success -and -not $priority.ContainsKey($hid)) { $priority[$hid] = [int]$m.Groups[1].Value }
    }
    $noPriority = @($ids | Where-Object { -not $priority.ContainsKey($_) })
    if ($noPriority) { throw "Haken ohne priority in .pre-commit-config.yaml: $($noPriority -join ', ')" }
    $bins = @(for ($i = 0; $i -lt $n; $i++) { [pscustomobject]@{ Wall = 0.0; Sum = 0.0; Ids = New-Object System.Collections.Generic.List[string]; Keys = New-Object System.Collections.Generic.List[double]; Times = New-Object System.Collections.Generic.List[double]; KeyArray = [double[]]@(); TimeArray = [double[]]@() } })
    $order = @(for ($i = 0; $i -lt $ids.Count; $i++) {
            [pscustomobject]@{ Id = $ids[$i]; Pos = $i; W = [double]$(if ($Weight.ContainsKey($ids[$i])) { $Weight[$ids[$i]] } else { 2 })
                Key = [double](([int]($i -ge $commitIds.Count) * 1000 + $priority[$ids[$i]]) * 1000 + $i) }
        })
    function Add-ToBin($Bin, $Hook) {
        $at = $Bin.Keys.BinarySearch($Hook.Key); if ($at -lt 0) { $at = -bnot $at }
        $Bin.Keys.Insert($at, $Hook.Key); $Bin.Times.Insert($at, $Hook.W); $Bin.Ids.Add($Hook.Id); $Bin.Sum += $Hook.W
        $Bin.KeyArray = $Bin.Keys.ToArray(); $Bin.TimeArray = $Bin.Times.ToArray()
        $Bin.Wall = Get-PartWall $Bin.KeyArray $Bin.TimeArray
    }
    # Teil 1 beginnt mit allen Haken, die eine Umgebung brauchen.
    foreach ($h in @($order | Where-Object { $envIds -contains $_.Id })) { Add-ToBin $bins[0] $h }
    # Schwerste zuerst. Ein Haken, der einen Teil laut Rechnung nicht verlaengert (er fuellt eine Luecke), kommt in den Teil mit der kleinsten
    # Summe, damit jeder Teil Mitlaeufer hat: ein Teil mit nur einem Haken liefe schneller als gerechnet. Sonst in den Teil mit der kleinsten neuen Zeit.
    foreach ($h in (@($order | Where-Object { $envIds -notcontains $_.Id }) | Sort-Object @{ Expression = 'W'; Descending = $true }, Pos)) {
        $open = @(0..($n - 1))
        if ($h.W -ge $HeavyWeight) {
            $noHeavy = @($open | Where-Object { @($bins[$_].Times | Where-Object { $_ -ge $HeavyWeight }).Count -eq 0 })
            if ($noHeavy.Count -gt 0) { $open = $noHeavy }
        }
        $cand = @(foreach ($j in $open) {
                $w = Get-PartWall $bins[$j].KeyArray $bins[$j].TimeArray $h.Key $h.W
                $fills = ($w - $bins[$j].Wall) -lt 0.5
                [pscustomobject]@{ J = $j; Class = [int](-not $fills); A = $(if ($fills) { $bins[$j].Sum } else { $w }); B = $bins[$j].Sum }
            })
        Add-ToBin $bins[($cand | Sort-Object Class, A, B, J | Select-Object -First 1).J] $h
    }
    # Im Teil wieder in der Reihenfolge der Konfiguration (die priority-Gruppen gelten weiter).
    $mineCommit = @($commitIds | Where-Object { $bins[$k - 1].Ids.Contains($_) })
    $mineManual = @($manualIds | Where-Object { $bins[$k - 1].Ids.Contains($_) })
    if ($Model) {
        ConvertTo-Json -InputObject @(for ($i = 0; $i -lt $n; $i++) {
                [pscustomobject]@{ part = $i + 1; hooks = $bins[$i].Ids.Count; weight = [math]::Round($bins[$i].Wall, 1); sec = [int][math]::Round($StartupSec + $SecPerWeight * $bins[$i].Wall) }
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
    Write-Host "Teil $k/$n`: $($mineCommit.Count) Commit- und $($mineManual.Count) Voll-Haken von $($ids.Count), Richtwert $([math]::Round($bins[$k - 1].Wall)) s"
    $rc = 0
    if ($mineCommit) { & prek run --all-files --hook-stage pre-commit --show-diff-on-failure -v @mineCommit; if ($LASTEXITCODE) { $rc = 1 } }
    if ($mineManual) { & prek run --all-files --hook-stage manual --show-diff-on-failure -v @mineManual; if ($LASTEXITCODE) { $rc = 1 } }
    exit $rc
} finally { Pop-Location }
