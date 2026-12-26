#Requires -Version 7.6
# ci_required_run_test.ps1 -- prueft scripts/lib/ci_required_run.ps1 und seine Verdrahtung in free-gates.yml und genericity.yml:
# Schritt gate im Job seen (Anfrage nur mit Doku, Anfrage mit Code, Handstart, push, unlesbarer Diff) gegen die echten Pfad-Filter,
# Urteil der Sammel-Jobs (gruen, bewusst uebersprungen, rot) und dass beide Ablaeufe bei Anfragen ohne Filter starten, jeder Job hinter
# dem Schritt gate haengt, der Sammel-Job jeden Job sieht und ein Teil-Lauf nie den Pflicht-Namen traegt. Kein Netz, kein Docker.
# Usage: .\scripts\dev\ci_required_run_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $Root 'scripts/lib/ci_required_run.ps1')
$script:failed = 0
function Check([string]$Name, [bool]$Ok, $Detail) {
    if ($Ok) { Write-Host "[PASS] $Name" } else { Write-Host "[FAIL] $Name" -ForegroundColor Red; if ($Detail) { Write-Host ($Detail | Out-String) }; $script:failed++ }
}
$u8 = [System.Text.UTF8Encoding]::new($false)
$fg = [System.IO.File]::ReadAllText((Join-Path $Root '.github/workflows/free-gates.yml'), $u8)
$gen = [System.IO.File]::ReadAllText((Join-Path $Root '.github/workflows/genericity.yml'), $u8)

. (Join-Path $Root 'scripts/lib/ci_wait.ps1')
# --- Schritt gate --------------------------------------------------------------------------------------------------------
$doc = @('docs/reference/x.md', 'README.md', '.claude/skills/a/SKILL.md', 'packages/core/CLAUDE.md')  # lint-ignore: erfundene Pfade
$g = Get-CiRunGate 'pull_request' $doc $true $fg
Check 'free_gates_doku_anfrage_uebersprungen' (-not $g.Run -and $g.Why -match 'bewusst') $g
$g = Get-CiRunGate 'pull_request' $doc $true $gen
Check 'genericity_doku_anfrage_uebersprungen' (-not $g.Run) $g
$g = Get-CiRunGate 'pull_request' @('README.md', 'scripts/lib/x.ps1') $true $fg  # lint-ignore: erfundener Pfad
Check 'free_gates_code_anfrage_laeuft' ($g.Run) $g
$g = Get-CiRunGate 'pull_request' @('scripts/lib/x.ps1') $true $gen  # lint-ignore: erfundener Pfad
Check 'genericity_skript_ausserhalb_des_filters_uebersprungen' (-not $g.Run) $g
$g = Get-CiRunGate 'pull_request' @('provisioning/lib/x.sh') $true $gen  # lint-ignore: erfundener Pfad
Check 'genericity_provisioning_laeuft' ($g.Run) $g
$g = Get-CiRunGate 'pull_request' @('packages/core/contexts/x.md') $true $fg  # lint-ignore: erfundener Pfad
Check 'free_gates_context_md_laeuft' ($g.Run) $g
$g = Get-CiRunGate 'pull_request' $doc $false $fg
Check 'diff_unlesbar_laeuft' ($g.Run -and $g.Why -match 'nicht lesbar') $g
$g = Get-CiRunGate 'pull_request' @() $true $fg
Check 'keine_datei_laeuft' ($g.Run) $g
# Namen woertlich wie git sie liefert: Der push-Ausloeser von GitHub kuerzt nichts und liest \ nicht als Ordner-Trenner.
$g = Get-CiRunGate 'pull_request' @(' .claude/x.ps1') $true $fg   # lint-ignore: erfundener Pfad
Check 'leading_space_name_not_trimmed' ($g.Run) $g
$g = Get-CiRunGate 'pull_request' @('docs\x.ps1') $true $fg   # lint-ignore: erfundener Pfad
Check 'backslash_name_not_a_folder' ($g.Run) $g
$g = Get-CiRunGate 'pull_request' $doc $true "on:`n  push:`n    paths: [docs/**]`n"
Check 'filter_unlesbar_laeuft' ($g.Run -and $g.Why -match 'nicht lesbar') $g
foreach ($ev in 'workflow_dispatch', 'push') {
    $g = Get-CiRunGate $ev $doc $true $fg
    Check "ereignis_${ev}_laeuft_immer" ($g.Run) $g
}

# Dateiliste per -z: ein Name mit " (nur im Index, Windows legt die Datei nicht an) trifft den Pfad-Filter wie jeder andere.
# Unter dem Commit-Haken zeigt GIT_DIR auf das echte Repo: erst Clear-GitEnvironment, dann Initialize-GitSandbox.
. (Join-Path $Root 'scripts/lib/git_sandbox.ps1')
# Die gemeinsame Config des echten Repos (alle Worktrees) muss nach dem Wegwerf-Repo bytegleich sein.
$realCfg = Join-Path ([string](& git -C $Root rev-parse --path-format=absolute --git-common-dir)).Trim() 'config'
$cfgBefore = if (Test-Path -LiteralPath $realCfg) { (Get-FileHash -LiteralPath $realCfg -Algorithm SHA256).Hash } else { '' }
Clear-GitEnvironment
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('cirun_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
try {
    Initialize-GitSandbox $tmp
    $oddName = 'packages/a"b.sql'   # lint-ignore: erfundener Name, liegt nur im Index des Wegwerf-Repos
    Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'basis') $tmp
    $blob = "$('x' | & git -C $tmp hash-object -w --stdin)".Trim()
    Invoke-SandboxGit @('-c', 'core.protectNTFS=false', 'update-index', '--add', '--cacheinfo', "100644,$blob,$oddName") $tmp
    Invoke-SandboxGit @('commit', '-q', '-m', 'anfrage') $tmp
    Push-Location $tmp
    try { $c = Get-GitChangedFiles @('HEAD^1', 'HEAD') } finally { Pop-Location }
    Check 'dateiliste_roh_auch_mit_anfuehrungszeichen' ($c.Ok -and @($c.Files) -contains $oddName -and @($c.Files).Count -eq 1) $c
    $g = Get-CiRunGate 'pull_request' $c.Files $c.Ok $gen
    Check 'besonderer_name_startet_pruef_teil' ($g.Run) $g
    Push-Location $tmp
    try { $c = Get-GitChangedFiles @('HEAD~5', 'HEAD') 2>$null } finally { Pop-Location }
    Check 'dateiliste_unlesbar_heisst_nicht_ok' (-not $c.Ok) $c
    # Ein einzelnes \r im Namen: ueber die pwsh-Ausgabe kaeme der Name an \r geteilt und verfaelscht an, der Pfad-Filter traefe ihn nicht.
    $crName = "provisioning/lib/a`rb.sh"   # lint-ignore: erfundener Name, liegt nur im Index des Wegwerf-Repos
    Invoke-SandboxGit @('-c', 'core.protectNTFS=false', 'update-index', '--add', '--cacheinfo', "100644,$blob,$crName") $tmp
    Invoke-SandboxGit @('commit', '-q', '-m', 'anfrage mit wagenruecklauf im namen') $tmp
    Push-Location $tmp
    try { $c = Get-GitChangedFiles @('HEAD^1', 'HEAD') } finally { Pop-Location }
    Check 'file_list_keeps_lone_cr_in_name' ($c.Ok -and @($c.Files).Count -eq 1 -and @($c.Files)[0] -ceq $crName) $c
    $g = Get-CiRunGate 'pull_request' $c.Files $c.Ok $gen
    Check 'lone_cr_name_starts_check_part' ($g.Run -and $g.Why -match 'trifft') $g
} finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
$cfgAfter = if (Test-Path -LiteralPath $realCfg) { (Get-FileHash -LiteralPath $realCfg -Algorithm SHA256).Hash } else { '' }
Check 'echte_git_config_unveraendert' ($cfgBefore -and $cfgAfter -eq $cfgBefore) $realCfg
# Bytes ohne gueltiges UTF-8 (0xFF): Der Name faellt nicht weg, der Pfad-Filter trifft seinen Ordner.
$files = ConvertTo-CiChangedFiles ([System.Text.Encoding]::Latin1.GetBytes("docs/x.md`0provisioning/lib/c$([char]0xFF).sh`0"))   # lint-ignore: erfundene Namen
Check 'name_without_utf8_still_counts' ($files.Count -eq 2 -and $files[0] -ceq 'docs/x.md' -and $files[1] -ceq "provisioning/lib/c$([char]0xFFFD).sh") $files   # lint-ignore: erfundene Namen
$g = Get-CiRunGate 'pull_request' $files $true $gen
Check 'name_without_utf8_starts_check_part' ($g.Run) $g

# --- Sammel-Job ---------------------------------------------------------------------------------------------------------
$needs = '{"seen":{"result":"success","outputs":{"green":"","skip":"false"}},"plan":{"result":"success"},"db":{"result":"success"},"suite-compose":{"result":"skipped"}}' | ConvertFrom-Json
$r = Get-CiRequiredResult $needs
Check 'sammel_gruen_bei_gruen_und_uebersprungen' ($r.Ok -and ($r.Lines -join "`n") -match 'suite-compose: skipped') $r.Lines
$skipAll = '{"seen":{"result":"success"},"plan":{"result":"skipped"},"db":{"result":"skipped"}}' | ConvertFrom-Json
$r = Get-CiRequiredResult $skipAll
Check 'sammel_gruen_wenn_doku_anfrage_alles_ueberspringt' ($r.Ok) $r.Lines
foreach ($bad in 'failure', 'cancelled') {
    $n = ('{"seen":{"result":"success"},"db":{"result":"' + $bad + '"},"plan":{"result":"skipped"}}') | ConvertFrom-Json
    $r = Get-CiRequiredResult $n
    Check "sammel_rot_bei_$bad" (-not $r.Ok -and ($r.Lines -join "`n") -match "db: $bad  <- rot") $r.Lines
}
$r = Get-CiRequiredResult ('{}' | ConvertFrom-Json)
Check 'sammel_rot_ohne_jobs' (-not $r.Ok) $r.Lines
$r = Get-CiRequiredResult @{ seen = @{ result = 'success' }; db = @{ result = 'failure' } }
Check 'sammel_liest_auch_hashtable' (-not $r.Ok) $r.Lines

# --- Verdrahtung in den Ablauf-Dateien ------------------------------------------------------------------------------------
function Get-Jobs([string]$Text) {
    $jobs = [ordered]@{}; $in = $false; $cur = $null
    foreach ($l in ($Text -split "\r?\n")) {
        if ($l -eq 'jobs:') { $in = $true; continue }
        if (-not $in -or $l -match '^#') { continue }
        if ($l -match '^\S') { break }
        if ($l -match '^  ([A-Za-z0-9_-]+):\s*(#.*)?$') { $cur = $Matches[1]; $jobs[$cur] = [System.Collections.Generic.List[string]]::new(); continue }
        if ($cur) { $jobs[$cur].Add($l) }
    }
    return $jobs
}
foreach ($wf in @(@{ Name = 'free-gates'; Text = $fg }, @{ Name = 'genericity'; Text = $gen })) {
    $n = $wf.Name
    $prFilter = Get-WorkflowPushFilter $wf.Text 'pull_request'
    Check "${n}_anfrage_ohne_pfad_filter" ($prFilter.Paths.Count -eq 0 -and $prFilter.Ignore.Count -eq 0 -and $wf.Text -match '(?m)^  pull_request:\s*$') $prFilter
    $push = Get-WorkflowPushFilter $wf.Text 'push'
    Check "${n}_filter_am_push_ausloeser" (($push.Paths.Count + $push.Ignore.Count) -gt 0) $push
    $jobs = Get-Jobs $wf.Text
    $seen = ($jobs['seen'] -join "`n")
    Check "${n}_gate_schritt_im_job_seen" ($seen -match "id: gate" -and $seen -match "if: github.event_name == 'pull_request'" -and $seen -match 'continue-on-error: true' -and
        $seen -match 'skip: \$\{\{ steps\.gate\.outputs\.skip \}\}' -and $seen -match "Get-CiRunGate" -and $seen -match "workflows/$n\.yml" -and
        $seen -match "Get-GitChangedFiles @\('HEAD\^1', 'HEAD'\)" -and $seen -notmatch 'diff --name-only') $seen
    Check "${n}_checkout_auch_fuer_anfragen" ($seen -match "if: github.event_name == 'pull_request' \|\| \(github.event_name == 'push'" -and $seen -match 'fetch-depth: 2') $null
    # Marken-Job (scripts/lib/ci_wait.ps1): faellt aus, sobald der Pruef-Teil ausfaellt, durch gate oder weil main den Stand schon sah.
    # free-gates: derselbe Job plan heisst nur dann plan-all, wenn er alle Suiten faehrt; dieselbe Regel wie Test-TestStackReleaseRef.
    $marker = $script:CiGateMarkerJob[$n]
    $mkey = if ($n -eq 'free-gates') { 'plan' } else { $marker }
    $mbody = if ($jobs.Contains($mkey)) { $jobs[$mkey] -join "`n" } else { '' }
    Check "${n}_marken_job_faellt_mit_dem_pruef_teil_aus" ($mbody -match "(?m)^    if: (always\(\) && )?needs\.seen\.outputs\.green != 'true' && needs\.seen\.outputs\.skip != 'true'\s*$") $mbody
    $nameLine = [regex]::Match($mbody, '(?m)^    name:\s*(.+?)\s*$').Groups[1].Value
    $wantName = if ($n -eq 'free-gates') { "`${{ !inputs.suites && (github.ref == 'refs/heads/main' || startsWith(github.ref, 'refs/tags/') || github.base_ref == 'main') && '$marker' || '$script:CiPartialPlanJob' }}" } else { '' }
    Check "${n}_name_des_marken_jobs" ($nameLine -ceq $wantName) $nameLine
    $result = "$n-result"
    Check "${n}_sammel_job_da" ($jobs.Contains($result)) @($jobs.Keys)
    if (-not $jobs.Contains($result)) { continue }
    $others = @($jobs.Keys | Where-Object { $_ -ne $result })
    $rbody = ($jobs[$result] -join "`n")
    $rneeds = [regex]::Match($rbody, '(?m)^    needs:\s*\[([^\]]*)\]').Groups[1].Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    $missing = @($others | Where-Object { $rneeds -notcontains $_ })
    Check "${n}_sammel_job_sieht_jeden_job" (-not $missing.Count) $missing
    Check "${n}_sammel_job_laeuft_immer_ausser_schon_gesehen" ($rbody -match "(?m)^    if: always\(\) && needs\.seen\.outputs\.green != 'true'\s*$") $rbody
    Check "${n}_sammel_job_urteil" ($rbody -match 'Get-CiRequiredResult -Needs \(\$env:NEEDS' -and $rbody -match 'NEEDS: \$\{\{ toJSON\(needs\) \}\}') $rbody
    # Ein Teil-Lauf darf den Pflicht-Namen nie tragen: free-gates hat Handstart-Auswahl (inputs.suites), genericity keine.
    $hasSuites = $wf.Text -match '(?m)^      suites:'
    $nameOk = if ($hasSuites) { $rbody -match "(?m)^    name: \$\{\{ inputs\.suites && '$n-partial' \|\| '$result' \}\}\s*$" } else { $rbody -notmatch '(?m)^    name:' -and $rbody -notmatch 'inputs\.' }
    Check "${n}_teil_lauf_traegt_nie_den_pflicht_namen" $nameOk $rbody
    foreach ($j in @($others | Where-Object { $_ -ne 'seen' })) {
        $cond = [regex]::Match(($jobs[$j] -join "`n"), '(?m)^    if:\s*(.+)$').Groups[1].Value
        Check "${n}_${j}_haengt_am_gate_schritt" ($cond.Contains("needs.seen.outputs.skip != 'true'")) $cond
    }
}

if ($script:failed) { Write-Host "ci_required_run_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'ci_required_run_test: gruen' -ForegroundColor Green }
exit $script:failed
