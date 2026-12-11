#Requires -Version 7.6
# release_ready_test.ps1 -- Release-bereit-Waechter (scripts/lib/release_ready.ps1): meldet nur, wenn Nutzer-Sichtbares da,
# samt Gesamtstand abgenommen und auf GitHub gruen ist (fehlt nur der Gesamtstand: Bitte um Vorher/Nachher); Unterbau loest nie aus und
# haelt nie auf. Urteil mit Attrappen, Eintraege aus einem Wegwerf-Repo (Merge bringt den zweiten Elter, direkter Commit sich selbst).
# Kein Docker, kein Netz.
# Usage: .\scripts\dev\release_ready_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\release_ready.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')

$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red }
}

function New-Item2([string]$Rev, [string]$Label, [string[]]$Files) { [pscustomobject]@{ Rev = $Rev; Label = $Label; Files = $Files } }
$green = @{ 'ci' = 'green'; 'free-gates' = 'green'; 'genericity' = 'green' }
$all = { param($art, $ref) $art -eq 'abnahme' }
$none = { param($art, $ref) $false }
$app = New-Item2 'aaaaaaaa11' 'feat/app' @('packages/core/build/app/index.html', 'scripts/size_lint.ps1')
$infra = New-Item2 'bbbbbbbb22' 'feat/hooks' @('scripts/lib/rule_guards.ps1', '.claude/hooks/a.ps1')
$locale = New-Item2 'cccccccc33' 'feat/texte' @('packages/finance/locales/de.json')

Write-Host '(1) Urteil'
$tip = 'ffffffff99'   # Spitze des Integrations-Stands
$r = Get-ReleaseReadiness @($app, $infra, $locale) $green $all 'v1.0.0' $tip
Assert 'Nutzer-Sichtbares, abgenommen, gruen: bereit' ($r.Ready -and $r.Line.StartsWith('Release bereit: 2 ') -and $r.Line.Contains('feat/app, feat/texte') -and $r.Line.Contains('das Release vorschlagen') -and -not $r.Line.Contains('rc vorschlagen'))
Assert 'Umfang nennt keinen Unterbau' (-not $r.Line.Contains('feat/hooks'))
$r = Get-ReleaseReadiness @($infra) $green $all 'v1.0.0' $tip
Assert 'Nur Unterbau: nie bereit' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('keine nutzer-sichtbare'))
$r = Get-ReleaseReadiness @() $green $all 'v1.0.0' $tip
Assert 'Neuer Tag, nichts seitdem: still' ((-not $r.Ready) -and -not $r.Line)
$halb = { param($art, $ref) $ref -in 'aaaaaaaa11', $tip }
$r = Get-ReleaseReadiness @($app, $infra, $locale) $green $halb 'v1.0.0' $tip
Assert 'Abnahme fehlt fuer einen Stand: nicht bereit, nennt ihn' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('feat/texte (cccccccc)') -and -not ($r.Reasons -join ';').Contains('feat/app'))
$r = Get-ReleaseReadiness @($app, $infra) $green $halb 'v1.0.0' $tip
Assert 'Unterbau ohne Abnahme haelt nicht auf (Gegenprobe)' $r.Ready
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'red'; 'genericity' = 'green' } $all 'v1.0.0' $tip
Assert 'free-gates rot: nicht bereit' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('free-gates: red'))
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'green'; 'genericity' = 'pending' } $all 'v1.0.0' $tip
Assert 'genericity laeuft noch: nicht bereit' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('genericity: pending'))
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'green' } $all 'v1.0.0' $tip 'integ/s9a'
Assert 'Lauf fehlt ganz: nicht bereit' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('genericity: none'))
Assert 'Lauf fehlt: Meldung nennt die Anfrage, kein -All' (($r.Reasons -join ';').Contains('Anfrage integ/s9a -> main') -and -not ($r.Reasons -join ';').Contains('-All'))
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green' } $all 'v1.0.0' $tip
Assert 'Ohne Zweig-Namen: Platzhalter' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('Anfrage <integ> -> main'))
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'skipped'; 'genericity' = 'skipped' } $all 'v1.0.0' $tip 'integ/s9a'
$why = $r.Reasons -join ';'
Assert 'Pruef-Teil uebersprungen: nicht bereit, nennt den Handstart auf main' ((-not $r.Ready) -and $why.Contains('workflow_run.ps1 -Workflow free-gates -Ref main') -and $why.Contains('workflow_run.ps1 -Workflow genericity -Ref main'))
Assert 'Handstart-Hinweis nennt den Ausweg, wenn main weiter ist' ($why.Contains('-Ref integ/s9a'))
Assert 'Handstart ueber die App, nicht gh' (-not $why.Contains('gh workflow run'))
# Schon zusammengefuehrt: der Stand ist main, eine Anfrage gibt es nicht mehr.
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'green' } $all 'v1.0.0' $tip 'main'
$why = $r.Reasons -join ';'
Assert 'Stand main, Lauf fehlt: Handstart statt Anfrage' ((-not $r.Ready) -and $why.Contains('fehlende Laeufe auf main') -and $why.Contains('workflow_run.ps1 -Workflow genericity -Ref main') -and -not $why.Contains('-Workflow ci ') -and -not $why.Contains('Anfrage')) $why
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'skipped'; 'genericity' = 'green' } $all 'v1.0.0' $tip 'main'
$why = $r.Reasons -join ';'
Assert 'Stand main, Pruef-Teil uebersprungen: kein Ausweg-Zweig' ($why.Contains('-Workflow free-gates -Ref main') -and -not $why.Contains('anderen Inhalt')) $why

function Run2([string]$Wf, [long]$Id, [string]$Sha, [string]$Branch, [string]$Event, [string]$Created) {
    [pscustomobject]@{ name = $Wf; path = ".github/workflows/$Wf.yml"; id = $Id; head_sha = $Sha; head_branch = $Branch; event = $Event; status = 'completed'
        conclusion = 'success'; created_at = $Created; display_title = $Wf; head_commit = [pscustomobject]@{ tree_id = 'baum1' }; pull_requests = @() }
}
$pr = @((Run2 'ci' 1 $tip 'integ/s9a' 'pull_request' '2026-01-01T10:00:00Z'), (Run2 'free-gates' 2 $tip 'integ/s9a' 'pull_request' '2026-01-01T10:00:00Z'), (Run2 'genericity' 3 $tip 'integ/s9a' 'pull_request' '2026-01-01T10:00:00Z'))
$jobs = { param($id) $c = if ($id -in 2, 3) { 'skipped' } else { 'success' }; @([pscustomobject]@{ name = 'stack-seed'; conclusion = $c }, [pscustomobject]@{ name = 'linux-setup'; conclusion = $c }) }
$v = Get-ReleaseVerdicts $pr $tip 'baum1' $jobs
Assert 'Uebersprungener Anfrage-Lauf zaehlt fuers Release nicht als gruen' ($v['ci'].verdict -eq 'green' -and $v['free-gates'].verdict -eq 'skipped' -and $v['genericity'].verdict -eq 'skipped') ($v | Out-String)
$v = Get-ReleaseVerdicts $pr $tip 'baum1' { param($id) @([pscustomobject]@{ name = 'stack-seed'; conclusion = 'success' }, [pscustomobject]@{ name = 'linux-setup'; conclusion = 'success' }) }
Assert 'Voller Anfrage-Lauf zaehlt' ($v['free-gates'].verdict -eq 'green' -and $v['genericity'].verdict -eq 'green') ($v | Out-String)
$hand = @($pr) + @((Run2 'free-gates' 4 'aaaa000000' 'main' 'workflow_dispatch' '2026-01-01T12:00:00Z'), (Run2 'genericity' 5 'aaaa000000' 'main' 'workflow_dispatch' '2026-01-01T12:00:00Z'))
$v = Get-ReleaseVerdicts $hand $tip 'baum1' $jobs
Assert 'Handstart auf main mit gleichem Inhalt zaehlt' ($v['free-gates'].verdict -eq 'green' -and $v['genericity'].verdict -eq 'green') ($v | Out-String)
$seenMain = @($pr) + @((Run2 'free-gates' 6 'aaaa000000' 'main' 'push' '2026-01-01T12:00:00Z'))
$v = Get-ReleaseVerdicts $seenMain $tip 'baum1' $jobs
Assert 'Gruener Push-Lauf auf main zaehlt nie (er ueberspringt schon Gesehenes)' ($v['free-gates'].verdict -eq 'skipped') ($v | Out-String)
$seenMain[-1].conclusion = 'failure'
$v = Get-ReleaseVerdicts $seenMain $tip 'baum1' $jobs
Assert 'Roter Push-Lauf auf main zaehlt' ($v['free-gates'].verdict -eq 'red') ($v | Out-String)
$v = Get-ReleaseVerdicts $hand $tip 'baum2' $jobs
Assert 'Handstart auf main mit anderem Inhalt zaehlt nicht' ($v['free-gates'].verdict -eq 'skipped') ($v | Out-String)
$r = Get-ReleaseReadiness @($app) $green $none 'v1.0.0' $tip
Assert 'Ohne jeden Vermerk: nicht bereit' (-not $r.Ready)
$site = New-Item2 'dddddddd44' 'feat/site' @('docs/site/content/_index.md')
$wiz = New-Item2 'eeeeeeee55' 'feat/wizard' @('provisioning/wizard/ui/start.html')
$r = Get-ReleaseReadiness @($site, $wiz) $green $all 'v1.0.0' $tip
Assert 'Doku-Site und Wizard zaehlen als Nutzer-Sichtbares' ($r.Ready -and $r.Line.Contains('2 nutzer-sichtbare'))

Write-Host '(1a) Abnahme des Gesamtstands'
$teile = { param($art, $ref) $ref -ne $tip }
$r = Get-ReleaseReadiness @($app, $locale) $green $teile 'v1.0.0' $tip
Assert 'Teile abgenommen, Spitze nicht: nicht bereit, nennt sie' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('Abnahme des Gesamtstands fehlt (ffffffff)'))
Assert 'Fehlt nur sie: Zeile bittet erst um Vorher/Nachher, eine Karte' ($r.Line.StartsWith('Release fast bereit: 2 ') -and $r.Line.Contains('erst Vorher/Nachher des Gesamtstands') -and $r.Line.Contains('eine Karte') -and $r.Line.Contains('ffffffff'))
$r = Get-ReleaseReadiness @($app, $locale) $green $none 'v1.0.0' $tip
Assert 'Fehlen auch Teile: keine Zeile' ((-not $r.Ready) -and -not $r.Line)
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'red'; 'free-gates' = 'green'; 'genericity' = 'green' } $teile 'v1.0.0' $tip
Assert 'GitHub rot: keine Zeile' ((-not $r.Ready) -and -not $r.Line)
$r = Get-ReleaseReadiness @($infra) $green $teile 'v1.0.0' $tip
Assert 'Nur Unterbau: Spitze ohne Abnahme bleibt still' ((-not $r.Ready) -and -not $r.Line -and -not ($r.Reasons -join ';').Contains('Gesamtstand'))
$r = Get-ReleaseReadiness @($app) $green $all 'v1.0.0' ''
Assert 'Spitze unbekannt: nie bereit' (-not $r.Ready)
Write-Host '(1b) Push-bereit'
$br = @(
    @{ Name = 'feat/fertig'; Head = '1111111111111111' }, @{ Name = 'feat/ohne-stempel'; Head = '2222222222222222' },
    @{ Name = 'feat/schon-oben'; Head = '3333333333333333' }, @{ Name = 'main'; Head = '4444444444444444' }
)
$unknown = { param($h) $h -ne '3333333333333333' }
$stamped = { param($n) $n -ne 'feat/ohne-stempel' }
$pl = @(Get-PushReadyLines $br $unknown $stamped)
Assert 'Gestempelt und nicht auf origin: Zeile mit Branch und Hash' ($pl.Count -eq 1 -and $pl[0] -eq 'Push-bereit, noch nicht auf origin: feat/fertig @ 111111111111')
Assert 'Ohne Stempel, schon auf origin oder main: keine Zeile (Gegenprobe)' (-not ($pl -match 'ohne-stempel|schon-oben|main'))
Assert 'Nichts offen: keine Zeile' (@(Get-PushReadyLines @() $unknown $stamped).Count -eq 0)

Write-Host '(2) Eintraege aus der Historie (Wegwerf-Repo)'
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("rr-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    Clear-GitEnvironment
    New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Write-SandboxFile 'readme.txt' "eins`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    Invoke-SandboxGit @('tag', 'v1.0.0')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/app')
    Write-SandboxFile 'packages/core/build/app/index.html' "<p>Hallo</p>`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'app')
    $appTip = ([string](& git -C $sandbox rev-parse HEAD)).Trim()
    Invoke-SandboxGit @('checkout', '-q', '-b', 'integ', 'v1.0.0')
    Write-SandboxFile 'scripts/size_lint.ps1' "1`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'direkt')
    $direct = ([string](& git -C $sandbox rev-parse HEAD)).Trim()
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', "Merge feat/app into integ", 'feat/app')
    $git = { param([string[]]$a) & git -C $sandbox @a }
    $lines = @(& $git @('rev-list', '--first-parent', '--parents', 'v1.0.0..integ'))
    $items = Get-ReleaseItems $lines { param($rev) & $git @('log', '-1', '--format=%s', $rev) } { param($b, $rev) @(& $git @('diff', '--name-only', "$b...$rev")) } { param($rev) @(& $git @('diff-tree', '--no-commit-id', '--name-only', '-r', '--root', $rev)) }
    $m = @($items | Where-Object { $_.Label -eq 'feat/app' })
    Assert 'Merge: Eintrag fuer den zweiten Elter mit Branch-Name' ($m.Count -eq 1 -and $m[0].Rev -eq $appTip -and ($m[0].Files -contains 'packages/core/build/app/index.html'))
    Assert 'Merge: Dateien nur der Branch-Seite' (-not ($m[0].Files -contains 'scripts/size_lint.ps1'))
    $d = @($items | Where-Object { $_.Rev -eq $direct })
    Assert 'Direkter Commit: Eintrag fuer sich selbst' ($d.Count -eq 1 -and ($d[0].Files -contains 'scripts/size_lint.ps1'))
    $integTip = ([string](& git -C $sandbox rev-parse HEAD)).Trim()
    $r = Get-ReleaseReadiness $items $green { param($art, $ref) $ref -in $appTip, $integTip, $direct } 'v1.0.0' $integTip
    Assert 'Vermerk am Branch-Kopf und an der Spitze: bereit' $r.Ready
    $r = Get-ReleaseReadiness $items $green { param($art, $ref) $ref -eq $appTip } 'v1.0.0' $integTip
    Assert 'Vermerk nur am Branch-Kopf: Gesamtstand fehlt' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('Gesamtstands'))
    $r = Get-ReleaseReadiness $items $green { param($art, $ref) $ref -ne $appTip } 'v1.0.0' $integTip
    Assert 'Vermerk nur am Merge-Commit reicht nicht (Gegenprobe)' (-not $r.Ready)
    Invoke-SandboxGit @('tag', 'v1.0.1')
    $lines = @(& $git @('rev-list', '--first-parent', '--parents', 'v1.0.1..integ'))
    Assert 'Nach neuem Tag: keine Eintraege mehr' ($lines.Count -eq 0)
} finally { Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host "release_ready_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
