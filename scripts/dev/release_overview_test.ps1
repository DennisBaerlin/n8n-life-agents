#Requires -Version 7.6
# release_overview_test.ps1 -- Job overview von version.yml (scripts/lib/release_overview.ps1): Eingabe-Pruefung, Stand, Pflicht-Laeufe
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
Assert 'prerelease weder true noch false: abgelehnt' (((Get-VersionInputProblems 'v1.2.3' 'ja') -join ';').Contains('nur true und false'))

Write-Host '(2) Stand'
$sha = 'a' * 40
Assert 'Kopf, neue Marke, Text da: gilt' ((Get-ReleaseStateProblems 'v1.0.0' $sha $sha $false $true).Count -eq 0)
Assert 'Stand ist nicht der Kopf: abgelehnt' (((Get-ReleaseStateProblems 'v1.0.0' $sha ('b' * 40) $false $true) -join ';').Contains('neueren Stand'))
Assert 'Kopf nicht lesbar: abgelehnt' (((Get-ReleaseStateProblems 'v1.0.0' $sha '' $false $true) -join ';').Contains('nicht abrufbar'))
Assert 'Marke gibt es schon: abgelehnt' (((Get-ReleaseStateProblems 'v1.0.0' $sha $sha $true $true) -join ';').Contains('gibt es schon'))
Assert 'Versions-Text fehlt: abgelehnt, nennt die Datei' (((Get-ReleaseStateProblems 'v1.0.0' $sha $sha $false $false) -join ';').Contains('releases/v1.0.0.md'))

Write-Host '(3) Pflicht-Laeufe'
function Run2([string]$Wf, [long]$Id, [string]$Sha, [string]$Branch, [string]$Event, [string]$Conclusion = 'success', [string]$Tree = 'baum1', [string]$Status = 'completed') {
    [pscustomobject]@{ name = $Wf; path = ".github/workflows/$Wf.yml"; id = $Id; run_number = $Id; html_url = "https://example.invalid/runs/$Id"; head_sha = $Sha
        head_branch = $Branch; event = $Event; status = $Status; conclusion = $Conclusion; created_at = "2026-01-01T10:0${Id}:00Z"; updated_at = "2026-01-01T10:1${Id}:00Z"
        display_title = $Wf; head_commit = [pscustomobject]@{ tree_id = $Tree }
        pull_requests = @($(if ($Event -eq 'pull_request') { [pscustomobject]@{ base = [pscustomobject]@{ ref = 'main' } } })) }
}
$prSha = 'c' * 40
$full = { param($id) @([pscustomobject]@{ name = 'stack-seed'; conclusion = 'success' }, [pscustomobject]@{ name = 'linux-setup'; conclusion = 'success' }) }
$skip = { param($id) @([pscustomobject]@{ name = 'stack-seed'; conclusion = 'skipped' }, [pscustomobject]@{ name = 'linux-setup'; conclusion = 'skipped' }) }
# ci auf dem Merge-Commit (Push auf main), free-gates und genericity an der Anfrage nach main mit demselben Baum.
$green = @((Run2 'ci' 1 $sha 'main' 'push'), (Run2 'free-gates' 2 $prSha 'feat/s1' 'pull_request'), (Run2 'genericity' 3 $prSha 'feat/s1' 'pull_request'))
$r = Get-ReleaseRunRows $green $sha 'baum1' $full
Assert 'alle gruen (gleicher Baum zaehlt): frei' ($r.Problems.Count -eq 0 -and @($r.Rows | Where-Object { $_.Verdict -eq 'green' }).Count -eq 3)
$r = Get-ReleaseRunRows $green $sha 'baum2' $full
Assert 'anderer Baum: free-gates und genericity fehlen' ((($r.Problems -join ';') -match 'Prüfung free-gates: noch nicht gestartet \(startet die Leitung\)(;|$)') -and (($r.Problems -join ';') -match 'Prüfung genericity: noch nicht gestartet \(startet die Leitung\)(;|$)'))
$red = @((Run2 'ci' 1 $sha 'main' 'push' 'failure')) + $green[1..2]
$r = Get-ReleaseRunRows $red $sha 'baum1' $full
Assert 'ci rot: nicht frei' (($r.Problems -join ';') -eq 'Prüfung ci: rot')
$r = Get-ReleaseRunRows @($green[1..2]) $sha 'baum1' $full
Assert 'ci fehlt: nicht frei' (($r.Problems -join ';') -eq 'Prüfung ci: noch nicht gestartet (startet die Leitung)')
Assert 'fehlender voller Lauf ist rot, auch auf reinem Text-Stand (feste Liste, kein Pfad-Filter)' ((@($r.Rows.Workflow) -join ',') -eq 'ci,free-gates,genericity' -and (@($r.Rows | Where-Object { $_.Workflow -eq 'ci' })[0].Verdict -eq 'none') -and $r.Problems.Count -eq 1)
$r = Get-ReleaseRunRows $green $sha 'baum1' $skip
Assert 'Pruef-Teil uebersprungen: kein voller Lauf' ((($r.Problems -join ';') -match 'Prüfung free-gates: nur Teil-Lauf, zählt nicht') -and (($r.Problems -join ';') -match 'Prüfung genericity: nur Teil-Lauf, zählt nicht'))
$mainPush = @((Run2 'ci' 1 $sha 'main' 'push'), (Run2 'free-gates' 2 $sha 'main' 'push'), (Run2 'genericity' 3 $sha 'main' 'push'))
$r = Get-ReleaseRunRows $mainPush $sha 'baum1' $full
Assert 'gruener Push-Lauf auf main zaehlt fuer free-gates/genericity nicht' ((($r.Problems -join ';') -match 'Prüfung free-gates: noch nicht gestartet \(startet die Leitung\)(;|$)') -and (($r.Problems -join ';') -match 'Prüfung genericity: noch nicht gestartet \(startet die Leitung\)(;|$)'))
$pend = @($green[0], (Run2 'free-gates' 4 $prSha 'feat/s1' 'pull_request' '' 'baum1' 'in_progress'), $green[2])
$r = Get-ReleaseRunRows $pend $sha 'baum1' $full
Assert 'free-gates laeuft noch: nicht frei' (($r.Problems -join ';') -eq 'Prüfung free-gates: läuft noch')

Write-Host '(4) Zusammenfassung'
$ok = Get-ReleaseRunRows $green $sha 'baum1' $full
$paid = 'Bezahlte Tests: (erfundener Satz des Aufrufers)'
$md = Format-ReleaseOverview 'v1.0.0' $sha $ok.Rows $ok.Problems $paid
Assert 'freigabefähig: erster Satz sagt es und nennt den Klick' (($md -split "`n")[0] -match '^\*\*Version v1\.0\.0 kann freigegeben werden:\*\* .*Approve and deploy')
Assert 'nennt den geprüften Stand' ($md.Contains('für den Stand aaaaaaaaaaaa einmal ganz durchgelaufen'))
Assert 'Zeile je Workflow mit Ergebnis grün, Lauf-Nummer und Zeit' ($md.Contains('| Tests im Testsystem (free-gates) | grün | [Lauf #2](https://example.invalid/runs/2) | 2026-01-01T10:12:00Z |') -and $md.Contains('| Grundprüfungen (ci) | grün | [Lauf #1](https://example.invalid/runs/1) |'))
Assert 'keine englischen oder umschriebenen Urteils-Wörter' ($md -notmatch '\b(green|red|pending|skipped|gruen|laeuft)\b')
Assert 'Satz zu den bezahlten Tests vom Aufrufer' ($md.Contains($paid))
Assert 'stabile Version: kein Vorab-Satz' (-not $md.Contains('Vorab-Version'))
$md = Format-ReleaseOverview 'v1.0.0-rc.1' $sha $ok.Rows $ok.Problems $paid
Assert 'Vorab-Version: sagt, dass Installationen sie nicht von selbst holen' ($md.Contains('Vorab-Version') -and $md.Contains('nicht von selbst'))
$md = Format-ReleaseOverview 'v1.0.0' $sha @() @('Prüfung ci: rot') $paid
Assert 'nicht freigabefähig: erster Satz sagt es, nichts zu klicken, Punkte gelistet' ((($md -split "`n")[0] -match '^\*\*Version v1\.0\.0 kann noch nicht freigegeben werden:\*\* Es gibt diesmal nichts zu klicken') -and $md.Contains('- Prüfung ci: rot') -and -not $md.Contains('kann freigegeben werden'))
Assert 'ohne Läufe: sagt, warum keine Tabelle' ($md.Contains('nicht abgefragt') -and -not $md.Contains('| Prüfung |'))
$no = Get-ReleaseRunRows @($green[0]) $sha 'baum1' $full
$md = Format-ReleaseOverview 'v1.0.0' $sha $no.Rows (@('Der Beschreibungstext fehlt (erfunden).') + $no.Problems) $paid
Assert 'Prüfungen nicht doppelt: Liste zählt sie, Tabelle nennt sie' ($md.Contains('- Prüfungen: 2 noch nicht gestartet (startet die Leitung); Einzelheiten in der Tabelle unten.') -and -not $md.Contains('- Prüfung free-gates') -and $md.Contains('| Frische Installation (genericity) | noch nicht gestartet (startet die Leitung) | noch keiner | - |') -and $md.Contains('- Der Beschreibungstext fehlt (erfunden).'))

Write-Host '(5) Verdrahtung version.yml'
$wfPath = Join-Path $PSScriptRoot '..\..\.github\workflows\version.yml'
$lines = [System.IO.File]::ReadAllLines($wfPath, [System.Text.UTF8Encoding]::new($false))
$text = $lines -join "`n"
$jobs = @(Get-WorkflowJobBlocks $lines)
Assert 'zwei Jobs: overview, freigabe' ((@($jobs.Name) -join ',') -eq 'overview,freigabe')
foreach ($j in $jobs) {
    Assert "Job $($j.Name): nur auf main" ((@($j.Block | Where-Object { $_ -match "^\s+if:\s*github\.ref == 'refs/heads/main'\s*$" })).Count -eq 1)
}
Assert 'nur workflow_dispatch' ($text -match '(?m)^on:\s*\n\s+workflow_dispatch:' -and $text -notmatch '(?m)^\s+(push|pull_request|schedule|workflow_run):')
Assert 'Eingabe nie als ${{ }} in run:' (-not (@($lines | Where-Object { $_ -notmatch '^\s*[A-Z_]+:\s' -and $_ -match '\$\{\{\s*inputs\.' })).Count)
$fg = @($jobs | Where-Object { $_.Name -eq 'freigabe' })[0]
Assert 'freigabe: Umgebung release, braucht overview' (($fg.Block -join "`n") -match '(?m)^\s+environment:\s*release\s*$' -and ($fg.Block -join "`n") -match '(?m)^\s+needs:\s*overview\s*$')
$keySteps = @($fg.Steps | Where-Object { $_ -match 'secrets\.' })
Assert 'Deploy-Key nur in genau einem Schritt, dort im env' ($keySteps.Count -eq 1 -and $keySteps[0] -match 'RELEASE_DEPLOY_KEY:\s*\$\{\{\s*secrets\.RELEASE_DEPLOY_KEY\s*\}\}' -and $keySteps[0] -match 'git push --atomic')
Assert 'RELEASE_TAG als Build-Argument (Version im Abbild)' ($text -match '--build-arg "RELEASE_TAG=\$VERSION"')
Assert 'beide Plattformen' ($text -match 'for arch in amd64 arm64')

Write-Host ''
Write-Host "release_overview_test: $script:passes bestanden, $script:fails fehlgeschlagen." -ForegroundColor $(if ($script:fails) { 'Red' } else { 'Green' })
exit $script:fails
