#Requires -Version 7.6
# release_ready_test.ps1 -- Release-bereit-Waechter (scripts/lib/release_ready.ps1): meldet nur, wenn Nutzer-Sichtbares da, jedes
# Stueck mit dem Ja des Owners am Kopf seiner Anfrage nach main und der Stand auf GitHub gruen ist; Unterbau loest nie aus und haelt nie
# auf. Zuordnung Commit -> Anfrage (Select-ReleasePull) und Ja am Kopf (Test-OwnerApprovedHead) an erfundenen GitHub-Antworten,
# Eintraege aus einem Wegwerf-Repo (Merge bringt den zweiten Elter, direkter Commit sich selbst). Kein Docker, kein Netz.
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

function New-Item2([string]$Rev, [string]$Label, [string[]]$Files) { [pscustomobject]@{ Rev = $Rev; Label = $Label; Files = $Files; Commit = "m$Rev"; SecondParent = $Rev } }
$green = @{ 'ci' = 'green'; 'free-gates' = 'green'; 'genericity' = 'green' }
$all = { param($item) 'approved' }
$none = { param($item) 'missing' }
$app = New-Item2 'aaaaaaaa11' 'feat/app' @('packages/core/build/app/index.html', 'scripts/size_lint.ps1')
$infra = New-Item2 'bbbbbbbb22' 'feat/hooks' @('scripts/lib/rule_guards.ps1', '.claude/hooks/a.ps1')
$locale = New-Item2 'cccccccc33' 'feat/texte' @('packages/finance/locales/de.json')

Write-Host '(1) Urteil'
$r = Get-ReleaseReadiness @($app, $infra, $locale) $green $all 'v1.0.0'
Assert 'Nutzer-Sichtbares mit Ja, gruen: bereit' ($r.Ready -and $r.Line.StartsWith('Release bereit: 2 ') -and $r.Line.Contains('feat/app, feat/texte') -and $r.Line.Contains('das Release vorschlagen') -and -not $r.Line.Contains('rc vorschlagen'))
Assert 'Zeile: Vorher/Nachher des Gesamtstands auf derselben Karte' ($r.Line.Contains('dem Owner das Release vorschlagen, mit Vorher/Nachher des Gesamtstands auf derselben Karte (Skill /release; ein rc nur bei bekanntem Live-Risiko, mit Begruendung).'))
Assert 'Umfang nennt keinen Unterbau' (-not $r.Line.Contains('feat/hooks'))
$r = Get-ReleaseReadiness @($infra) $green $all 'v1.0.0'
Assert 'Nur Unterbau: nie bereit' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('keine nutzer-sichtbare'))
$r = Get-ReleaseReadiness @() $green $all 'v1.0.0'
Assert 'Neuer Tag, nichts seitdem: still' ((-not $r.Ready) -and -not $r.Line)
$halb = { param($item) if ($item.Rev -eq 'aaaaaaaa11') { 'approved' } else { 'missing' } }
$r = Get-ReleaseReadiness @($app, $infra, $locale) $green $halb 'v1.0.0'
Assert 'Ja fehlt fuer einen Stand: nicht bereit, nennt ihn' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('Ja bei GitHub fehlt: feat/texte (cccccccc)') -and -not ($r.Reasons -join ';').Contains('feat/app') -and -not $r.Line)
$r = Get-ReleaseReadiness @($app, $infra) $green $halb 'v1.0.0'
Assert 'Unterbau ohne Ja haelt nicht auf (Gegenprobe)' $r.Ready
$asked = [System.Collections.Generic.List[string]]::new()
$r = Get-ReleaseReadiness @($app, $infra) $green { param($item) $asked.Add($item.Label); 'approved' }.GetNewClosure() 'v1.0.0'
Assert 'Unterbau wird bei GitHub nicht abgefragt' (($asked -join ',') -eq 'feat/app') ($asked -join ',')
$r = Get-ReleaseReadiness @($app, $locale) $green { param($item) if ($item.Rev -eq 'cccccccc33') { 'no-pull' } else { 'approved' } } 'v1.0.0'
Assert 'Keine eindeutige Anfrage: nie bereit, nennt sie' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('keine eindeutige Anfrage nach main: feat/texte (cccccccc)') -and -not $r.Line)
$r = Get-ReleaseReadiness @($app) $green { param($item) throw 'HTTP 502' } 'v1.0.0'
Assert 'Abruf wirft: nie bereit, Grund genannt' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('GitHub nicht abrufbar: HTTP 502') -and -not $r.Line)
$r = Get-ReleaseReadiness @($app) $green { param($item) 'vielleicht' } 'v1.0.0'
Assert 'Unbekannte Antwort zaehlt nicht als Ja' (-not $r.Ready)
$r = Get-ReleaseReadiness @($app) $green $none 'v1.0.0'
Assert 'Ohne jedes Ja: nicht bereit, keine Zeile' ((-not $r.Ready) -and -not $r.Line)
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'red'; 'genericity' = 'green' } $all 'v1.0.0'
Assert 'free-gates rot: nicht bereit' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('free-gates: red'))
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'green'; 'genericity' = 'pending' } $all 'v1.0.0'
Assert 'genericity laeuft noch: nicht bereit' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('genericity: pending'))
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'green' } $all 'v1.0.0'
Assert 'Lauf fehlt ganz: nicht bereit' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('genericity: none'))
Assert 'Lauf fehlt: Meldung nennt den Handstart auf main, kein -All' (($r.Reasons -join ';').Contains('workflow_run.ps1 -Workflow genericity -Ref main') -and -not ($r.Reasons -join ';').Contains('-All'))
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'skipped'; 'genericity' = 'skipped' } $all 'v1.0.0'
$why = $r.Reasons -join ';'
Assert 'Pruef-Teil uebersprungen: nicht bereit, nennt den Handstart auf main' ((-not $r.Ready) -and $why.Contains('workflow_run.ps1 -Workflow free-gates -Ref main') -and $why.Contains('workflow_run.ps1 -Workflow genericity -Ref main'))
Assert 'Handstart ueber die App, nicht gh' (-not $why.Contains('gh workflow run'))
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'green' } $all 'v1.0.0'
$why = $r.Reasons -join ';'
Assert 'Stand main, Lauf fehlt: Handstart statt Anfrage' ((-not $r.Ready) -and $why.Contains('fehlende Laeufe auf main') -and $why.Contains('workflow_run.ps1 -Workflow genericity -Ref main') -and -not $why.Contains('-Workflow ci ') -and -not $why.Contains('Anfrage')) $why
$r = Get-ReleaseReadiness @($app) @{ 'ci' = 'green'; 'free-gates' = 'skipped'; 'genericity' = 'green' } $all 'v1.0.0'
$why = $r.Reasons -join ';'
Assert 'Stand main, Pruef-Teil uebersprungen: kein Ausweg-Zweig' ($why.Contains('-Workflow free-gates -Ref main') -and -not $why.Contains('anderen Inhalt')) $why
$site = New-Item2 'dddddddd44' 'feat/site' @('docs/site/content/_index.md')
$wiz = New-Item2 'eeeeeeee55' 'feat/wizard' @('provisioning/wizard/ui/start.html')
$r = Get-ReleaseReadiness @($site, $wiz) $green $all 'v1.0.0'
Assert 'Doku-Site und Wizard zaehlen als Nutzer-Sichtbares' ($r.Ready -and $r.Line.Contains('2 nutzer-sichtbare'))

Write-Host '(1a) Anfrage nach main und Ja des Owners am Kopf (erfundene GitHub-Antworten)'
function Pull([int]$N, [string]$Merge, [string]$Head, [string]$Base = 'main', [string]$Merged = '2026-01-01T10:00:00Z') {
    [pscustomobject]@{ number = $N; merge_commit_sha = $Merge; merged_at = $(if ($Merged) { $Merged } else { $null }); base = [pscustomobject]@{ ref = $Base }; head = [pscustomobject]@{ sha = $Head } }
}
function Review([string]$Login, [string]$State, [string]$Commit) { [pscustomobject]@{ user = [pscustomobject]@{ login = $Login }; state = $State; commit_id = $Commit } }
$mc = '1' * 40; $hd = '2' * 40; $own = 'besitzer'
Assert 'Merge-Commit: Anfrage mit merge_commit_sha, Kopf = zweiter Elter' ((Select-ReleasePull @((Pull 7 $mc $hd)) $mc $hd).number -eq 7)
Assert 'Anfrage offen (nicht gemergt): keine' ($null -eq (Select-ReleasePull @((Pull 7 $mc $hd 'main' '')) $mc $hd))
Assert 'anderes Ziel: keine' ($null -eq (Select-ReleasePull @((Pull 7 $mc $hd 'integ/s14')) $mc $hd))
Assert 'Kopf ungleich zweitem Elter: keine' ($null -eq (Select-ReleasePull @((Pull 7 $mc ('3' * 40))) $mc $hd))
Assert 'kein Treffer (anderer Merge-Commit): keine' ($null -eq (Select-ReleasePull @((Pull 8 ('4' * 40) $hd)) $mc $hd))
Assert 'direkter Commit ohne Anfrage: keine' ($null -eq (Select-ReleasePull @() $mc ''))
Assert 'zwei Treffer: keine' ($null -eq (Select-ReleasePull @((Pull 7 $mc $hd), (Pull 9 $mc $hd)) $mc $hd))
Assert 'Squash (ein Elter): Anfrage mit merge_commit_sha = Commit' ((Select-ReleasePull @((Pull 10 $mc ('5' * 40))) $mc '').number -eq 10)
Assert 'Ja des Besitzers am Kopf: ja' (Test-OwnerApprovedHead @((Review $own 'APPROVED' $hd)) $own $hd)
Assert 'Login ohne Gross/Klein' (Test-OwnerApprovedHead @((Review 'Besitzer' 'APPROVED' $hd)) $own $hd)
Assert 'ohne Review: nein' (-not (Test-OwnerApprovedHead @() $own $hd))
Assert 'Ja an aelterem Kopf: nein' (-not (Test-OwnerApprovedHead @((Review $own 'APPROVED' ('6' * 40))) $own $hd))
Assert 'zuletzt DISMISSED: nein' (-not (Test-OwnerApprovedHead @((Review $own 'APPROVED' $hd), (Review $own 'DISMISSED' $hd)) $own $hd))
Assert 'zuletzt CHANGES_REQUESTED: nein' (-not (Test-OwnerApprovedHead @((Review $own 'APPROVED' $hd), (Review $own 'CHANGES_REQUESTED' $hd)) $own $hd))
Assert 'Ja eines anderen: nein' (-not (Test-OwnerApprovedHead @((Review 'jemand' 'APPROVED' $hd)) $own $hd))
Assert 'Kommentar nach dem Ja aendert nichts' (Test-OwnerApprovedHead @((Review $own 'APPROVED' $hd), (Review $own 'COMMENTED' $hd)) $own $hd)
$merged = [pscustomobject]@{ Rev = $hd; Label = 'feat/app'; Files = @('packages/core/build/app/index.html'); Commit = $mc; SecondParent = $hd }
$withYes = { param($n) @((Review $own 'APPROVED' $hd)) }
$noYes = { param($n) @() }
Assert 'Zustand: Merge mit Ja am Kopf = approved' ((Get-ReleaseApprovalState $merged @((Pull 7 $mc $hd)) $withYes $own) -eq 'approved')
Assert 'Zustand: Merge ohne Ja = missing' ((Get-ReleaseApprovalState $merged @((Pull 7 $mc $hd)) $noYes $own) -eq 'missing')
Assert 'Zustand: keine Anfrage = no-pull' ((Get-ReleaseApprovalState $merged @() $withYes $own) -eq 'no-pull')
# Ueber den Seiten-Abruf wie im echten Lauf: Kaeme die Liste als ein Stueck an, saehe das Urteil bei mehreren Eintraegen kein Ja.
$paged = { param([object[]]$Entries) { param($n) Get-ReleasePages "pulls/$n/reviews" { param($p) , $Entries } }.GetNewClosure() }
$again = & $paged @((Review $own 'DISMISSED' ('6' * 40)), (Review $own 'APPROVED' $hd))
Assert 'Abruf: verworfenes Ja, dann neues Ja am Kopf = approved' ((Get-ReleaseApprovalState $merged @((Pull 7 $mc $hd)) $again $own) -eq 'approved')
$revoked = & $paged @((Review $own 'APPROVED' $hd), (Review $own 'DISMISSED' $hd))
Assert 'Abruf: Ja, danach verworfen = missing' ((Get-ReleaseApprovalState $merged @((Pull 7 $mc $hd)) $revoked $own) -eq 'missing')
Assert 'Abruf: Attrappe liefert beide Eintraege' (@(& $again 7).Count -eq 2)
$none = & $paged @()
Assert 'Abruf: keine Freigabe = missing' ((Get-ReleaseApprovalState $merged @((Pull 7 $mc $hd)) $none $own) -eq 'missing')
$twoPulls = @((Pull 8 $mc ('4' * 40)), (Pull 7 $mc $hd))
Assert 'Abruf: zwei Anfragen am Commit, die passende zaehlt' ((Get-ReleaseApprovalState $merged @(Get-ReleasePages 'commits/x/pulls' { param($p) , $twoPulls }) $withYes $own) -eq 'approved')
$pageGet = { param($p) $null = $p -match 'page=(\d+)$'; if ($Matches[1] -eq '1') { , @(1..100) } else { , @(101, 102) } }
Assert 'Abruf: zweite Seite kommt einzeln dazu' (@(Get-ReleasePages 'x' $pageGet).Count -eq 102)
$squash = [pscustomobject]@{ Rev = $mc; Label = 'squash'; Files = @('packages/core/build/app/index.html'); Commit = $mc; SecondParent = '' }
$sqPulls = @((Pull 11 $mc ('7' * 40)))
$sqYes = { param($n) @((Review $own 'APPROVED' ('7' * 40))) }
$r = Get-ReleaseReadiness @($squash) $green { param($item) Get-ReleaseApprovalState $item $sqPulls $sqYes $own }.GetNewClosure() 'v1.0.0'
Assert 'Squash mit Ja am Kopf der Anfrage: bereit' $r.Ready ($r.Reasons -join ';')
$r = Get-ReleaseReadiness @($squash) $green { param($item) Get-ReleaseApprovalState $item $sqPulls $noYes $own }.GetNewClosure() 'v1.0.0'
Assert 'Squash ohne Ja: nicht bereit' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('Ja bei GitHub fehlt: squash'))
$r = Get-ReleaseReadiness @($merged) $green { param($item) Get-ReleaseApprovalState $item @((Pull 7 $mc $hd 'main' '')) $withYes $own }.GetNewClosure() 'v1.0.0'
Assert 'Anfrage offen: nicht bereit, keine eindeutige Anfrage' ((-not $r.Ready) -and ($r.Reasons -join ';').Contains('keine eindeutige Anfrage nach main: feat/app (22222222)'))

$runTip = 'ffffffff99'   # Spitze von main
function Run2([string]$Wf, [long]$Id, [string]$Sha, [string]$Branch, [string]$Event, [string]$Created) {
    [pscustomobject]@{ name = $Wf; path = ".github/workflows/$Wf.yml"; id = $Id; head_sha = $Sha; head_branch = $Branch; event = $Event; status = 'completed'
        conclusion = 'success'; created_at = $Created; display_title = $Wf; head_commit = [pscustomobject]@{ tree_id = 'baum1' }
        pull_requests = @($(if ($Event -eq 'pull_request') { [pscustomobject]@{ base = [pscustomobject]@{ ref = 'main' } } })) }
}
$pr = @((Run2 'ci' 1 $runTip 'feat/s9a' 'pull_request' '2026-01-01T10:00:00Z'), (Run2 'free-gates' 2 $runTip 'feat/s9a' 'pull_request' '2026-01-01T10:00:00Z'), (Run2 'genericity' 3 $runTip 'feat/s9a' 'pull_request' '2026-01-01T10:00:00Z'))
$jobs = { param($id) $c = if ($id -in 2, 3) { 'skipped' } else { 'success' }; @([pscustomobject]@{ name = 'plan-all'; conclusion = $c }, [pscustomobject]@{ name = 'job-budget'; conclusion = $c }) }
$v = Get-ReleaseVerdicts $pr $runTip 'baum1' $jobs
Assert 'Uebersprungener Anfrage-Lauf zaehlt fuers Release nicht als gruen' ($v['ci'].verdict -eq 'green' -and $v['free-gates'].verdict -eq 'skipped' -and $v['genericity'].verdict -eq 'skipped') ($v | Out-String)
$v = Get-ReleaseVerdicts $pr $runTip 'baum1' { param($id) @([pscustomobject]@{ name = 'plan-all'; conclusion = 'success' }, [pscustomobject]@{ name = 'job-budget'; conclusion = 'success' }) }
Assert 'Voller Anfrage-Lauf zaehlt' ($v['free-gates'].verdict -eq 'green' -and $v['genericity'].verdict -eq 'green') ($v | Out-String)
$hand = @($pr) + @((Run2 'free-gates' 4 'aaaa000000' 'main' 'workflow_dispatch' '2026-01-01T12:00:00Z'), (Run2 'genericity' 5 'aaaa000000' 'main' 'workflow_dispatch' '2026-01-01T12:00:00Z'))
$v = Get-ReleaseVerdicts $hand $runTip 'baum1' $jobs
Assert 'Handstart auf main mit gleichem Inhalt zaehlt' ($v['free-gates'].verdict -eq 'green' -and $v['genericity'].verdict -eq 'green') ($v | Out-String)
$seenMain = @($pr) + @((Run2 'free-gates' 6 'aaaa000000' 'main' 'push' '2026-01-01T12:00:00Z'))
$v = Get-ReleaseVerdicts $seenMain $runTip 'baum1' $jobs
Assert 'Voller gruener Push-Lauf auf main zaehlt' ($v['free-gates'].verdict -eq 'green') ($v | Out-String)
$v = Get-ReleaseVerdicts $seenMain $runTip 'baum1' { param($id) @([pscustomobject]@{ name = 'stack-seed'; conclusion = 'success' }, [pscustomobject]@{ name = 'plan'; conclusion = 'skipped' }) }
Assert 'Push-Lauf auf main, der schon Gesehenes uebersprang, zaehlt nicht' ($v['free-gates'].verdict -eq 'skipped') ($v | Out-String)
$seenMain[-1].conclusion = 'failure'
$v = Get-ReleaseVerdicts $seenMain $runTip 'baum1' $jobs
Assert 'Roter Push-Lauf auf main zaehlt' ($v['free-gates'].verdict -eq 'red') ($v | Out-String)
$v = Get-ReleaseVerdicts $hand $runTip 'baum2' $jobs
Assert 'Handstart auf main mit anderem Inhalt zaehlt nicht' ($v['free-gates'].verdict -eq 'skipped') ($v | Out-String)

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
    Invoke-SandboxGit @('checkout', '-q', '-b', 'base', 'v1.0.0')
    Write-SandboxFile 'scripts/size_lint.ps1' "1`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'direkt')
    $direct = ([string](& git -C $sandbox rev-parse HEAD)).Trim()
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', "Merge feat/app into base", 'feat/app')
    $git = { param([string[]]$a) & git -C $sandbox @a }
    $lines = @(& $git @('rev-list', '--first-parent', '--parents', 'v1.0.0..base'))
    $items = Get-ReleaseItems $lines { param($rev) & $git @('log', '-1', '--format=%s', $rev) } { param($b, $rev) @(& $git @('diff', '--name-only', "$b...$rev")) } { param($rev) @(& $git @('diff-tree', '--no-commit-id', '--name-only', '-r', '--root', $rev)) }
    $m = @($items | Where-Object { $_.Label -eq 'feat/app' })
    $gh = @(Get-ReleaseItems @("$('c' * 40) $('a' * 40) $('b' * 40)") { param($rev) 'Merge pull request #62 from owner/feat/s1-x' } { param($b, $rev) @() } { param($rev) @() })
    Assert 'Anfrage von GitHub: Zweig als Etikett, nicht "pull"' ($gh[0].Label -ceq 'owner/feat/s1-x') "Etikett: $($gh[0].Label)"
    $baseTip = ([string](& git -C $sandbox rev-parse HEAD)).Trim()
    Assert 'Merge: Eintrag fuer den zweiten Elter mit Branch-Name' ($m.Count -eq 1 -and $m[0].Rev -eq $appTip -and ($m[0].Files -contains 'packages/core/build/app/index.html'))
    Assert 'Merge: Eintrag traegt Merge-Commit und zweiten Elter' ($m[0].Commit -eq $baseTip -and $m[0].SecondParent -eq $appTip)
    Assert 'Merge: Dateien nur der Branch-Seite' (-not ($m[0].Files -contains 'scripts/size_lint.ps1'))
    $d = @($items | Where-Object { $_.Rev -eq $direct })
    Assert 'Direkter Commit: Eintrag fuer sich selbst' ($d.Count -eq 1 -and ($d[0].Files -contains 'scripts/size_lint.ps1') -and $d[0].Commit -eq $direct -and -not $d[0].SecondParent)
    $pulls = @((Pull 21 $baseTip $appTip))
    $r = Get-ReleaseReadiness $items $green { param($item) Get-ReleaseApprovalState $item $pulls { param($n) @((Review $own 'APPROVED' $appTip)) } $own }.GetNewClosure() 'v1.0.0'
    Assert 'Ja am Kopf der Anfrage des Merges: bereit' $r.Ready ($r.Reasons -join ';')
    $r = Get-ReleaseReadiness $items $green { param($item) Get-ReleaseApprovalState $item $pulls { param($n) @((Review $own 'APPROVED' $baseTip)) } $own }.GetNewClosure() 'v1.0.0'
    Assert 'Ja am Merge-Commit statt am Kopf reicht nicht (Gegenprobe)' (-not $r.Ready)
    Invoke-SandboxGit @('tag', 'v1.0.1')
    $lines = @(& $git @('rev-list', '--first-parent', '--parents', 'v1.0.1..base'))
    Assert 'Nach neuem Tag: keine Eintraege mehr' ($lines.Count -eq 0)
} finally { Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host "release_ready_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
