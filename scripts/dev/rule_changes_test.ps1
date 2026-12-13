#Requires -Version 7.6
# rule_changes_test.ps1 -- prueft den Check "rule-changes" (scripts/lib/rule_changes.ps1, .github/workflows/rules.yml): Einordnung Zone /
# Wissen / keins, geaenderte Zeilen je Datei aus git diff -U0 (Loeschung, Zeile mit "--" am Anfang, binaer), Titel und Ergebnis,
# Kuerzung; Invoke-RuleCheck in einem Wegwerf-Repo mit erfundener Anfrage (Netz-Aufruf ersetzt); Anfrage zum Kopf finden, Handstart,
# Lauf nur von main; dazu, dass rules.yml (workflow_run auf ci) keinen Code der Anfrage ausfuehrt. Kein Netz, kein Docker.
# Usage: .\scripts\dev\rule_changes_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
. (Join-Path $Root 'scripts/lib/rule_changes.ps1')
. (Join-Path $Root 'scripts/lib/git_sandbox.ps1')
$script:failed = 0
function Check([string]$Name, [bool]$Ok, $Detail) {
    if ($Ok) { Write-Host "[PASS] $Name" } else { Write-Host "[FAIL] $Name" -ForegroundColor Red; if ($Detail) { Write-Host ($Detail | Out-String) }; $script:failed++ }
}
$u8 = [System.Text.UTF8Encoding]::new($false)
$def = Get-ProcessDef

# --- Einordnung (echte Ablauf-Datei) ------------------------------------------------------------------------------------
foreach ($c in @(
        @{ p = 'CLAUDE.md'; w = 'zone' }, @{ p = '.github/workflows/ci.yml'; w = 'zone' }, @{ p = 'config/process.json'; w = 'zone' },
        @{ p = 'scripts/lib/rule_changes.ps1'; w = 'zone' }, @{ p = 'scripts/CLAUDE.md'; w = 'zone' },
        @{ p = 'docs/reference/scripts.md'; w = 'knowledge' }, @{ p = 'docs/reference/ui.md'; w = 'zone' },
        @{ p = 'README.md'; w = $null }, @{ p = 'scripts/dev/rule_changes_test.ps1'; w = $null }, @{ p = 'packages/core/db/x.sql'; w = $null },  # lint-ignore: erfundener Pfad
        @{ p = 'CLAUDE.md.'; w = 'zone' })) {
    $got = Get-RuleChangeClass $c.p $def
    Check "klasse '$($c.p)' = $(if ($c.w) { $c.w } else { 'keine' })" ($got -eq $c.w) $got
}
# Bis F1 sind die Unter-CLAUDE.md Zone; ohne den Uebergang waeren sie Wissen.
$copy = Get-ProcessDef; $copy.protected_zone.include = @($copy.protected_zone.include | Where-Object { $_.path -ne '*/**/CLAUDE.md' })
Check 'unter_claude_md_ohne_uebergang_wissen' ((Get-RuleChangeClass 'scripts/CLAUDE.md' $copy) -eq 'knowledge') $null

# --- Zeilen aus dem Diff ------------------------------------------------------------------------------------------------
$diff = @(
    'diff --git a/CLAUDE.md b/CLAUDE.md', 'index 1111111..2222222 100644', '--- a/CLAUDE.md', '+++ b/CLAUDE.md', '@@ -3 +3 @@',
    '-alte Regel', '+neue Regel',
    'diff --git a/.claude/rules/sql.md b/.claude/rules/sql.md', 'deleted file mode 100644', 'index 3333333..0000000', '--- a/.claude/rules/sql.md', '+++ /dev/null', '@@ -1,2 +0,0 @@',
    '--- Kommentar in SQL', '-zweite Zeile',
    'diff --git a/docs/reference/scripts.md b/docs/reference/scripts.md', 'index 4444444..5555555 100644', '--- a/docs/reference/scripts.md', '+++ b/docs/reference/scripts.md', '@@ -9,0 +10 @@',
    '+Wissen dazu', '\ No newline at end of file',
    'diff --git a/.claude/hooks/x.bin b/.claude/hooks/x.bin', 'new file mode 100644', 'index 0000000..6666666', 'Binary files /dev/null and b/.claude/hooks/x.bin differ',
    'diff --git a/README.md b/README.md', '--- a/README.md', '+++ b/README.md', '@@ -1 +1 @@', '-a', '+b')
$parsed = ConvertFrom-RuleDiff $diff
Check 'diff_zeilen_je_datei' (($parsed['CLAUDE.md'] -join '|') -eq '-alte Regel|+neue Regel') $parsed['CLAUDE.md']
Check 'diff_loeschung_unter_altem_pfad_mit_strich_zeile' (($parsed['.claude/rules/sql.md'] -join '|') -eq '--- Kommentar in SQL|-zweite Zeile') $parsed['.claude/rules/sql.md']
Check 'diff_ohne_kein_zeilenende_hinweis' (($parsed['docs/reference/scripts.md'] -join '|') -eq '+Wissen dazu') $parsed['docs/reference/scripts.md']
Check 'diff_binaer_ohne_zeilen' ($parsed.Contains('.claude/hooks/x.bin') -and $parsed['.claude/hooks/x.bin'].Count -eq 0) $null

$files = @('CLAUDE.md', '.claude/rules/sql.md', 'docs/reference/scripts.md', '.claude/hooks/x.bin', 'README.md')
$r = Get-RuleChangeReport $files $diff $def
Check 'bericht_zone_neutral_mit_titel' ($r.Conclusion -eq 'neutral' -and $r.Title -eq 'changes rules: 3 files') $r
Check 'bericht_zone_und_wissen_getrennt' (($r.Zone -join ',') -eq '.claude/hooks/x.bin,.claude/rules/sql.md,CLAUDE.md' -and ($r.Knowledge -join ',') -eq 'docs/reference/scripts.md') $r
Check 'bericht_text_mit_zeilen' ($r.Text -match '## Protected zone \(3\)' -and $r.Text -match '## Knowledge \(1\)' -and $r.Text -match '\+neue Regel' -and $r.Text -match '\+Wissen dazu' -and $r.Text -notmatch 'README') $r.Text
Check 'bericht_binaer_benannt' ($r.Text -match 'x\.bin`\s*\n_no text line') $r.Text
Check 'bericht_summary_nennt_herkunft' ($r.Summary -match 'from main' -and $r.Summary -match 'no code') $r.Summary
$r = Get-RuleChangeReport @('CLAUDE.md') $diff $def
Check 'bericht_eine_datei_einzahl' ($r.Title -eq 'changes rules: 1 file') $r.Title
$r = Get-RuleChangeReport @('README.md', 'docs/reference/scripts.md') $diff $def
Check 'bericht_nur_wissen_success' ($r.Conclusion -eq 'success' -and $r.Title -eq 'no rule file' -and $r.Text -match '## Knowledge \(1\)') $r
$r = Get-RuleChangeReport @('README.md') $diff $def
Check 'bericht_leer_success' ($r.Conclusion -eq 'success' -and $r.Title -eq 'no rule file' -and -not $r.Text) $r
$r = Get-RuleChangeReport @() @() $def
Check 'bericht_ohne_dateien_success' ($r.Conclusion -eq 'success' -and -not $r.Zone.Count) $r
$long = @('diff --git a/CLAUDE.md b/CLAUDE.md', '--- a/CLAUDE.md', '+++ b/CLAUDE.md', '@@ -1,0 +1,50 @@') + @(1..50 | ForEach-Object { "+Zeile $_" })
$r = Get-RuleChangeReport @('CLAUDE.md') $long $def -MaxLines 5
Check 'bericht_kuerzt_je_datei' ($r.Text -match '\+Zeile 5\b' -and $r.Text -notmatch '\+Zeile 6\b' -and $r.Text -match '45 more lines') $r.Text
$r = Get-RuleChangeReport @('CLAUDE.md') $long $def -MaxChars 100
Check 'bericht_kuerzt_gesamt' ($r.Text.Length -lt 200 -and $r.Text -match 'shortened') $r.Text.Length
$caseDiff = @('diff --git a/docs/reference/UI.md b/docs/reference/UI.md', '@@ -1 +1 @@', '+gross',
    'diff --git a/docs/reference/ui.md b/docs/reference/ui.md', '@@ -1 +1 @@', '+klein')
$r = Get-RuleChangeReport @('docs/reference/UI.md', 'docs/reference/ui.md') $caseDiff $def
Check 'gross_klein_getrennt' (@($r.Zone + $r.Knowledge).Count -eq 2 -and $r.Text -match '(?s)UI\.md`\s+```diff\s+\+gross' -and $r.Text -match '(?s)ui\.md`\s+```diff\s+\+klein') $r.Text

# --- Invoke-RuleCheck in einem Wegwerf-Repo -----------------------------------------------------------------------------
Clear-GitEnvironment
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('rules_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
try {
    $origin = Join-Path $tmp 'origin.git'
    & git init -q --bare -b main $origin *> $null
    $work = Join-Path $tmp 'work'; New-Item -ItemType Directory -Force $work | Out-Null
    Initialize-GitSandbox $work
    $script:sandbox = $work
    Write-SandboxFile 'CLAUDE.md' "Regel`n"; Write-SandboxFile 'README.md' "Text`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-qm', 'basis')
    Invoke-SandboxGit @('remote', 'add', 'origin', $origin)
    Invoke-SandboxGit @('push', '-q', 'origin', 'main')
    Invoke-SandboxGit @('checkout', '-qb', 'feat/x')
    Write-SandboxFile 'CLAUDE.md' "Regel neu`n"; Write-SandboxFile 'README.md' "Text neu`n"
    Invoke-SandboxGit @('commit', '-qam', 'anfrage')
    $head = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head}:refs/pull/7/head")
    # Anfrage 8: Regel-Datei mit " im Namen (Windows kann die Datei nicht anlegen, darum nur im Index). Ohne -z gaebe git den Namen
    # in Anfuehrungszeichen mit Escapes aus, und kein Muster der Zone traefe ihn.
    Write-SandboxFile 'blob.txt' "Neue Regel`n"
    $blob = "$(& git -C $work hash-object -w blob.txt)".Trim()
    Remove-Item (Join-Path $work 'blob.txt')
    Invoke-SandboxGit @('-c', 'core.protectNTFS=false', 'update-index', '--add', '--cacheinfo', "100644,$blob,.claude/skills/a`"b/SKILL.md")
    Invoke-SandboxGit @('commit', '-qm', 'anfrage mit besonderem namen')
    $head8 = "$(& git -C $work rev-parse HEAD)".Trim()
    Invoke-SandboxGit @('push', '-q', 'origin', "${head8}:refs/pull/8/head")
    $main = Join-Path $tmp 'main'
    & git clone -q $origin $main *> $null
    $script:posted = @()
    $post = { param($Uri, $Json) $script:posted += [pscustomobject]@{ Uri = $Uri; Body = ($Json | ConvertFrom-Json) } }
    Push-Location $main
    try {
        $r = Invoke-RuleCheck -Repo 'example/repo' -Number '7' -HeadSha $head -Post $post
        $bad = Invoke-RuleCheck -Repo 'example/repo' -Number '7' -HeadSha ('0' * 40) -Post $post
        $inj = Invoke-RuleCheck -Repo 'example/repo' -Number '7; rm' -HeadSha $head -Post $post
        $odd = Invoke-RuleCheck -Repo 'example/repo' -Number '8' -HeadSha $head8 -Post $post
        $pulls = { param($Uri) @([pscustomobject]@{ number = 7; state = 'open'; head = [pscustomobject]@{ sha = $head }; base = [pscustomobject]@{ ref = 'main' } }) }
        $flow = @(Invoke-RuleWorkflow -Repo 'example/repo' -Ref 'refs/heads/main' -HeadSha $head -Get $pulls -Post $post)
    } finally { Pop-Location }
    Check 'lauf_findet_anfrage_und_legt_check_an' ($flow.Count -eq 1 -and $flow[0].Conclusion -eq 'neutral' -and $script:posted[-1].Body.head_sha -eq $head) $flow
    $b = $script:posted[0].Body
    Check 'check_auf_kopf_der_anfrage' ($script:posted[0].Uri -eq 'https://api.github.com/repos/example/repo/check-runs' -and @($def.github_gate) -ccontains $b.name -and $b.head_sha -eq $head -and $b.status -eq 'completed') $b
    Check 'check_zaehlt_nur_zone' ($b.conclusion -eq 'neutral' -and $b.output.title -eq 'changes rules: 1 file' -and $b.output.text -match '\+Regel neu') $b.output
    Check 'check_rechnet_mit_main_vom_checkout' ($r.Zone -contains 'CLAUDE.md' -and $r.Zone.Count -eq 1) $r
    Check 'neuer_kopf_heisst_failure' ($bad.Conclusion -eq 'failure' -and $script:posted[1].Body.conclusion -eq 'failure' -and $script:posted[1].Body.output.summary -match 'is now') $script:posted[1].Body
    Check 'nummer_nur_ziffern' ($inj.Conclusion -eq 'failure' -and $script:posted[2].Body.output.summary -match 'not readable') $script:posted[2].Body
    Check 'name_mit_anfuehrungszeichen_ist_zone' ($odd.Conclusion -eq 'neutral' -and $odd.Zone -contains '.claude/skills/a"b/SKILL.md' -and
        $odd.Text -match '\+Neue Regel') $odd
    Check 'kopf_nicht_ausgecheckt' ("$(& git -C $main rev-parse HEAD)".Trim() -ne $head) $null
} finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }

# --- Anfrage zum Kopf finden (Netz-Aufruf ersetzt) -----------------------------------------------------------------------
$sha = 'a' * 40; $other = 'b' * 40
function New-FakePull([int]$N, [string]$Head, [string]$Base) { [pscustomobject]@{ number = $N; state = 'open'; head = [pscustomobject]@{ sha = $Head }; base = [pscustomobject]@{ ref = $Base } } }
$script:asked = @()
$mixed = { param($Uri) $script:asked += $Uri; @((New-FakePull 7 $sha 'main'), (New-FakePull 9 $sha 'integ/s12'), (New-FakePull 11 $other 'main')) }
$got = Find-RulePullRequests -Repo 'example/repo' -HeadSha $sha -Get $mixed
Check 'finden_nur_ziel_main_mit_gleichem_kopf' (($got -join ',') -eq '7') $got
Check 'finden_fragt_offene_auf_main' ($script:asked.Count -eq 1 -and $script:asked[0] -match '^https://api\.github\.com/repos/example/repo/pulls\?state=open&base=main&per_page=100&page=1$') $script:asked
$got = Find-RulePullRequests -Repo 'example/repo' -HeadSha $other -Get { param($Uri) @((New-FakePull 7 $sha 'main')) }
Check 'finden_kein_treffer_leer' ($got.Count -eq 0) $got
$script:asked = @()
$paged = { param($Uri) $script:asked += $Uri; if ($Uri -match 'page=1$') { @(1..100 | ForEach-Object { New-FakePull $_ $other 'main' }) } else { @((New-FakePull 200 $sha 'main')) } }
$got = Find-RulePullRequests -Repo 'example/repo' -HeadSha $sha -Get $paged
Check 'finden_blaettert_bei_voller_seite' (($got -join ',') -eq '200' -and $script:asked.Count -eq 2 -and $script:asked[1] -match 'page=2$') $script:asked
# Invoke-RestMethod gibt eine JSON-Liste als ein einziges Objekt aus (Write-Output -NoEnumerate), die Attrappen oben zaehlen schon auf
$restLike = { param($Uri) Write-Output -NoEnumerate -InputObject @((New-FakePull 7 $sha 'main'), (New-FakePull 9 $sha 'integ/s12'), (New-FakePull 11 $other 'main')) }
$got = Find-RulePullRequests -Repo 'example/repo' -HeadSha $sha -Get $restLike
Check 'finden_liste_als_ein_objekt' (($got -join ',') -eq '7') $got
$err = try { Find-RulePullRequests -Repo 'example/repo' -HeadSha $sha -Get { param($Uri) throw '403 Forbidden' }; $null } catch { "$_" }
Check 'finden_api_fehler_wirft' ($err -match '403') $err
$err = try { Find-RulePullRequests -Repo 'example/repo' -HeadSha 'x; rm' -Get $mixed; $null } catch { "$_" }
Check 'finden_kopf_nur_sha' ($err -match 'not readable') $err

# Handstart: Kopf aus der API, nie aus der Eingabe; Ziel muss main sein.
$got = Get-RulePullHead -Repo 'example/repo' -Number '7' -Get { param($Uri) if ($Uri -match '/pulls/7$') { New-FakePull 7 $sha 'main' } }
Check 'handstart_kopf_aus_api' ($got -eq $sha) $got
# Nicht offen auf main (Ziel anderer Zweig, geschlossen, zusammengefuehrt) ist keine Anfrage, die der Pflicht-Check braucht: $null statt Wurf,
# damit ein Handstart mit einer solchen Nummer den Lauf nicht rot und die CI-Ampel von main nicht rot faerbt.
$got = Get-RulePullHead -Repo 'example/repo' -Number '9' -Get { param($Uri) New-FakePull 9 $sha 'integ/x' }
Check 'handstart_ziel_nicht_main_ist_null' ($null -eq $got) $got
$closed = New-FakePull 10 $sha 'main'; $closed.state = 'closed'
$got = Get-RulePullHead -Repo 'example/repo' -Number '10' -Get { param($Uri) $closed }.GetNewClosure()
Check 'handstart_geschlossene_anfrage_ist_null' ($null -eq $got) $got
$err = try { Get-RulePullHead -Repo 'example/repo' -Number '7' -Get { param($Uri) throw '502 Bad Gateway' }; $null } catch { "$_" }
Check 'handstart_api_fehler_wirft_weiter' ($err -match '502') $err
$err = try { Get-RulePullHead -Repo 'example/repo' -Number '99999' -Get { param($Uri) throw '404 Not Found' }; $null } catch { "$_" }
Check 'handstart_unbekannte_nummer_wirft_weiter' ($err -match '404') $err
$err = try { Get-RulePullHead -Repo 'example/repo' -Number '7; rm' -Get $mixed; $null } catch { "$_" }
Check 'handstart_nummer_nur_ziffern' ($err -match 'not readable') $err

# Lauf nur von main: sonst kaemen Skript und Zonen-Liste aus dem gewaehlten Zweig.
$script:posted = @()
$err = try { Invoke-RuleWorkflow -Repo 'example/repo' -Ref 'refs/heads/feat/x' -HeadSha $sha -Get $mixed -Post $post; $null } catch { "$_" }
Check 'lauf_nicht_von_main_wirft_ohne_post' ($err -match 'refs/heads/main' -and $script:posted.Count -eq 0) $err
$r = @(Invoke-RuleWorkflow -Repo 'example/repo' -Ref 'refs/heads/main' -HeadSha $other -Get { param($Uri) @() } -Post $post)
Check 'lauf_ohne_anfrage_kein_check' ($r.Count -eq 0 -and $script:posted.Count -eq 0) $r

# Handstart mit geschlossener Anfrage: gruen mit klarer Meldung, kein Check; mit offener Anfrage rechnet er wie bisher; API-Fehler bleibt rot.
$script:posted = @()
$said = & { $x = @(Invoke-RuleWorkflow -Repo 'example/repo' -Ref 'refs/heads/main' -Number '10' -Get { param($Uri) $closed }.GetNewClosure() -Post $post); $x.Count } 6>&1 | Out-String
Check 'handstart_geschlossen_kein_check_kein_wurf' ($script:posted.Count -eq 0 -and $said -match 'pull request 10 is no longer open on main' -and $said -match 'no check created') $said
$err = try { Invoke-RuleWorkflow -Repo 'example/repo' -Ref 'refs/heads/main' -Number '7' -Get { param($Uri) throw '502 Bad Gateway' } -Post $post; $null } catch { "$_" }
Check 'handstart_api_fehler_laeuft_rot' ($err -match '502' -and $script:posted.Count -eq 0) $err

# --- rules.yml: kein Code der Anfrage, enge Rechte -------------------------------------------------------------------------
$wf = [System.IO.File]::ReadAllText((Join-Path $Root '.github/workflows/rules.yml'), $u8)
Check 'ausloeser_workflow_run_auf_ci_requested' ($wf -match '(?m)^  workflow_run:' -and $wf -match '(?m)^    workflows: \[ci\]\s*$' -and $wf -match '(?m)^    types: \[requested\]\s*$' -and
    $wf -notmatch '(?m)^\s+pull_request_target:') $null
Check 'job_nur_fuer_anfragen_und_handstart_von_main' ($wf -match [regex]::Escape("if: (github.event_name == 'workflow_dispatch' && github.ref == 'refs/heads/main') || (github.event_name == 'workflow_run' && github.event.workflow_run.event == 'pull_request')")) $null
Check 'workflow_ohne_rechte_job_nur_lesen_und_checks' ($wf -match '(?m)^permissions: \{\}' -and $wf -match '(?m)^      contents: read\s*$' -and $wf -match '(?m)^      checks: write\s*$' -and
    $wf -match '(?m)^      pull-requests: read\s*$' -and @([regex]::Matches($wf, '(?m)^      [a-z-]+: (read|write)\b')).Count -eq 3) $null
Check 'checkout_ohne_ref_und_ohne_zugang' ($wf -notmatch '(?m)^\s+ref:' -and $wf -match 'persist-credentials: false' -and @([regex]::Matches($wf, 'uses: ')).Count -eq 1) $null
Check 'keine_schluessel' ($wf -notmatch 'secrets\.') $null
$run = [regex]::Match($wf, '(?ms)^        run: \|\s*\n(.*)$').Groups[1].Value
Check 'werte_der_anfrage_nur_ueber_env' ($run -and $run -notmatch '\$\{\{' -and $wf -match 'HEAD_SHA: \$\{\{ github\.event\.workflow_run\.head_sha \}\}' -and
    $wf -match 'PR_NUMBER: \$\{\{ inputs\.pr \}\}' -and $wf -match 'RUN_REF: \$\{\{ github\.ref \}\}' -and $run -match 'Invoke-RuleWorkflow') $run
Check 'job_name_compute_rule_changes' ($wf -match '(?m)^  compute-rule-changes:') $null
$ignores = @(Get-ChildItem (Join-Path $Root '.github/workflows') -Filter *.yml | Where-Object { [System.IO.File]::ReadAllText($_.FullName, $u8) -match 'zizmor: ignore\[dangerous-triggers\]' })
Check 'zizmor_vermerk_nur_hier_und_einmal' ($ignores.Count -eq 1 -and $ignores[0].Name -eq 'rules.yml' -and @([regex]::Matches($wf, 'zizmor: ignore')).Count -eq 1) @($ignores.Name)
Check 'keine_zizmor_konfiguration' (-not (Test-Path (Join-Path $Root 'zizmor.yml')) -and -not (Test-Path (Join-Path $Root '.github/zizmor.yml'))) $null

if ($script:failed) { Write-Host "rule_changes_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'rule_changes_test: gruen' -ForegroundColor Green }
exit $script:failed
