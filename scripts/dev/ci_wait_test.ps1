#Requires -Version 7.6
# Urteil des Warte-Modus von scripts/check_ci_status.ps1 (-Wait) an erfundenen Lauf-Listen: gruen, rot, laeuft noch,
# kein Lauf fuer den Stand, neuer Anlauf nach rotem Lauf, grosse Lauf-Nummer bleibt ganzzahlig; dazu die Ampel ohne -Wait
# (Get-CiLatestMainRuns: juengster Lauf je Workflow-Datei auf main). Kein Netz, kein Token.
# Usage: .\scripts\dev\ci_wait_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\ci_wait.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
function Run([string]$Name, [string]$Sha, [string]$Status, [string]$Conclusion, [string]$Created, [long]$Id = 1) {
    return [pscustomobject]@{ name = $Name; path = ".github/workflows/$Name.yml"; head_sha = $Sha; status = $Status
        conclusion = $Conclusion; created_at = $Created; id = $Id; html_url = "https://example.invalid/runs/$Id"; head_branch = 'feat/s1'
        pull_requests = @([pscustomobject]@{ base = [pscustomobject]@{ ref = 'main' } }) }   # Standard: Lauf an einer Anfrage nach main
}
$sha = 'aaaaaaa1111111111111111111111111111111111'
$other = 'bbbbbbb2222222222222222222222222222222222'

$v = Get-CiWaitVerdict -Runs @(Run 'genericity' $sha 'completed' 'success' '2026-01-01T10:00:00Z') -Workflow 'genericity' -Sha 'aaaaaaa'
Check 'abgeschlossen + success = green' ($v.verdict -eq 'green') $v.verdict
$v = Get-CiWaitVerdict -Runs @(Run 'genericity' $sha 'completed' 'failure' '2026-01-01T10:00:00Z') -Workflow 'genericity' -Sha $sha
Check 'abgeschlossen + failure = red' ($v.verdict -eq 'red') $v.verdict
$v = Get-CiWaitVerdict -Runs @(Run 'genericity' $sha 'completed' 'cancelled' '2026-01-01T10:00:00Z') -Workflow 'genericity' -Sha $sha
Check 'abgebrochen = red' ($v.verdict -eq 'red') $v.verdict
foreach ($end in 'skipped', 'neutral', 'timed_out') {
    $v = Get-CiWaitVerdict -Runs @(Run 'ci' $sha 'completed' $end '2026-01-01T10:00:00Z') -Workflow 'ci' -Sha $sha
    Check "abgeschlossen + $end = red (gruen ist nur success: ein uebersprungener Lauf hat nichts geprueft)" ($v.verdict -eq 'red') $v.verdict
}
$v = Get-CiWaitVerdict -Runs @(Run 'genericity' $sha 'in_progress' '' '2026-01-01T10:00:00Z') -Workflow 'genericity' -Sha $sha
Check 'laeuft noch = pending' ($v.verdict -eq 'pending') $v.verdict
$v = Get-CiWaitVerdict -Runs @(Run 'genericity' $other 'completed' 'success' '2026-01-01T10:00:00Z') -Workflow 'genericity' -Sha $sha
Check 'Lauf nur auf anderem Stand = none' ($v.verdict -eq 'none') $v.verdict
$v = Get-CiWaitVerdict -Runs @(Run 'ci' $sha 'completed' 'success' '2026-01-01T10:00:00Z') -Workflow 'genericity' -Sha $sha
Check 'anderer Workflow zaehlt nicht' ($v.verdict -eq 'none') $v.verdict
$v = Get-CiWaitVerdict -Runs @(
    (Run 'release' $sha 'completed' 'failure' '2026-01-01T10:00:00Z' 5),
    (Run 'release' $sha 'queued' '' '2026-01-01T11:00:00Z' 6)) -Workflow 'release' -Sha $sha
Check 'juengster Lauf entscheidet (neuer Anlauf laeuft)' ($v.verdict -eq 'pending' -and $v.run.id -eq 6) "$($v.verdict) $($v.run.id)"
$v = Get-CiWaitVerdict -Runs @(Run 'ci' $sha 'completed' 'success' '2026-01-01T10:00:00Z' 19876543210) -Workflow 'ci' -Sha $sha
Check 'Lauf-Nummer bleibt ganzzahlig im Text' ((Format-CiWaitLine $v) -match '19876543210' -and (Format-CiWaitLine $v) -notmatch 'E\+') (Format-CiWaitLine $v)
$v = Get-CiWaitVerdict -Runs @() -Workflow 'ci' -Sha $sha
Check 'leere Liste = none' ($v.verdict -eq 'none') $v.verdict
Check 'Exit-Code: green 0, red 1, alles andere 2' ((Get-CiWaitExitCode 'green') -eq 0 -and (Get-CiWaitExitCode 'red') -eq 1 -and (Get-CiWaitExitCode 'pending') -eq 2 -and (Get-CiWaitExitCode 'none') -eq 2) ''
# Handstart mit Suiten-Auswahl (run-name traegt den Merker): prueft nicht den ganzen Stand, zaehlt nie.
$part = Run 'free-gates' $sha 'completed' 'success' '2026-01-01T12:00:00Z' 7
$part | Add-Member display_title 'free-gates [Auswahl] backup'; $part | Add-Member event 'workflow_dispatch'
$v = Get-CiWaitVerdict -Runs @($part) -Workflow 'free-gates' -Sha $sha
Check 'nur ein gruener Auswahl-Lauf = none' ($v.verdict -eq 'none') $v.verdict
$v = Get-CiWaitVerdict -Runs @((Run 'free-gates' $sha 'completed' 'failure' '2026-01-01T10:00:00Z' 3), $part) -Workflow 'free-gates' -Sha $sha
Check 'juengerer Auswahl-Lauf ueberdeckt den vollen roten nicht' ($v.verdict -eq 'red' -and $v.run.id -eq 3) "$($v.verdict) $($v.run.id)"
$pr = Run 'free-gates' $sha 'completed' 'success' '2026-01-01T12:00:00Z' 8
$pr | Add-Member display_title 'free-gates [Auswahl] im Titel eines PR'; $pr | Add-Member event 'pull_request'
$v = Get-CiWaitVerdict -Runs @($pr) -Workflow 'free-gates' -Sha $sha
Check 'Merker im Titel eines PR-Laufs: voller Lauf' ($v.verdict -eq 'green') $v.verdict
# free-gates auf einem feat-Branch faehrt nur betroffene Suiten auf fortgeschriebenem Seed: zaehlt nie; ci dort zaehlt.
$feat = Run 'free-gates' $sha 'completed' 'success' '2026-01-01T12:00:00Z' 9; $feat.head_branch = 'feat/x'; $feat.pull_requests = @()
Check 'free-gates auf feat-Branch = none' ((Get-CiWaitVerdict -Runs @($feat) -Workflow 'free-gates' -Sha $sha).verdict -eq 'none') ''
Check '-IncludeBranchRuns: free-gates auf feat-Branch zaehlt' ((Get-CiWaitVerdict -Runs @($feat) -Workflow 'free-gates' -Sha $sha -IncludeBranchRuns).verdict -eq 'green') ''
Check '-IncludeBranchRuns: Auswahl-Lauf zaehlt weiter nie' ((Get-CiWaitVerdict -Runs @($part) -Workflow 'free-gates' -Sha $sha -IncludeBranchRuns).verdict -eq 'none') ''
$featPr = Run 'free-gates' $sha 'completed' 'success' '2026-01-01T12:00:00Z' 10; $featPr.head_branch = 'feat/x'
Check 'free-gates im PR nach main zaehlt' ((Get-CiWaitVerdict -Runs @($featPr) -Workflow 'free-gates' -Sha $sha).verdict -eq 'green') ''
$featCi = Run 'ci' $sha 'completed' 'success' '2026-01-01T12:00:00Z' 11; $featCi.head_branch = 'feat/x'
Check 'ci auf feat-Branch zaehlt' ((Get-CiWaitVerdict -Runs @($featCi) -Workflow 'ci' -Sha $sha).verdict -eq 'green') ''
# Ampel (ohne -Wait): je Workflow-Datei der juengste abgeschlossene Lauf auf main. Mit run-name im Workflow traegt das Feld name den
# Titel des Laufs (bei free-gates die Commit-Message): gruppiert wird darum nach der Datei.
function MainRun([string]$Wf, [string]$Name, [string]$Conclusion, [string]$Created, [string]$Branch = 'main') {
    $r = Run $Wf $sha 'completed' $Conclusion $Created; $r.name = $Name; $r.head_branch = $Branch; return $r
}
# PR eines Forks aus dessen eigenem main: head_branch ist ebenfalls main, der Lauf gehoert aber nicht zum Stand von main.
$forkPr = MainRun 'ci' 'ci' 'failure' '2026-01-01T15:00:00Z'; $forkPr | Add-Member event 'pull_request'
$rows = @(Get-CiLatestMainRuns @(
        (MainRun 'free-gates' 'free-gates' 'success' '2026-01-01T10:00:00Z'),
        (MainRun 'free-gates' 'fix: etwas am Installer' 'failure' '2026-01-01T12:00:00Z'),
        (MainRun 'ci' 'ci' 'success' '2026-01-01T12:00:00Z'),
        (MainRun 'ci' 'ci' 'failure' '2026-01-01T13:00:00Z' 'feat/x'),
        (MainRun 'release' 'release' 'failure' '2026-01-01T09:00:00Z' 'v1.2.3'),
        (MainRun 'release' 'release' 'success' '2026-01-01T14:00:00Z' 'feat/x'),
        $forkPr))
$fg = @($rows | Where-Object { $_.Workflow -eq 'free-gates' })
Check 'Ampel: Lauf mit eigenem Titel zaehlt zu seinem Workflow (juengster free-gates-Lauf ist rot)' ($fg.Count -eq 1 -and -not $fg[0].Ok) "$($fg.Count) $($fg.Ok)"
Check 'Ampel: je Workflow-Datei genau eine Zeile' ($rows.Count -eq 3) (($rows | ForEach-Object { $_.Workflow }) -join ',')
Check 'Ampel: Branch-Lauf und PR-Lauf eines Forks zaehlen nicht fuer main' (@($rows | Where-Object { $_.Workflow -eq 'ci' })[0].Ok) ''
Check 'Ampel: release zaehlt auf dem Tag, nicht auf einem Branch' (-not @($rows | Where-Object { $_.Workflow -eq 'release' })[0].Ok) ''

# --- Warte-Kern Invoke-CiWait (Skript -Wait): mehrere Workflows, Ersatz-Abfrage, Frist, Branch, Stoerung; Fake-Uhr, kein Netz ---
$t0 = [datetime]::Parse('2026-01-01T10:00:00Z', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
function Sim([string[]]$Wf, [scriptblock]$Filtered, [scriptblock]$All, [hashtable]$Extra = @{}) {
    $script:clock = $t0; $script:said = New-Object System.Collections.Generic.List[string]; $script:calls = @{ f = 0; a = 0; s = 0 }; $script:firstAll = $null
    $splat = @{ Workflows = $Wf; Sha = $sha; FetchFiltered = $Filtered; FetchAll = $All; PollSeconds = 30
        Now = { $script:clock }; Sleep = { param($s) $script:clock = $script:clock.AddSeconds($s) }; Say = { param($t) $script:said.Add($t) }
        Status = { $script:calls.s++; 'Actions: major_outage' } }
    foreach ($k in $Extra.Keys) { $splat[$k] = $Extra[$k] }
    return Invoke-CiWait @splat
}
function Mins { return ($script:clock - $t0).TotalMinutes }
function Said { return ($script:said -join ' | ') }
$gr = { param($s, $b) $script:calls.f++; @((Run 'ci' $sha 'completed' 'success' '2026-01-01T10:00:00Z' 1), (Run 'genericity' $sha 'completed' 'success' '2026-01-01T10:00:00Z' 2), (Run 'free-gates' $sha 'completed' 'success' '2026-01-01T10:00:00Z' 3)) }
$none = { $script:calls.a++; @() }
$res = Sim @('ci', 'genericity', 'free-gates') $gr $none
Check 'Warte-Kern: drei Workflows gruen in einem Zyklus: Exit 0, sofort, eine Abfrage' ($res.Exit -eq 0 -and (Mins) -eq 0 -and $script:calls.f -eq 1) "$($res.Exit) $(Mins) $($script:calls.f)"

# leere gefilterte Liste (GitHub gestoert): erst nach 2 Minuten die ungefilterte Liste, mit Hinweis auf githubstatus
$empty = { param($s, $b) $script:calls.f++; @() }
$allRuns = { $script:calls.a++; if (-not $script:firstAll) { $script:firstAll = Mins }; @((Run 'ci' $sha 'completed' 'success' '2026-01-01T10:00:00Z' 11), (Run 'ci' $other 'completed' 'failure' '2026-01-01T11:00:00Z' 12)) }
$res = Sim @('ci') $empty $allRuns
Check 'leere gefilterte Liste: nach 2 min kommt die ungefilterte, gruen aus ihr (Lauf eines anderen Hash zaehlt nicht)' ($res.Exit -eq 0 -and $script:firstAll -ge 2 -and $script:firstAll -lt 2.6) "exit=$($res.Exit) firstAll=$($script:firstAll)"
Check 'leere gefilterte Liste: Meldung nennt ungefilterte Liste und githubstatus.com mit Stand' ((Said) -match 'ungefilterte Liste' -and (Said) -match 'githubstatus\.com: Actions: major_outage' -and $script:calls.s -eq 1) (Said)
Check 'leere gefilterte Liste: die Zeile des Laufs sagt, dass sie aus der ungefilterten Liste kommt' ((Said) -match '\[ungefilterte Liste\]') (Said)
$res = Sim @('ci') $empty $allRuns @{ Status = { $null } }
Check 'githubstatus nicht abrufbar: die Meldung sagt es, das Urteil bleibt' ($res.Exit -eq 0 -and (Said) -match 'githubstatus\.com: nicht abrufbar') (Said)

# Lauf erscheint spaeter: erst leer, ab 5 min laeuft er, ab 8 min gruen
$late = { param($s, $b) $m = Mins; if ($m -lt 5) { @() } elseif ($m -lt 8) { @(Run 'ci' $sha 'in_progress' '' '2026-01-01T10:05:00Z' 21) } else { @(Run 'ci' $sha 'completed' 'success' '2026-01-01T10:05:00Z' 21) } }
$res = Sim @('ci') $late { @() }
Check 'Lauf erscheint spaeter: wird nicht verpasst, Exit 0 zwischen 8 und 9 min' ($res.Exit -eq 0 -and (Mins) -ge 8 -and (Mins) -lt 9) "$($res.Exit) $(Mins)"

# roter Lauf: sofort Ende, auch wenn andere Workflows noch laufen oder fehlen
$red = { param($s, $b) @((Run 'ci' $sha 'completed' 'success' '2026-01-01T10:00:00Z' 1), (Run 'genericity' $sha 'completed' 'failure' '2026-01-01T10:00:00Z' 2), (Run 'free-gates' $sha 'in_progress' '' '2026-01-01T10:00:00Z' 3)) }
$res = Sim @('ci', 'genericity', 'free-gates', 'desktop') $red $none
Check 'roter Lauf: Exit 1 sofort (keine Wartezeit), nennt Workflow und Lauf-Nummer' ($res.Exit -eq 1 -and (Mins) -eq 0 -and (Said) -match 'ROT: genericity' -and (Said) -match 'workflow_run\.ps1 -LogFailed 2\b') "$($res.Exit) $(Mins) $(Said)"

# Hoechstdauer: nichts wird fertig -> Exit 3 nach genau der Frist, mit Zwischenstand je Workflow
$pend = { param($s, $b) @(Run 'ci' $sha 'in_progress' '' '2026-01-01T10:00:00Z' 31) }
$pend2 = { param($s, $b) @((Run 'ci' $sha 'in_progress' '' '2026-01-01T10:00:00Z' 31), (Run 'genericity' $sha 'queued' '' '2026-01-01T10:00:00Z' 32)) }
$res = Sim @('ci', 'genericity') $pend2 $none @{ MaxMinutes = 12 }
Check 'Hoechstdauer 12 min: Exit 3 (noch offen) nicht spaeter als nach 12 min' ($res.Exit -eq 3 -and (Mins) -ge 12 -and (Mins) -le 12.01) "$($res.Exit) $(Mins)"
Check 'Hoechstdauer: Zwischenstand nennt jeden Workflow mit Stand und Lauf-Nummer' ((Said) -match 'NOCH OFFEN' -and (Said) -match 'Zwischenstand nach' -and (Said) -match 'ci: pending \(Run 31\)' -and (Said) -match 'genericity: pending \(Run 32\)') (Said)
$res = Sim @('ci', 'genericity') $pend $none @{ MaxMinutes = 9 }
Check 'Hoechstdauer 9 min: ein Workflow ohne Lauf steht im Zwischenstand als "kein Lauf gefunden"' ($res.Exit -eq 3 -and (Said) -match 'genericity: kein Lauf gefunden') "$($res.Exit) $(Said)"
$res = Sim @('ci', 'genericity') $pend $none @{ MaxMinutes = 12 }
Check 'ein Workflow ohne Lauf nach 10 min (auch ungefiltert): Exit 2, noch vor der Frist von 12 min' ($res.Exit -eq 2 -and (Mins) -le 10.01 -and (Said) -match "Lauf von 'genericity'") "$($res.Exit) $(Mins) $(Said)"
$res = Sim @('ci') $pend $none @{ MaxMinutes = 3; PollSeconds = 50 }
Check 'Hoechstdauer 3 min bei Takt 50 s: der Schlaf wird gekappt, Ende nicht nach 3 min' ($res.Exit -eq 3 -and (Mins) -le 3.01) "$($res.Exit) $(Mins)"

# derselbe Hash auf zwei Branches
$two = { param($s, $b) @((Run 'free-gates' $sha 'completed' 'success' '2026-01-01T10:00:00Z' 41), (& { $x = Run 'free-gates' $sha 'completed' 'failure' '2026-01-01T11:00:00Z' 42; $x.head_branch = 'feat/y'; $x })) }
$res = Sim @('free-gates') $two $none @{ Branch = 'feat/s1' }
Check 'zwei Branches, gleicher Hash, -Branch feat/s1: der gruene Lauf dieses Branch' ($res.Exit -eq 0 -and (Said) -match 'Run 41') (Said)
$res = Sim @('free-gates') $two $none @{ Branch = 'feat/y' }
Check 'zwei Branches, gleicher Hash, -Branch feat/y: der rote Lauf dieses Branch' ($res.Exit -eq 1 -and (Said) -match 'workflow_run\.ps1 -LogFailed 42\b' -and (Said) -notmatch 'gh run view') (Said)
$res = Sim @('free-gates') $two $none
Check 'zwei Branches ohne -Branch: der juengste zaehlt und eine Warnung nennt beide Branches' ($res.Exit -eq 1 -and (Said) -match 'WARNUNG' -and (Said) -match 'feat/y' -and (Said) -match 'feat/s1') (Said)
$res = Sim @('free-gates') $two $none @{ Branch = 'nicht/da'; MaxMinutes = 4 }
Check '-Branch ohne Lauf auf diesem Branch: kein Urteil aus dem anderen Branch (Exit 3)' ($res.Exit -eq 3) "$($res.Exit)"
$v = Get-CiWaitVerdict -Runs (& $two $sha '') -Workflow 'free-gates' -Sha $sha -Branch 'feat/s1'
Check 'Get-CiWaitVerdict -Branch filtert auf head_branch' ($v.verdict -eq 'green') $v.verdict

# Stoerung
$boom = { param($s, $b) $script:calls.f++; throw 'HTTP 502' }
$res = Sim @('ci') $boom $allRuns
Check 'Stoerung: gefilterte Abfrage wirft -> sofort die ungefilterte Liste, Exit 0, githubstatus gemeldet' ($res.Exit -eq 0 -and (Mins) -lt 1 -and (Said) -match 'major_outage') "$($res.Exit) $(Mins) $(Said)"
$boomAll = { $script:calls.a++; throw 'HTTP 502' }
$res = Sim @('ci') $boom $boomAll
Check 'Stoerung: beide Abfragen werfen -> Exit 2 nach fuenf Versuchen (nie endlos)' ($res.Exit -eq 2 -and $script:calls.f -eq 5 -and (Said) -match 'fuenfmal nicht abrufbar') "$($res.Exit) f=$($script:calls.f) $(Said)"
$res = Sim @('ci') $empty $none @{ MaxMinutes = 15 }
Check 'leer und ungefiltert leer: Exit 2 nach 10 min (kein Lauf, auch nicht in der ungefilterten Liste)' ($res.Exit -eq 2 -and (Mins) -ge 10 -and (Mins) -le 10.6 -and (Said) -match 'ungefilterten Liste') "$($res.Exit) $(Mins) $(Said)"
$res = Sim @('ci') $empty $none @{ MaxMinutes = 6 }
Check 'leer und Frist 6 min: Exit 3 vor den 10 min (Frist gilt zuerst)' ($res.Exit -eq 3 -and (Mins) -le 6.01) "$($res.Exit) $(Mins)"

# -RunId: genau dieser Lauf, ohne Listen
$res = Sim @('free-gates') { throw 'darf nicht gerufen werden' } { throw 'darf nicht gerufen werden' } @{ RunId = 123456789; FetchRun = { param($id) Run 'free-gates' $sha 'completed' 'success' '2026-01-01T10:00:00Z' $id } }
Check '-RunId: Lauf per Nummer gruen = Exit 0, die Listen werden nicht abgefragt' ($res.Exit -eq 0) "$($res.Exit) $(Said)"
$res = Sim @('free-gates') { throw 'x' } { throw 'x' } @{ RunId = 7; FetchRun = { param($id) Run 'free-gates' $sha 'completed' 'failure' '2026-01-01T10:00:00Z' $id } }
Check '-RunId: roter Lauf = Exit 1' ($res.Exit -eq 1) "$($res.Exit)"

# Skript-Rahmen: harte Decke, Alias, Liste (ohne Netz: die Pruefung der Parameter kommt vor jedem Abruf)
$ci = Join-Path $PSScriptRoot '..\check_ci_status.ps1'
$o = & (Get-Process -Id $PID).Path -NoProfile -File $ci -Wait ci -MaxMinutes 16 2>&1 | Out-String
Check '-MaxMinutes 16 scheitert laut' ($LASTEXITCODE -ne 0 -and $o -match 'nur von 0,01 bis 15') $o
$o = & (Get-Process -Id $PID).Path -NoProfile -File $ci -Wait ci -TimeoutMin 90 2>&1 | Out-String
Check 'Alias -TimeoutMin 90 scheitert laut (keine Hintertuer fuer lange Wachen)' ($LASTEXITCODE -ne 0 -and $o -match 'nur von 0,01 bis 15') $o
$o2 = & (Get-Process -Id $PID).Path -NoProfile -File $ci -Wait ci,genericity -RunId 5 -Sha HEAD -MaxMinutes 1 2>&1 | Out-String
Check '-RunId mit zwei Workflows: nicht entschieden (Exit 2)' ($LASTEXITCODE -eq 2 -and $o2 -match 'genau einen Workflow') $o2
$src = [System.IO.File]::ReadAllText($ci)
Check 'check_ci_status.ps1 laeuft -Wait als beaufsichtigtes Kind (Invoke-BoundedProcess, harte Frist = -MaxMinutes + 25 s)' ($src.Contains('Invoke-BoundedProcess') -and $src.Contains('$MaxMinutes * 60 + 25')) ''
Write-Host 'Test-CiSeenGreen (main-Lauf ueberspringt, wenn der Stand schon gruen war):'
function GateJobs([string]$Marker) { return { param($id) @([pscustomobject]@{ name = 'seen'; conclusion = 'success' }, [pscustomobject]@{ name = 'plan-all'; conclusion = $Marker }, [pscustomobject]@{ name = 'job-budget'; conclusion = $Marker }) }.GetNewClosure() }
$full = GateJobs 'success'
$gateSkipped = GateJobs 'skipped'
function SeenRun([string]$Wf, [string]$Branch, [string]$Status, [string]$Conclusion, [string]$Created, [long]$Id, [string]$Event = 'push', [string]$Title = 'x') {
    return [pscustomobject]@{ name = $Wf; path = ".github/workflows/$Wf.yml"; head_sha = $sha; status = $Status; conclusion = $Conclusion
        created_at = $Created; id = $Id; head_branch = $Branch; event = $Event; display_title = $Title
        pull_requests = @($(if ($Branch -eq 'feat/s1') { [pscustomobject]@{ base = [pscustomobject]@{ ref = 'main' } } })) }
}
$own = SeenRun 'free-gates' 'main' 'in_progress' '' '2026-01-01T12:00:00Z' 99
$prOkRun = SeenRun 'free-gates' 'feat/s1' 'completed' 'success' '2026-01-01T10:00:00Z' 10 'pull_request' 'free-gates'
Check 'gruener Anfrage-Lauf desselben Stands: gesehen' (Test-CiSeenGreen -FetchJobs $full -Runs @($own, $prOkRun) -Workflow 'free-gates' -Sha $sha -OwnRunId 99) ''
Check 'nur der eigene laufende Lauf: nicht gesehen' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($own) -Workflow 'free-gates' -Sha $sha -OwnRunId 99)) ''
$prRedRun = SeenRun 'free-gates' 'feat/s1' 'completed' 'failure' '2026-01-01T11:00:00Z' 11
Check 'neuerer roter Anfrage-Lauf schlaegt den gruenen' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($own, $prOkRun, $prRedRun) -Workflow 'free-gates' -Sha $sha -OwnRunId 99)) ''
$prLiveRun = SeenRun 'free-gates' 'feat/s1' 'in_progress' '' '2026-01-01T11:30:00Z' 12
Check 'laufender Wiederholungs-Lauf zaehlt nicht, der abgeschlossene gruene entscheidet' (Test-CiSeenGreen -FetchJobs $full -Runs @($own, $prOkRun, $prLiveRun) -Workflow 'free-gates' -Sha $sha -OwnRunId 99) ''
$pick = SeenRun 'free-gates' 'feat/s1' 'completed' 'success' '2026-01-01T10:00:00Z' 13 'workflow_dispatch' 'free-gates [Auswahl] backup'
Check 'Handstart mit Auswahl: nicht gesehen' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($own, $pick) -Workflow 'free-gates' -Sha $sha -OwnRunId 99)) ''
$feat = SeenRun 'free-gates' 'feat/x' 'completed' 'success' '2026-01-01T10:00:00Z' 14 'workflow_dispatch' 'free-gates'
Check 'Auswahl-Lauf eines Arbeits-Zweigs (free-gates): nicht gesehen' (-not (Test-CiSeenGreen -FetchJobs { param($id) @([pscustomobject]@{ name = 'plan'; conclusion = 'success' }) } -Runs @($own, $feat) -Workflow 'free-gates' -Sha $sha -OwnRunId 99)) ''
$genFeat = SeenRun 'genericity' 'feat/x' 'completed' 'success' '2026-01-01T10:00:00Z' 15 'workflow_dispatch' 'genericity'
Check 'voller genericity-Lauf eines Arbeits-Zweigs: gesehen' (Test-CiSeenGreen -FetchJobs $full -Runs @($genFeat) -Workflow 'genericity' -Sha $sha -OwnRunId 99) ''
$oldMain = SeenRun 'free-gates' 'main' 'completed' 'success' '2026-01-01T11:00:00Z' 16
Check 'frueherer (uebersprungener) main-Lauf zaehlt nie' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($own, $oldMain) -Workflow 'free-gates' -Sha $sha -OwnRunId 99)) ''
$otherSha = SeenRun 'free-gates' 'feat/s1' 'completed' 'success' '2026-01-01T10:00:00Z' 17; $otherSha.head_sha = $other
Check 'gruener Lauf eines anderen Stands: nicht gesehen' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($own, $otherSha) -Workflow 'free-gates' -Sha $sha -OwnRunId 99)) ''
$otherWf = SeenRun 'genericity' 'feat/s1' 'completed' 'success' '2026-01-01T10:00:00Z' 18
Check 'gruener Lauf eines anderen Workflows: nicht gesehen' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($own, $otherWf) -Workflow 'free-gates' -Sha $sha -OwnRunId 99)) ''
$skipped = SeenRun 'free-gates' 'feat/s1' 'completed' 'skipped' '2026-01-01T10:00:00Z' 19
Check 'uebersprungener Lauf ist kein Gruen' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($own, $skipped) -Workflow 'free-gates' -Sha $sha -OwnRunId 99)) ''
Write-Host 'Test-CiSeenGreen -Tree (Merge-Commit auf main mit dem Inhalt des geprueften Paket-Zweigs):'
$tree = 'ccccccc3333333333333333333333333333333333'
$merge = 'ddddddd4444444444444444444444444444444444'
function TreeRun([string]$Sha, [string]$Tree, [string]$Branch, [string]$Conclusion, [string]$Created, [long]$Id, [string]$Event = 'pull_request') {
    $r = SeenRun 'free-gates' $Branch 'completed' $Conclusion $Created $Id $Event 'Paket-Zweig'
    $r.head_sha = $Sha
    $r | Add-Member -NotePropertyName head_commit -NotePropertyValue ([pscustomobject]@{ id = $Sha; tree_id = $Tree })
    if ($Event -eq 'pull_request') { $r.pull_requests = @([pscustomobject]@{ base = [pscustomobject]@{ ref = 'main' } }) }
    return $r
}
$prOk = TreeRun $sha $tree 'feat/s1' 'success' '2026-01-01T10:00:00Z' 30
$ownMerge = TreeRun $merge $tree 'main' '' '2026-01-01T12:00:00Z' 31 'push'; $ownMerge.status = 'in_progress'
Check 'gleicher Baum, anderer Commit (Anfrage gruen): gesehen' (Test-CiSeenGreen -FetchJobs $full -Runs @($ownMerge, $prOk) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31) ''
Check 'ohne -Tree zaehlt nur derselbe Commit' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($ownMerge, $prOk) -Workflow 'free-gates' -Sha $merge -OwnRunId 31)) ''
$prOtherTree = TreeRun $sha 'eeeeeee5555555555555555555555555555555555' 'feat/s1' 'success' '2026-01-01T10:00:00Z' 32
Check 'anderer Baum: nicht gesehen' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($ownMerge, $prOtherTree) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31)) ''
$prRed = TreeRun $sha $tree 'feat/s1' 'failure' '2026-01-01T11:00:00Z' 33
Check 'gleicher Baum: neuerer roter Lauf schlaegt den gruenen' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($ownMerge, $prOk, $prRed) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31)) ''
$mainSameTree = TreeRun 'fffffff6666666666666666666666666666666666' $tree 'main' 'success' '2026-01-01T11:00:00Z' 34 'push'
Check 'gleicher Baum auf main zaehlt nie' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($ownMerge, $mainSameTree) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31)) ''
$noCommit = SeenRun 'free-gates' 'feat/s1' 'completed' 'success' '2026-01-01T10:00:00Z' 35; $noCommit.head_sha = $other
Check 'Lauf ohne head_commit: nur ueber den Commit' (-not (Test-CiSeenGreen -FetchJobs $full -Runs @($ownMerge, $noCommit) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31)) ''
Write-Host 'Uebersprungener Pruef-Teil (Anfrage ohne Treffer im Pfad-Filter) ist kein voller Lauf:'
Check 'uebersprungener Anfrage-Lauf: nicht gesehen' (-not (Test-CiSeenGreen -FetchJobs $gateSkipped -Runs @($ownMerge, $prOk) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31)) ''
Check 'voller Anfrage-Lauf zaehlt weiter' (Test-CiSeenGreen -FetchJobs $full -Runs @($ownMerge, $prOk) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31) ''
Check 'Jobs nicht lesbar: nicht voll' (-not (Test-CiSeenGreen -FetchJobs { param($id) throw 'API weg' } -Runs @($ownMerge, $prOk) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31)) ''
Check 'Marken-Job fehlt in der Liste: nicht voll' (-not (Test-CiSeenGreen -FetchJobs { param($id) @([pscustomobject]@{ name = 'seen'; conclusion = 'success' }) } -Runs @($ownMerge, $prOk) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31)) ''
Check 'ohne Abruf der Jobs: nicht voll' (-not (Test-CiSeenGreen -Runs @($ownMerge, $prOk) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31)) ''
$prLate = TreeRun $sha $tree 'feat/s1' 'success' '2026-01-01T11:00:00Z' 36
$only36 = { param($id) @([pscustomobject]@{ name = 'plan-all'; conclusion = $(if ($id -eq 36) { 'skipped' } else { 'success' }) }) }
Check 'juengerer uebersprungener Lauf verdeckt den vollen nicht' (Test-CiSeenGreen -FetchJobs $only36 -Runs @($ownMerge, $prOk, $prLate) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31) ''
Check 'juengerer uebersprungener Lauf macht aelteres Rot nicht gruen' (-not (Test-CiSeenGreen -FetchJobs $only36 -Runs @($ownMerge, (TreeRun $sha $tree 'feat/s1' 'failure' '2026-01-01T10:00:00Z' 37), $prLate) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31)) ''
$v = Get-CiWaitVerdict -Runs @($prOk) -Workflow 'free-gates' -Sha $sha -FetchJobs $gateSkipped
Check 'Urteil mit -FetchJobs: skipped' ($v.verdict -eq 'skipped' -and $v.run.id -eq 30) $v.verdict
$v = Get-CiWaitVerdict -Runs @($prOk) -Workflow 'free-gates' -Sha $sha
Check 'Urteil ohne -FetchJobs bleibt gruen (Pflicht-Check, Warte-Modus)' ($v.verdict -eq 'green') $v.verdict
$handMain = TreeRun $merge $tree 'main' 'success' '2026-01-01T13:00:00Z' 38 'workflow_dispatch'
$only30 = { param($id) @([pscustomobject]@{ name = 'plan-all'; conclusion = $(if ($id -eq 30) { 'skipped' } else { 'success' }) }) }
$v = Get-CiWaitVerdict -Runs @($prOk, $handMain) -Workflow 'free-gates' -Sha $sha -Tree $tree -FetchJobs $only30
Check 'Handstart auf main mit gleichem Baum zaehlt fuer den Stand' ($v.verdict -eq 'green' -and $v.run.id -eq 38) $v.verdict
Check 'Marken-Jobs je Workflow (Verdrahtung: ci_required_run_test)' ($script:CiGateMarkerJob.Count -eq 2 -and $script:CiGateMarkerJob['free-gates'] -eq 'plan-all' -and $script:CiGateMarkerJob['genericity'] -eq 'job-budget') ''
Write-Host 'Der Job plan entscheidet, ob ein free-gates-Lauf voll war (GitHub leert pull_requests nach dem Einspielen):'
function PlanJobs([hashtable]$Names) { return { param($id) @([pscustomobject]@{ name = 'seen'; conclusion = 'success' }) + @($(if ($Names[[int]$id]) { [pscustomobject]@{ name = $Names[[int]$id]; conclusion = 'success' } })) }.GetNewClosure() }
$merged = TreeRun $sha $tree 'feat/done' 'success' '2026-01-01T10:00:00Z' 40; $merged.pull_requests = @()
$mergedRed = TreeRun $sha $tree 'feat/done' 'failure' '2026-01-01T11:00:00Z' 41; $mergedRed.pull_requests = @()
$mergedLive = TreeRun $sha $tree 'feat/done' '' '2026-01-01T11:00:00Z' 42; $mergedLive.pull_requests = @(); $mergedLive.status = 'in_progress'
function Seen([object[]]$Runs, [scriptblock]$Jobs) { return (Test-CiSeenGreen -FetchJobs $Jobs -Runs (@($ownMerge) + $Runs) -Workflow 'free-gates' -Sha $merge -Tree $tree -OwnRunId 31) }
function Rel([object[]]$Runs, [scriptblock]$Jobs) { return (Get-CiReleaseVerdict $Runs 'free-gates' $merge $tree $Jobs).verdict }
$allFull = PlanJobs @{ 40 = 'plan-all'; 41 = 'plan-all'; 42 = 'plan-all' }
Check 'eingespielte Anfrage, alle Suiten: gesehen' (Seen @($merged) $allFull) ''
Check 'eingespielte Anfrage, alle Suiten: zaehlt fuers Release' ((Rel @($merged) $allFull) -eq 'green') (Rel @($merged) $allFull)
$someOnly = PlanJobs @{ 40 = 'plan' }
Check 'eingespielte Anfrage auf einen Arbeits-Zweig: nicht gesehen' (-not (Seen @($merged) $someOnly)) ''
Check 'eingespielte Anfrage auf einen Arbeits-Zweig: zaehlt nicht fuers Release' ((Rel @($merged) $someOnly) -eq 'skipped') (Rel @($merged) $someOnly)
Check 'neuerer roter voller Lauf schlaegt den gruenen' (-not (Seen @($merged, $mergedRed) $allFull) -and (Rel @($merged, $mergedRed) $allFull) -eq 'red') ''
$redPart = PlanJobs @{ 40 = 'plan-all'; 41 = 'plan' }
Check 'neuerer roter Teil-Lauf verdeckt den vollen gruenen nicht' ((Seen @($merged, $mergedRed) $redPart) -and (Rel @($merged, $mergedRed) $redPart) -eq 'green') ''
$redUnknown = { param($id) if ($id -eq 41) { throw 'API weg' }; @([pscustomobject]@{ name = 'plan-all'; conclusion = 'success' }) }
Check 'neuerer roter Lauf mit unlesbaren Jobs bleibt rot' (-not (Seen @($merged, $mergedRed) $redUnknown) -and (Rel @($merged, $mergedRed) $redUnknown) -eq 'red') ''
Check 'laufender Lauf, plan noch nicht angelegt: laeuft noch' ((Rel @($merged, $mergedLive) (PlanJobs @{ 40 = 'plan-all' })) -eq 'pending') ''
$fromMain = TreeRun $merge $tree 'main' 'success' '2026-01-01T10:00:00Z' 40; $fromMain.pull_requests = @()
Check 'Anfrage von main auf einen Arbeits-Zweig: zaehlt nicht' ((Rel @($fromMain) $someOnly) -eq 'skipped') (Rel @($fromMain) $someOnly)
$handFeat = TreeRun $sha $tree 'feat/s1' 'success' '2026-01-01T10:00:00Z' 40 'workflow_dispatch'
Check 'Handstart auf einem Arbeits-Zweig mit offener Anfrage: zaehlt nicht' (-not (Seen @($handFeat) $someOnly) -and (Rel @($handFeat) $someOnly) -eq 'none') ''
$handWait = TreeRun $sha $tree 'feat/s1' '' '2026-01-01T11:00:00Z' 44 'workflow_dispatch'; $handWait.status = 'queued'
$handStop = TreeRun $sha $tree 'feat/s1' 'cancelled' '2026-01-01T11:00:00Z' 45 'workflow_dispatch'
$noJobsYet = { param($id) if ($id -eq 40) { [pscustomobject]@{ name = 'plan-all'; conclusion = 'success' } } }
Check 'Handstart auf einem Arbeits-Zweig, wartend oder vor dem Start abgebrochen: haelt nichts auf' ((Rel @($merged, $handWait) $noJobsYet) -eq 'green' -and (Rel @($merged, $handStop) $noJobsYet) -eq 'green' -and (Seen @($merged, $handStop) $noJobsYet)) ''
$handMainStop = TreeRun $merge $tree 'main' 'failure' '2026-01-01T13:00:00Z' 46 'workflow_dispatch'
Check 'roter Handstart auf main ohne Jobs bleibt rot' ((Rel @($merged, $handMainStop) $noJobsYet) -eq 'red') ''
$vBranch = TreeRun $sha $tree 'v1-umbau' 'success' '2026-01-01T10:00:00Z' 40 'push'
Check 'Arbeits-Zweig mit Namen wie ein Tag: zaehlt nicht' (-not (Seen @($vBranch) $someOnly) -and (Rel @($vBranch) $someOnly) -eq 'skipped') ''
$mainFull = TreeRun $merge $tree 'main' 'success' '2026-01-01T12:30:00Z' 40 'push'
Check 'voller gruener Push-Lauf auf main: zaehlt fuers Release, nie fuer seen' ((Rel @($mainFull) $allFull) -eq 'green' -and -not (Seen @($mainFull) $allFull)) (Rel @($mainFull) $allFull)
$fillers = { param($id) @([pscustomobject]@{ name = 'stack-seed'; conclusion = 'success' }, [pscustomobject]@{ name = 'plan'; conclusion = 'skipped' }, [pscustomobject]@{ name = 'linux-setup'; conclusion = 'success' }, [pscustomobject]@{ name = 'job-budget'; conclusion = 'skipped' }) }
Check 'uebersprungener Push-Lauf auf main (nur Speicher-Fueller liefen): zaehlt nicht' ((Rel @($mainFull) $fillers) -eq 'skipped') (Rel @($mainFull) $fillers)
$mainRed = TreeRun $merge $tree 'main' 'failure' '2026-01-01T12:30:00Z' 43 'push'
$redFiller = { param($id) if ($id -eq 43) { [pscustomobject]@{ name = 'stack-seed'; conclusion = 'failure' }; [pscustomobject]@{ name = 'plan'; conclusion = 'skipped' } } else { [pscustomobject]@{ name = 'plan-all'; conclusion = 'success' } } }
Check 'roter main-Lauf mit uebersprungenem plan bleibt rot' ((Rel @($merged, $mainRed) $redFiller) -eq 'red') (Rel @($merged, $mainRed) $redFiller)
$seenScript = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\ci_seen_green.ps1'))
Check 'ci_seen_green.ps1 fragt auch nach dem Baum (-Tree, Laeufe des Workflows)' ($seenScript.Contains('-Tree') -and $seenScript.Contains('-Workflow "$Workflow.yml"')) ''
Check 'ci_seen_green.ps1 reicht die Jobs der Laeufe herein' ($seenScript.Contains('-FetchJobs') -and $seenScript.Contains('Get-WorkflowRunJobs')) ''
Check 'ci_seen_green.ps1: jeder Fehler schreibt green=false (voller Lauf)' ($seenScript.Contains('catch') -and $seenScript.Contains("'green=false'")) ''

if ($fails -eq 0) { Write-Host 'PASS ci_wait_test' -ForegroundColor Green } else { Write-Host "ci_wait_test: $fails Fehler" -ForegroundColor Red }
exit $fails
