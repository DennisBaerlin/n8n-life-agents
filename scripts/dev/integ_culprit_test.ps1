#Requires -Version 7.6
# integ_culprit_test.ps1 -- Schuldigen-Kandidaten fuer rote Jobs auf integ/* (scripts/lib/integ_culprit.ps1) an erfundenen Zweigen,
# einer erfundenen Suiten-Zuordnung und dem echten genericity-Filter. Kein Netz, kein Docker.
# Usage: .\scripts\dev\integ_culprit_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\ci_suite_paths.ps1')
. (Join-Path $PSScriptRoot '..\lib\main_push.ps1')
. (Join-Path $PSScriptRoot '..\lib\integ_culprit.ps1')

$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok, $Detail = '') {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name $($Detail | ConvertTo-Json -Compress -Depth 5)" -ForegroundColor Red }
}

$map = [pscustomobject]@{
    all    = @('provisioning/**', 'packages/**', 'scripts/lib/**')
    suites = [pscustomobject]@{ backup = @('tests/backup/**') }
    none   = @('docs/**', '**/*.md', '.claude/**', 'scripts/*.ps1', 'tests/db/**')
}
$scripts = @{ backup = @('scripts/dev/backup_test.ps1'); infra = @('scripts/dev/infra_test.ps1') }  # lint-ignore: erfundene Treiber-Pfade
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$gen = Get-WorkflowPushFilter ([System.IO.File]::ReadAllText((Join-Path $repo '.github/workflows/genericity.yml')))

function New-TestItem([string]$Label, [string[]]$Files) { [pscustomobject]@{ Label = $Label; Files = $Files } }
function New-TestJob([string]$Wf, [string]$Name) { [pscustomobject]@{ Workflow = $Wf; Name = $Name } }
$texte = New-TestItem 'feat/texte' @('docs/reference/x.md', '.claude/skills/a/SKILL.md')  # lint-ignore: erfundene Pfade
$backup = New-TestItem 'feat/backup' @('tests/backup/x.ps1')  # lint-ignore: erfundener Pfad
$infra = New-TestItem 'feat/infra' @('scripts/dev/infra_test.ps1')  # lint-ignore: erfundener Pfad
$dbz = New-TestItem 'feat/db' @('tests/db/finance/test_fn_x.sql')  # lint-ignore: erfundener Pfad
$pkg = New-TestItem 'feat/paket' @('packages/finance/db/migrations/R__fn_x.sql')  # lint-ignore: erfundener Pfad
$items = @($texte, $backup, $infra, $dbz)

Write-Host '(1) Suiten-Jobs'
$r = Get-IntegCulprits $items @(New-TestJob 'free-gates' 'suite-compose (backup_3)') $map $scripts $gen
Assert 'Suite eindeutig: nur der Zweig mit ihrer Datei' ((@($r[0].Candidates) -join ',') -eq 'feat/backup' -and -not $r[0].Unclear) $r
Assert 'Gesamturteil nennt ihn' ((Get-IntegCulpritVerdict $r) -eq 'feat/backup')
$r = Get-IntegCulprits $items @(New-TestJob 'free-gates' 'suite-compose (infra,backup_1)') $map $scripts $gen
Assert 'Suite mehrdeutig: beide Zweige' ((@($r[0].Candidates) -join ',') -eq 'feat/backup,feat/infra') $r
Assert 'mehrdeutig: kein Gesamturteil' ($null -eq (Get-IntegCulpritVerdict $r))
$r = Get-IntegCulprits @($texte, $pkg) @(New-TestJob 'free-gates' 'suite-compose (backup_3)') $map $scripts $gen
Assert 'all-Pfad betrifft jede Suite' ((@($r[0].Candidates) -join ',') -eq 'feat/paket') $r

Write-Host '(2) db-Jobs ueber die feste Liste'
$r = Get-IntegCulprits $items @(New-TestJob 'free-gates' 'db-month_end') $map $scripts $gen
Assert 'db-Job: Zweig mit tests/db' ((@($r[0].Candidates) -join ',') -eq 'feat/db') $r
$r = Get-IntegCulprits @($texte, $pkg) @(New-TestJob 'free-gates' 'db') $map $scripts $gen
Assert 'db-Job: Migration eines Pakets' ((@($r[0].Candidates) -join ',') -eq 'feat/paket') $r

Write-Host '(3) genericity ueber ihren Filter'
$r = Get-IntegCulprits @($texte, $pkg, $infra) @(New-TestJob 'genericity' 'compose-stack-cold (lan)') $map $scripts $gen
Assert 'genericity: nur der Paket-Zweig' ((@($r[0].Candidates) -join ',') -eq 'feat/paket') $r
$r = Get-IntegCulprits @($texte, $pkg, $infra) @(New-TestJob 'genericity' 'job-budget') $map $scripts $gen
Assert 'roter genericity job-budget: unklar, kein Kandidat' ($r[0].Unclear -and @($r[0].Candidates).Count -eq 0) $r
# Namen woertlich wie im Schritt gate: Fuer den push-Filter von GitHub ist \ kein Ordner-Trenner, provisioning\x.sh liegt nicht unter provisioning/.
$bs = New-TestItem 'feat/backslash' @('provisioning\x.sh')  # lint-ignore: erfundener Pfad
$r = Get-IntegCulprits @($bs, $pkg) @(New-TestJob 'genericity' 'compose-stack-cold (lan)') $map $scripts $gen
Assert 'backslash name is not under the folder' ((@($r[0].Candidates) -join ',') -eq 'feat/paket') $r
# Das Skript liest die Namen je Zweig mit demselben Leser wie der Schritt gate (-z, nur an NUL geteilt); ohne -z setzt git besondere
# Namen in Anfuehrungszeichen mit Escapes, und kein Pfad-Muster traefe sie.
$cli = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts/dev/integ_culprit.ps1'))
Assert 'script reads names like the gate step' ($cli.Contains('Get-GitChangedFiles') -and -not $cli.Contains('--name-only')) ''

Write-Host '(4) unklar'
$r = Get-IntegCulprits $items @(New-TestJob 'ci' 'prek') $map $scripts $gen
Assert 'roter ci-Job: unklar' ($r[0].Unclear -and -not @($r[0].Candidates).Count) $r
$r = Get-IntegCulprits $items @(New-TestJob 'free-gates' 'backup-roundtrip') $map $scripts $gen
Assert 'Job ohne Pfad-Zuordnung: unklar' $r[0].Unclear $r
$r = Get-IntegCulprits @($texte) @(New-TestJob 'free-gates' 'suite-compose (backup_3)') $map $scripts $gen
Assert 'kein Kandidat: unklar' ($r[0].Unclear -and -not @($r[0].Candidates).Count) $r
$r = Get-IntegCulprits $items @((New-TestJob 'free-gates' 'suite-compose (backup_3)'), (New-TestJob 'ci' 'prek')) $map $scripts $gen
Assert 'ein unklarer Job verhindert das Gesamturteil' ($null -eq (Get-IntegCulpritVerdict $r))
$r = Get-IntegCulprits $items @((New-TestJob 'free-gates' 'suite-compose (backup_3)'), (New-TestJob 'free-gates' 'db')) $map $scripts $gen
Assert 'zwei Jobs, zwei Zweige: kein Gesamturteil' ($null -eq (Get-IntegCulpritVerdict $r))
Assert 'keine roten Jobs: kein Gesamturteil' ($null -eq (Get-IntegCulpritVerdict @()))

Write-Host '(5) Sammel-Jobs und Laeufe einer Anfrage'
$r = Get-IntegCulprits $items @((New-TestJob 'free-gates' 'suite-compose (backup_3)'), (New-TestJob 'free-gates' 'free-gates-result')) $map $scripts $gen
Assert 'Sammel-Job neben rotem Job zaehlt nicht' (@($r).Count -eq 1 -and (Get-IntegCulpritVerdict $r) -eq 'feat/backup') $r
$r = Get-IntegCulprits $items @(New-TestJob 'genericity' 'genericity-result') $map $scripts $gen
Assert 'Sammel-Job allein rot: unklar' (@($r).Count -eq 1 -and $r[0].Unclear -and -not @($r[0].Candidates).Count) $r
$r = Get-IntegCulprits $items @((New-TestJob 'free-gates' 'suite-compose (backup_3)'), (New-TestJob 'free-gates' 'free-gates-partial')) $map $scripts $gen
Assert 'Sammel-Job im Teil-Lauf neben rotem Job zaehlt nicht' (@($r).Count -eq 1 -and $r[0].Name -eq 'suite-compose (backup_3)') $r
$r = Get-IntegCulprits $items @((New-TestJob 'free-gates' 'free-gates-result'), (New-TestJob 'genericity' 'compose-stack-cold (lan)')) $map $scripts $gen
Assert 'Sammel-Job eines anderen Laufs bleibt' (@($r | Where-Object Name -EQ 'free-gates-result').Count -eq 1) $r
$pr = { param($id, $sha, $ev = 'pull_request', $base = 'main') [pscustomobject]@{ id = $id; head_sha = $sha; head_branch = 'integ/s1'; event = $ev; pull_requests = @([pscustomobject]@{ base = [pscustomobject]@{ ref = $base } }) } }
$src = Get-IntegCulpritRunSource @((& $pr 11 'aaa'), (& $pr 12 'aaa'))
Assert 'Laeufe einer Anfrage: Kopf und Zweig' ($src.Tip -eq 'aaa' -and $src.Branch -eq 'integ/s1') $src
foreach ($c in @(@{ n = 'verschiedene Staende'; r = @((& $pr 11 'aaa'), (& $pr 12 'bbb')); m = 'verschiedenen' },
        @{ n = 'Handstart statt Anfrage'; r = @(& $pr 11 'aaa' 'workflow_dispatch'); m = 'keiner Anfrage' },
        @{ n = 'Anfrage auf anderen Zweig'; r = @(& $pr 11 'aaa' 'pull_request' 'integ/s2'); m = 'keiner Anfrage' },
        @{ n = 'keine Laeufe'; r = @(); m = 'keine Laeufe' })) {
    $msg = try { Get-IntegCulpritRunSource $c.r | Out-Null; '' } catch { $_.Exception.Message }
    Assert "Lauf-Eingang verweigert: $($c.n)" ($msg -match $c.m) $msg
}

Write-Host "integ_culprit_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
