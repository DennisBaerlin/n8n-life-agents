#Requires -Version 7.6
# release_overview_test.ps1 -- Job overview von version.yml (scripts/lib/release_overview.ps1): Eingabe-Pruefung, Stand, Pflicht-Laeufe
# (gruen, rot, fehlend auch auf reinem Text-Stand, gleicher Baum, Pruef-Teil uebersprungen, Push-Lauf auf main nur, wenn er alles fuhr),
# die Zusammenfassung und die Angabe zu den bezahlten Tests (auch das echte Skript in einem Wegwerf-Repo). Dazu die Verdrahtung von
# version.yml (jeder Job nur auf main, Eingabe nur ueber env, Umgebung release). Erfundene Laeufe, kein Netz, kein Docker.
# Usage: .\scripts\dev\release_overview_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\release_overview.ps1')
. (Join-Path $PSScriptRoot '..\lib\ci_workflow.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')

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
$full = { param($id) @([pscustomobject]@{ name = 'plan-all'; conclusion = 'success' }, [pscustomobject]@{ name = 'job-budget'; conclusion = 'success' }) }
$skip = { param($id) @([pscustomobject]@{ name = 'plan-all'; conclusion = 'skipped' }, [pscustomobject]@{ name = 'job-budget'; conclusion = 'skipped' }) }
# ci auf dem Merge-Commit (Push auf main), free-gates und genericity an der Anfrage nach main mit demselben Baum.
$green = @((Run2 'ci' 1 $sha 'main' 'push'), (Run2 'free-gates' 2 $prSha 'feat/s1' 'pull_request'), (Run2 'genericity' 3 $prSha 'feat/s1' 'pull_request'))
$r = Get-ReleaseRunRows $green $sha 'baum1' $full
Assert 'alle gruen (gleicher Baum zaehlt): frei' ($r.Problems.Count -eq 0 -and @($r.Rows | Where-Object { $_.Verdict -eq 'green' }).Count -eq 3)
$r = Get-ReleaseRunRows $green $sha 'baum2' $full
Assert 'anderer Baum: free-gates und genericity fehlen' ((($r.Problems -join ';') -match 'Prüfung free-gates: noch nicht gestartet \(startet Claude\)(;|$)') -and (($r.Problems -join ';') -match 'Prüfung genericity: noch nicht gestartet \(startet Claude\)(;|$)'))
$red = @((Run2 'ci' 1 $sha 'main' 'push' 'failure')) + $green[1..2]
$r = Get-ReleaseRunRows $red $sha 'baum1' $full
Assert 'ci rot: nicht frei' (($r.Problems -join ';') -eq 'Prüfung ci: rot')
$r = Get-ReleaseRunRows @($green[1..2]) $sha 'baum1' $full
Assert 'ci fehlt: nicht frei' (($r.Problems -join ';') -eq 'Prüfung ci: noch nicht gestartet (startet Claude)')
Assert 'fehlender voller Lauf ist rot, auch auf reinem Text-Stand (feste Liste, kein Pfad-Filter)' ((@($r.Rows.Workflow) -join ',') -eq 'ci,free-gates,genericity' -and (@($r.Rows | Where-Object { $_.Workflow -eq 'ci' })[0].Verdict -eq 'none') -and $r.Problems.Count -eq 1)
$r = Get-ReleaseRunRows $green $sha 'baum1' $skip
Assert 'Pruef-Teil uebersprungen: kein voller Lauf' ((($r.Problems -join ';') -match 'Prüfung free-gates: nur Teil-Lauf, zählt nicht') -and (($r.Problems -join ';') -match 'Prüfung genericity: nur Teil-Lauf, zählt nicht'))
$mainPush = @((Run2 'ci' 1 $sha 'main' 'push'), (Run2 'free-gates' 2 $sha 'main' 'push'), (Run2 'genericity' 3 $sha 'main' 'push'))
$r = Get-ReleaseRunRows $mainPush $sha 'baum1' $full
Assert 'voller gruener Push-Lauf auf main zaehlt' ($r.Problems.Count -eq 0) ($r.Problems -join ';')
$r = Get-ReleaseRunRows $mainPush $sha 'baum1' $skip
Assert 'Push-Lauf auf main, der schon Gesehenes uebersprang, zaehlt nicht' ($r.Problems.Count -eq 2 -and ($r.Problems -join ';') -match 'free-gates: nur Teil-Lauf') ($r.Problems -join ';')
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
Assert 'Prüfungen nicht doppelt: Liste zählt sie, Tabelle nennt sie' ($md.Contains('- Prüfungen: 2 noch nicht gestartet (startet Claude); Einzelheiten in der Tabelle unten.') -and -not $md.Contains('- Prüfung free-gates') -and $md.Contains('| Frische Installation (genericity) | noch nicht gestartet (startet Claude) | noch keiner | - |') -and $md.Contains('- Der Beschreibungstext fehlt (erfunden).'))

Write-Host '(5) Bezahlte Tests'
# Die Namen im Treffer des Owner-Fenster-Hooks sind die Quelle: Eine neue bezahlte Suite macht diesen Fall rot, statt still zu fehlen.
$hook = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.claude\hooks\enforce_owner_window.ps1'))
$hookLine = @($hook -split "`n" | Where-Object { $_ -match '\$isReset -or \$isRealConv' })[0]
$hookNames = @([regex]::Match("$hookLine", "Get-ScriptRx '([^']+)'").Groups[1].Value -split '\|') + 'conversation_test'
# Eine Suite ohne Skript darf der Hook weiter sperren (in anderen Arbeitsordnern liegt es noch) oder schon vergessen haben.
$live = @($script:PaidSuites.Keys | Where-Object { $_ -notin $script:PaidSuitesRetired } | Sort-Object)
Assert 'Suiten-Liste gleich dem Treffer des Owner-Fenster-Hooks' ((@($hookNames | Where-Object { $_ -notin $script:PaidSuitesRetired } | Sort-Object) -join ',') -eq ($live -join ',')) "Hook: $($hookNames -join ',')"
Assert 'als weggefallen gilt nur eine Suite ohne Skript' (-not @($script:PaidSuitesRetired | Where-Object { Test-Path -LiteralPath (Join-Path $PSScriptRoot "..\$_.ps1") }).Count)

function LogLine([string]$Time, [string]$Label) { '{"t":"' + $Time + '","label":"' + $Label + '","requests":3,"cost_usd":0.1234}' }
$lines = @(
    (LogLine '2026-01-02T08:00:00.1234567Z' 'n8n_test alt_cases'),
    (LogLine '2026-01-05T09:30:00Z' 'n8n_test neu_cases'),
    (LogLine '2026-01-03T09:00:00Z' 'n8n_test mitte_cases'),
    (LogLine '2026-01-04T10:00:00Z' 'orch_test (abgebrochen)'),
    (LogLine '2026-01-06T11:00:00Z' 'judge_eval -Calibrate'),
    (LogLine '2026-01-07T12:00:00Z' 'conversation_test-mock'),
    (LogLine '2026-01-08T13:00:00Z' 'fremdes_werkzeug'),
    'kaputte Zeile {',
    '')
# Feste Zone, damit die Ortszeit nicht vom Rechner des Laufs abhaengt.
$zone = [TimeZoneInfo]::CreateCustomTimeZone('test', [TimeSpan]::FromHours(1), 'test', 'test')
$rec = New-PaidRunRecord $lines ([datetime]::new(2026, 1, 10, 6, 0, 0, [DateTimeKind]::Utc)) $zone
Assert 'je Suite der jüngste Eintrag, unabhängig von der Reihenfolge' ($rec.runs['n8n_test'].at -eq '05.01.2026' -and $rec.runs['n8n_test'].note -eq 'neu_cases' -and -not $rec.runs['n8n_test'].aborted)
Assert 'abgebrochener Lauf ist vermerkt' ($rec.runs['orch_test'].aborted -and $rec.runs['orch_test'].note -eq '')
Assert 'Eichlauf des Bewerters heißt so' ($rec.runs['judge_eval'].note -eq 'nur der Bewerter selbst geprüft')
Assert 'Lauf gegen die Attrappe, fremder Name und kaputte Zeile zählen nicht' ((@($rec.runs.Keys) -join ',') -eq 'n8n_test,orch_test,judge_eval')
$night = New-PaidRunRecord @((LogLine '2026-01-04T23:30:00Z' 'e2e_test')) ([datetime]::new(2026, 1, 9, 23, 30, 0, [DateTimeKind]::Utc)) $zone
Assert 'nur Datum: der Tag in der Zone des Rechners' ($rec.recorded -eq '10.01.2026' -and $night.recorded -eq '10.01.2026' -and $night.runs['e2e_test'].at -eq '05.01.2026')
Assert 'keine Kosten und keine Uhrzeit im Datensatz' (-not ((ConvertTo-Json $rec -Depth 5) -match 'cost|requests|0\.1234|\d:\d\d'))

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) "relov-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$u8 = [System.Text.UTF8Encoding]::new($false)
try {
    New-Item -ItemType Directory -Force $tmp | Out-Null
    $file = Join-Path $tmp 'v1.0.0.paid.json'
    $missing = Format-PaidRunSection (Read-PaidRunRecord $file) 'v1.0.0'
    Assert 'Datei fehlt: erster Satz sagt, dass die Angabe fehlt' ($missing.StartsWith('**Bezahlte Tests:** Diesmal fehlt die Angabe'))
    Assert 'Datei fehlt: sagt, was das für die Freigabe heißt und was man tun kann; kein Befehl, keine Tabelle' ($missing.Contains('An der Freigabe ändert das nichts') -and $missing.Contains('bitte Claude') -and $missing -notmatch 'RecordPaidRuns|\.json|\| Test \|')
    [System.IO.File]::WriteAllText($file, '{"recorded":', $u8)
    Assert 'kaputte Datei: nicht lesbar' ((Read-PaidRunRecord $file).State -eq 'unreadable' -and (Format-PaidRunSection (Read-PaidRunRecord $file) 'v1.0.0').Contains('die Angabe nicht lesbar'))
    [System.IO.File]::WriteAllText($file, '{"runs":{}}', $u8)
    Assert 'Datei ohne Stand: nicht lesbar' ((Read-PaidRunRecord $file).State -eq 'unreadable')
    foreach ($withTime in @('{"recorded":"10.01.2026 07:00","runs":{}}', '{"recorded":"10.01.2026","runs":{},"extra":"22:15"}')) {
        [System.IO.File]::WriteAllText($file, $withTime, $u8)
        Assert "Datei mit Uhrzeit wird nicht angezeigt: $withTime" ((Read-PaidRunRecord $file).State -eq 'unreadable')
    }
    [System.IO.File]::WriteAllText($file, (ConvertTo-Json $rec -Depth 5), $u8)
    $read = Read-PaidRunRecord $file
    $sec = Format-PaidRunSection $read 'v1.0.0'
    Assert 'Zeile je bezahlter Suite' ($read.State -eq 'ok' -and @($sec -split "`n" | Where-Object { $_ -match '^\| .+ \((' + ($script:PaidSuites.Keys -join '|') + ')\) \|' }).Count -eq $script:PaidSuites.Count)
    Assert 'Lauf mit Datum; eine Fall-Datei heißt: nur dieser Teil' ($sec -match '\(n8n_test\) \| 05\.01\.2026, nur Teil: neu \|')
    Assert 'erster Satz: was die Tabelle zeigt und was nicht; hält die Freigabe nicht auf' (($sec -split "`n")[0] -eq '**Bezahlte Tests:** Die Tabelle zeigt, wann jeder Test mit echter KI zuletzt lief, nicht, ob er bestanden hat. Sie hält die Freigabe nicht auf.')
    Assert 'abgebrochen steht dabei' ($sec -match '\(orch_test\) \| 04\.01\.2026, abgebrochen \|')
    Assert 'ohne Eintrag: nicht gelaufen' ($sec -match '\(conversation_test\) \| nicht gelaufen \(keine Aufzeichnung\) \|')
    # Alte Listen tragen noch Zeilen weggefallener Suiten: orch_test bleibt lesbar, monitor_probe schrieb nur beim Abbruch und zaehlt nicht.
    $probeRec = New-PaidRunRecord @((LogLine '2026-01-09T08:00:00Z' 'monitor_probe (abgebrochen)')) ([datetime]::UtcNow) $zone
    [System.IO.File]::WriteAllText($file, (ConvertTo-Json $probeRec -Depth 5), $u8)
    $probeSec = Format-PaidRunSection (Read-PaidRunRecord $file) 'v1.0.0'
    Assert 'nicht festgehaltene Probe sagt das' ($probeSec -match '\(llm_pause_probe\) \| wird nicht aufgezeichnet \|')
    Assert 'weggefallene Suite ohne Eintrag hat keine Zeile' ($probeSec -notmatch 'orch_test|monitor_probe' -and $probeSec -match '\(e2e_test\) \| nicht gelaufen')
    $oldBeleg = Format-PaidRunSection (Read-PaidRunRecord (Join-Path $PSScriptRoot '..\..\docs\releases\v0.64.0.paid.json')) 'v0.64.0'
    Assert 'echter alter Beleg mit orch_test bleibt lesbar' ($oldBeleg -match '\(orch_test\) \| \d\d\.\d\d\.\d{4}')
    Assert 'sagt: Teil-Läufe zählen, und ohne Aufzeichnung kann ein Test gelaufen sein' ($sec.Contains('nur einzelne Fälle') -and $sec.Contains('Auch ohne Aufzeichnung kann ein Test gelaufen sein'))
    $part = New-PaidRunRecord @((LogLine '2026-01-09T08:00:00Z' 'n8n_test finance_cases_handover')) ([datetime]::UtcNow) $zone
    [System.IO.File]::WriteAllText($file, (ConvertTo-Json $part -Depth 5), $u8)
    Assert 'Fall-Datei mit Zusatz wird als Teil gezeigt' ((Format-PaidRunSection (Read-PaidRunRecord $file) 'v1.0.0') -match '\(n8n_test\) \| 09\.01\.2026, nur Teil: finance handover \|')
    Assert 'sagt: Angabe vom Rechner, kein Nachweis von GitHub, mit Stand' ($sec.Contains('Angabe vom Rechner, kein Nachweis von GitHub') -and $sec.Contains('Stand dieser Liste: 10.01.2026') -and $sec.Contains('| Test | Letzter Lauf (Datum) |') -and $sec -cnotmatch 'UTC|\d:\d\d')
    Assert 'verspricht nur das Ende eines Laufs und nennt die Lücken' ($sec.Contains('endete oder abbrach') -and $sec.Contains('abgebrochenen Läufe') -and $sec.Contains('gelöschten Arbeitsordnern'))
    # Die Liste eines entfernten Arbeitsordners ist weg: Die vorhandene Datei haelt seinen Lauf.
    $newer = New-PaidRunRecord @((LogLine '2026-01-08T08:00:00Z' 'n8n_test'), (LogLine '2026-01-01T08:00:00Z' 'orch_test')) ([datetime]::new(2026, 1, 12, 8, 0, 0, [DateTimeKind]::Utc)) $zone
    $merged = Merge-PaidRunRecord $newer $read.Record
    Assert 'vorhandene Datei: je Suite bleibt der spätere Tag, Stand ist neu' ($merged.recorded -eq '12.01.2026' -and $merged.runs['n8n_test'].at -eq '08.01.2026' -and $merged.runs['orch_test'].at -eq '04.01.2026' -and $merged.runs['orch_test'].aborted -and $merged.runs['judge_eval'].at -eq '06.01.2026')
    $full = @{ runs = @{ e2e_test = @{ at = '04.01.2026'; note = ''; aborted = $false; extra = 'alt' } } }
    $sameDay = New-PaidRunRecord @((LogLine '2026-01-04T08:00:00Z' 'e2e_test (abgebrochen)')) ([datetime]::UtcNow) $zone
    $tie = Merge-PaidRunRecord $sameDay $full
    Assert 'gleicher Tag: der vollständige Lauf bleibt, fremde Felder nicht' (-not $tie.runs['e2e_test'].aborted -and (@($tie.runs['e2e_test'].Keys) -join ',') -eq 'at,note,aborted')
    [System.IO.File]::WriteAllText($file, '{"recorded":"31.11.2026","runs":{}}', $u8)
    Assert 'unmögliches Datum: nicht lesbar' ((Read-PaidRunRecord $file).State -eq 'unreadable')
    $md = Format-ReleaseOverview 'v1.0.0' $sha $ok.Rows $ok.Problems $missing
    Assert 'fehlende Angabe sperrt die Freigabe nicht' (($md -split "`n")[0].Contains('kann freigegeben werden'))

    # Echtes Skript in einem Wegwerf-Repo mit Haupt- und Arbeitsordner, je mit eigener Liste.
    Clear-GitEnvironment
    $pair = New-ScriptCheckoutPair (Join-Path $tmp 'repo') @('scripts/release_overview.ps1')
    $wtScript = Join-Path $pair.Worktree 'scripts\release_overview.ps1'
    $out = & pwsh -NoProfile -File $wtScript -Version v1.0.0 -RecordPaidRuns 2>&1
    $target = Join-Path $pair.Worktree 'docs\releases\v1.0.0.paid.json'
    Assert 'ohne jede Liste: Abbruch, keine Datei' ($LASTEXITCODE -eq 1 -and -not (Test-Path -LiteralPath $target)) "$out"
    foreach ($d in @(@($pair.Main, (LogLine '2026-01-02T08:00:00Z' 'e2e_test')), @($pair.Worktree, (LogLine '2026-01-03T08:00:00Z' 'multiturn_test')))) {
        New-Item -ItemType Directory -Force (Join-Path $d[0] '.local') | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $d[0] '.local\llm_cost_log.jsonl'), $d[1] + "`n", $u8)
    }
    $out = & pwsh -NoProfile -File $wtScript -Version v1.0.0 -RecordPaidRuns 2>&1
    $got = Read-PaidRunRecord $target
    Assert 'Aufzeichnen liest die Listen aller Arbeitsordner' ($LASTEXITCODE -eq 0 -and $got.State -eq 'ok' -and (@($got.Record.runs.Keys) -join ',') -eq 'e2e_test,multiturn_test') "$out"
    Remove-Item -LiteralPath (Join-Path $pair.Worktree '.local\llm_cost_log.jsonl')
    $out = & pwsh -NoProfile -File $wtScript -Version v1.0.0 -RecordPaidRuns 2>&1
    $again = Read-PaidRunRecord $target
    Assert 'erneut aufzeichnen streicht keinen Lauf aus einer entfernten Liste' ($LASTEXITCODE -eq 0 -and (@($again.Record.runs.Keys) -join ',') -eq 'e2e_test,multiturn_test') "$out"
    $good = [System.IO.File]::ReadAllText($target, $u8)
    [System.IO.File]::WriteAllText($target, "<<<<<<< kaputt`n", $u8)
    $out = & pwsh -NoProfile -File $wtScript -Version v1.0.0 -RecordPaidRuns 2>&1
    Assert 'nicht lesbare Datei wird nicht überschrieben' ($LASTEXITCODE -eq 1 -and "$out" -match 'nicht lesbar' -and [System.IO.File]::ReadAllText($target, $u8) -match 'kaputt') "$out"
    [System.IO.File]::WriteAllText($target, $good, $u8)
    Invoke-SandboxGit @('tag', 'v0.9.0') $pair.Main
    $out = & pwsh -NoProfile -File $wtScript -Version v0.9.0 -RecordPaidRuns 2>&1
    Assert 'schon veröffentlichte Version: auch von Hand nichts geschrieben' ($LASTEXITCODE -eq 1 -and "$out" -match 'gibt es schon' -and -not (Test-Path -LiteralPath (Join-Path $pair.Worktree 'docs' 'releases' 'v0.9.0.paid.json'))) "$out"
    # Unbekannte Eingabe "Vorab": der Job fragt dann weder git noch GitHub ab, schreibt aber die Zusammenfassung.
    $summary = Join-Path $tmp 'summary.md'
    $out = & pwsh -NoProfile -File $wtScript -Version v1.0.0 -Prerelease ja -Sha $sha -Summary $summary 2>&1
    $page = [System.IO.File]::ReadAllText($summary, $u8)
    Assert 'die Anfrage zur Version trägt die Zeile je Suite (echtes Skript)' ($page -match '\(e2e_test\) \| 0[123]\.01\.2026 \|' -and $page -match '\(judge_eval\) \| nicht gelaufen' -and "$out" -notmatch '::warning::')
    $out = & pwsh -NoProfile -File $wtScript -Version v2.0.0 -Prerelease ja -Sha $sha 2>&1
    Assert 'ohne Datei warnt der Lauf und nennt Claude den Befehl' ("$out" -match '::warning::.*-Version v2\.0\.0 -RecordPaidRuns')
    # Der Pruef-Weg liest die Datei; wuerde er beim Pruefen des Versions-Texts neu aufzeichnen, ueberschriebe er sie.
    $entry = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\release_overview.ps1'), $u8)
    Assert 'Pruef-Weg prueft den Versions-Text ohne Aufzeichnen' ($entry -match "release_notes_check\.ps1'\) -File \`$notes -NoRecord")
} finally {
    Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
}

Write-Host '(6) Verdrahtung version.yml'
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
