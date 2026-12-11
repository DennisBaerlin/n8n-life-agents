#Requires -Version 7.6
# release_overview_test.ps1 -- Job uebersicht von version.yml (scripts/lib/release_overview.ps1): Eingabe-Pruefung, Stand, Pflicht-Laeufe
# (gruen, rot, fehlend auch auf reinem Text-Stand, gleicher Baum, Pruef-Teil uebersprungen, gruener Push-Lauf auf main zaehlt nicht) und
# die Zusammenfassung. Dazu die Verdrahtung von version.yml (jeder Job nur auf main, Eingabe nur ueber env, Umgebung release).
# Erfundene Laeufe, kein Netz, kein Docker.
# Usage: .\scripts\dev\release_overview_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\release_overview.ps1')
. (Join-Path $PSScriptRoot '..\lib\ci_workflow.ps1')

$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red }
}

Write-Host '(1) Eingabe'
Assert 'stabil, Vorab nein: gilt' ((Get-VersionInputProblems 'v1.2.3' 'false').Count -eq 0)
Assert 'Vorab mit Suffix, Vorab ja: gilt' ((Get-VersionInputProblems 'v1.2.3-rc.1' 'true').Count -eq 0)
Assert 'Vorab ja ohne Suffix: abgelehnt' (((Get-VersionInputProblems 'v1.2.3' 'true') -join ';').Contains('keinen Suffix'))
Assert 'Suffix, Vorab nein: abgelehnt' (((Get-VersionInputProblems 'v1.2.3-rc.1' 'false') -join ';').Contains('Vorab-Form'))
foreach ($bad in @('1.2.3', 'v1.2', 'v1.2.3+meta', 'v1.2.3; rm -rf /', '$(id)', 'v1.2.3-', '')) {
    Assert "ungueltige Version '$bad': abgelehnt" ((Get-VersionInputProblems $bad 'false').Count -eq 1)
}
Assert 'prerelease weder true noch false: abgelehnt' (((Get-VersionInputProblems 'v1.2.3' 'ja') -join ';').Contains('weder true noch false'))

Write-Host '(2) Stand'
$sha = 'a' * 40
Assert 'Kopf, neue Marke, Text da: gilt' ((Get-ReleaseStandProblems 'v1.0.0' $sha $sha $false $true).Count -eq 0)
Assert 'Stand ist nicht der Kopf: abgelehnt' (((Get-ReleaseStandProblems 'v1.0.0' $sha ('b' * 40) $false $true) -join ';').Contains('nicht der Kopf'))
Assert 'Kopf nicht lesbar: abgelehnt' (((Get-ReleaseStandProblems 'v1.0.0' $sha '' $false $true) -join ';').Contains('nicht lesbar'))
Assert 'Marke gibt es schon: abgelehnt' (((Get-ReleaseStandProblems 'v1.0.0' $sha $sha $true $true) -join ';').Contains('gibt es schon'))
Assert 'Versions-Text fehlt: abgelehnt, nennt die Datei' (((Get-ReleaseStandProblems 'v1.0.0' $sha $sha $false $false) -join ';').Contains('releases/v1.0.0.md'))

Write-Host '(3) Pflicht-Laeufe'
function Run2([string]$Wf, [long]$Id, [string]$Sha, [string]$Branch, [string]$Event, [string]$Conclusion = 'success', [string]$Tree = 'baum1', [string]$Status = 'completed') {
    [pscustomobject]@{ name = $Wf; path = ".github/workflows/$Wf.yml"; id = $Id; run_number = $Id; html_url = "https://example.invalid/runs/$Id"; head_sha = $Sha
        head_branch = $Branch; event = $Event; status = $Status; conclusion = $Conclusion; created_at = "2026-01-01T10:0${Id}:00Z"; updated_at = "2026-01-01T10:1${Id}:00Z"
        display_title = $Wf; head_commit = [pscustomobject]@{ tree_id = $Tree }; pull_requests = @() }
}
$integ = 'c' * 40
$full = { param($id) @([pscustomobject]@{ name = 'stack-seed'; conclusion = 'success' }, [pscustomobject]@{ name = 'linux-setup'; conclusion = 'success' }) }
$skip = { param($id) @([pscustomobject]@{ name = 'stack-seed'; conclusion = 'skipped' }, [pscustomobject]@{ name = 'linux-setup'; conclusion = 'skipped' }) }
# ci auf dem Merge-Commit (Push auf main), free-gates und genericity an der Anfrage auf dem Sammel-Zweig mit demselben Baum.
$green = @((Run2 'ci' 1 $sha 'main' 'push'), (Run2 'free-gates' 2 $integ 'integ/s1' 'pull_request'), (Run2 'genericity' 3 $integ 'integ/s1' 'pull_request'))
$r = Get-ReleaseRunRows $green $sha 'baum1' $full
Assert 'alle gruen (gleicher Baum zaehlt): frei' ($r.Problems.Count -eq 0 -and @($r.Rows | Where-Object { $_.Verdict -eq 'green' }).Count -eq 3)
$r = Get-ReleaseRunRows $green $sha 'baum2' $full
Assert 'anderer Baum: free-gates und genericity fehlen' ((($r.Problems -join ';') -match 'free-gates: kein Lauf') -and (($r.Problems -join ';') -match 'genericity: kein Lauf'))
$red = @((Run2 'ci' 1 $sha 'main' 'push' 'failure')) + $green[1..2]
$r = Get-ReleaseRunRows $red $sha 'baum1' $full
Assert 'ci rot: nicht frei' (($r.Problems -join ';') -eq 'ci: rot')
$r = Get-ReleaseRunRows @($green[1..2]) $sha 'baum1' $full
Assert 'ci fehlt: nicht frei' (($r.Problems -join ';') -eq 'ci: kein Lauf')
Assert 'fehlender voller Lauf ist rot, auch auf reinem Text-Stand (feste Liste, kein Pfad-Filter)' ((@($r.Rows.Workflow) -join ',') -eq 'ci,free-gates,genericity' -and (@($r.Rows | Where-Object { $_.Workflow -eq 'ci' })[0].Verdict -eq 'none') -and $r.Problems.Count -eq 1)
$r = Get-ReleaseRunRows $green $sha 'baum1' $skip
Assert 'Pruef-Teil uebersprungen: kein voller Lauf' ((($r.Problems -join ';') -match 'free-gates: kein voller Lauf') -and (($r.Problems -join ';') -match 'genericity: kein voller Lauf'))
$mainPush = @((Run2 'ci' 1 $sha 'main' 'push'), (Run2 'free-gates' 2 $sha 'main' 'push'), (Run2 'genericity' 3 $sha 'main' 'push'))
$r = Get-ReleaseRunRows $mainPush $sha 'baum1' $full
Assert 'gruener Push-Lauf auf main zaehlt fuer free-gates/genericity nicht' ((($r.Problems -join ';') -match 'free-gates: kein Lauf') -and (($r.Problems -join ';') -match 'genericity: kein Lauf'))
$pend = @($green[0], (Run2 'free-gates' 4 $integ 'integ/s1' 'pull_request' '' 'baum1' 'in_progress'), $green[2])
$r = Get-ReleaseRunRows $pend $sha 'baum1' $full
Assert 'free-gates laeuft noch: nicht frei' (($r.Problems -join ';') -eq 'free-gates: laeuft noch')

Write-Host '(4) Zusammenfassung'
$ok = Get-ReleaseRunRows $green $sha 'baum1' $full
$md = Format-ReleaseOverview 'v1.0.0' $sha $ok.Rows $ok.Problems 'keine Angabe'
Assert 'nennt Version und Stand' ($md.Contains('## Version v1.0.0 auf main aaaaaaaaaaaa') -and $md.Contains('je ein voller Lauf'))
Assert 'Zeile je Workflow mit Lauf-Nummer und Zeit' ($md.Contains('| free-gates | green | [#2](https://example.invalid/runs/2) | 2026-01-01T10:12:00Z |') -and $md.Contains('| ci | green | [#1](https://example.invalid/runs/1) |'))
Assert 'bezahlte Tests: keine Angabe' ($md.Contains('Bezahlte Tests: keine Angabe'))
Assert 'alles gruen: Satz zur Freigabe' ($md.Contains('Alles gruen'))
$md = Format-ReleaseOverview 'v1.0.0' $sha @() @('ci: rot') 'keine Angabe'
Assert 'Probleme: nicht freigabefaehig' ($md.Contains('**Nicht freigabefaehig:**') -and $md.Contains('- ci: rot') -and -not $md.Contains('Alles gruen'))

Write-Host '(5) Verdrahtung version.yml'
$wfPath = Join-Path $PSScriptRoot '..\..\.github\workflows\version.yml'
$lines = [System.IO.File]::ReadAllLines($wfPath, [System.Text.UTF8Encoding]::new($false))
$text = $lines -join "`n"
$jobs = @(Get-WorkflowJobBlocks $lines)
Assert 'zwei Jobs: uebersicht, freigabe' ((@($jobs.Name) -join ',') -eq 'uebersicht,freigabe')
foreach ($j in $jobs) {
    Assert "Job $($j.Name): nur auf main" ((@($j.Block | Where-Object { $_ -match "^\s+if:\s*github\.ref == 'refs/heads/main'\s*$" })).Count -eq 1)
}
Assert 'nur workflow_dispatch' ($text -match '(?m)^on:\s*\n\s+workflow_dispatch:' -and $text -notmatch '(?m)^\s+(push|pull_request|schedule|workflow_run):')
Assert 'Eingabe nie als ${{ }} in run:' (-not (@($lines | Where-Object { $_ -notmatch '^\s*[A-Z_]+:\s' -and $_ -match '\$\{\{\s*inputs\.' })).Count)
$fg = @($jobs | Where-Object { $_.Name -eq 'freigabe' })[0]
Assert 'freigabe: Umgebung release, braucht uebersicht' (($fg.Block -join "`n") -match '(?m)^\s+environment:\s*release\s*$' -and ($fg.Block -join "`n") -match '(?m)^\s+needs:\s*uebersicht\s*$')
$keySteps = @($fg.Steps | Where-Object { $_ -match 'secrets\.' })
Assert 'Deploy-Key nur in genau einem Schritt, dort im env' ($keySteps.Count -eq 1 -and $keySteps[0] -match 'RELEASE_DEPLOY_KEY:\s*\$\{\{\s*secrets\.RELEASE_DEPLOY_KEY\s*\}\}' -and $keySteps[0] -match 'git push --atomic')
Assert 'RELEASE_TAG als Build-Argument (Version im Abbild)' ($text -match '--build-arg "RELEASE_TAG=\$VERSION"')
Assert 'beide Plattformen' ($text -match 'for arch in amd64 arm64')

Write-Host ''
Write-Host "release_overview_test: $script:passes bestanden, $script:fails fehlgeschlagen." -ForegroundColor $(if ($script:fails) { 'Red' } else { 'Green' })
exit $script:fails
