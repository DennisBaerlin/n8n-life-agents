#Requires -Version 7.6
# approval_request_test.ps1 -- Test von scripts/dev/approval_request.ps1 ohne Netz und ohne App-Schluessel: -Rest ersetzt den Abruf (feste
# GitHub-Antworten je "METHODE pfad", der Reihe nach; jeder Abruf landet in einer Liste), -TokenScript liefert ein erfundenes Token.
# Prueft die vier Faelle (Freigabe liegt fuer den Kopf vor / schon angefordert / Checks nicht gruen / sonst genau eine Anforderung), die
# Raender (Anfrage, Fehler, Aufruf, Rolle: nur die angemeldete Leitung) und dass nie etwas anderes geschrieben wird als die eine Anforderung.
# Die Leitung ist im Temp-Ordner (-MainRoot) angemeldet, wie in pr_merge_test.ps1.
# Usage: .\scripts\dev\approval_request_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = [System.Text.UTF8Encoding]::new($false)
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$script = Join-Path $PSScriptRoot 'approval_request.ps1'
$shell = (Get-Process -Id $PID).Path
. (Join-Path $PSScriptRoot '..\lib\github_app.ps1')
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')
$failed = 0
function Check([string]$Name, [bool]$Ok, $Got = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $(if ($Got -is [string]) { $Got } else { "(Exit $($Got.Code)) $($Got.Out)" })" -ForegroundColor Red; $script:failed++ }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('apprq_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $tmp
$fake = 'test-fake-app-token-0000'
$tokenScript = Join-Path $tmp 'token.ps1'
[System.IO.File]::WriteAllText($tokenScript, "'$fake'", $Utf8)
$scen = Join-Path $tmp 'szenario.json'
$calls = Join-Path $tmp 'calls.jsonl'
$counts = Join-Path $tmp 'counts.json'
$slug = Get-GitHubRepoSlug $repo
$owner = $slug.Split('/')[0]
$lead = 'local_11111111-2222-3333-4444-555555555555'
$other = 'local_99999999-8888-7777-6666-555555555555'
$null = Register-SprintLead -MainRoot $tmp -Id $lead -Sprint 's99'
$H = '1234567890abcdef1234567890abcdef12345678'
$H2 = 'fedcba0987654321fedcba0987654321fedcba09'
$gate = @((Get-Content -LiteralPath (Join-Path $repo 'config\process.json') -Raw | ConvertFrom-Json).github_gate)
if ($gate.Count -lt 5) { throw "Der Test braucht mindestens 5 Pflicht-Checks in github_gate (hat $($gate.Count)); die Faelle 18 und 19 greifen auf die ersten fuenf zu." }

function Pr([hashtable]$Over = @{}) {
    $p = [ordered]@{ number = 7; state = 'open'; draft = $false; base = @{ ref = 'main' }; head = @{ sha = $H }; requested_reviewers = @() }
    foreach ($k in $Over.Keys) { $p[$k] = $Over[$k] }
    return $p
}
function New-Review([string]$State, [string]$Login = $owner, [string]$Commit = $H) { return @{ state = $State; user = @{ login = $Login }; commit_id = $Commit } }
function New-Run([string]$Name, [string]$Conclusion, [long]$Id = 1, [string]$Status = 'completed') {
    return @{ id = $Id; name = $Name; status = $Status; conclusion = $(if ($Conclusion) { $Conclusion } else { $null }) }
}
function New-Runs([hashtable]$Override = @{}, [object[]]$Extra = @()) {
    $runs = @(foreach ($n in $gate) { if ($Override.ContainsKey($n)) { if ($null -ne $Override[$n]) { $Override[$n] } } else { New-Run $n 'success' } })
    return @{ total_count = @($runs + $Extra).Count; check_runs = @($runs + $Extra) }
}

# Szenario: Schluessel "METHODE pfad" -> Liste von Antworten, der Reihe nach (die letzte gilt weiter). @{ __status = 422 } wirft wie GitHub,
# @{ __status = 0 } wie ein Netzfehler, @{ __list = @(...) } ist eine JSON-Liste.
function Invoke-Ar([hashtable]$Scenario, [string[]]$ScriptArgs = @('-Pr', '7', '-Head', $H), [string]$Main = $tmp, [string]$Session = $lead) {
    foreach ($f in $calls, $counts) { Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue }
    [System.IO.File]::WriteAllText($scen, ($Scenario | ConvertTo-Json -Depth 10), $Utf8)
    $rest = @'
param($Method, $Uri, $Token, $Body)
Add-Content -LiteralPath '__CALLS__' -Value (@{ m = $Method; u = $Uri; t = $Token; b = $Body } | ConvertTo-Json -Compress)
$sc = [System.IO.File]::ReadAllText('__SCEN__') | ConvertFrom-Json -AsHashtable
$key = "$Method " + (($Uri -replace '^https://api\.github\.com/repos/[^/]+/[^/]+/', '') -replace '\?.*$', '')
if (-not $sc.ContainsKey($key)) { throw "Attrappe kennt $key nicht" }
$cnt = if (Test-Path -LiteralPath '__COUNTS__') { [System.IO.File]::ReadAllText('__COUNTS__') | ConvertFrom-Json -AsHashtable } else { @{} }
$n = [int]$cnt[$key]; $cnt[$key] = $n + 1
[System.IO.File]::WriteAllText('__COUNTS__', ($cnt | ConvertTo-Json))
$list = @($sc[$key])
$resp = $list[[Math]::Min($n, $list.Count - 1)]
if ($resp -is [hashtable] -and $resp.ContainsKey('__status')) {
    if ([int]$resp.__status -eq 0) { throw 'Netz weg' }
    throw [Microsoft.PowerShell.Commands.HttpResponseException]::new("HTTP $($resp.__status)", [System.Net.Http.HttpResponseMessage]::new([int]$resp.__status))
}
if ($resp -is [hashtable] -and $resp.ContainsKey('__list')) { return , @($resp.__list) }
return $resp
'@
    $rest = $rest.Replace('__CALLS__', $calls).Replace('__SCEN__', $scen).Replace('__COUNTS__', $counts)
    $cmd = "& '$script' $($ScriptArgs -join ' ') -MainRoot '$Main' -SessionId '$Session' -TokenScript '$tokenScript' -Rest ([scriptblock]::Create(@'`n$rest`n'@)) *>&1; exit `$LASTEXITCODE"
    $out = @(& $shell -NoProfile -NonInteractive -Command $cmd) -join "`n"
    $log = @(if (Test-Path -LiteralPath $calls) { Get-Content -LiteralPath $calls | ForEach-Object { $_ | ConvertFrom-Json } })
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out; First = (@($out -split "`n" | Where-Object { $_.Trim() })[0]); Calls = $log }
}
function Count-Calls($R, [string]$Method, [string]$Like) { return @($R.Calls | Where-Object { $_.m -eq $Method -and $_.u -like $Like }).Count }
function Posts($R) { return @($R.Calls | Where-Object { $_.m -ne 'GET' }) }

# Grundszenario: offene Anfrage, keine Freigabe, niemand angefordert, alle Pflicht-Checks gruen -> es wird angefordert.
$ok = @{
    'GET pulls/7'                    = @(Pr)
    'GET pulls/7/reviews'            = @(@{ __list = @() })
    "GET compare/main...$H"          = @(@{ ahead_by = 3; behind_by = 0 })
    "GET commits/$H/check-runs"      = @(New-Runs)
    'POST pulls/7/requested_reviewers' = @(@{ number = 7; requested_reviewers = @(@{ login = $owner }) })
    'GET issues/7/events'            = @(@{ __list = @() })
}
function Scen([hashtable]$Over) { $s = @{}; foreach ($k in $ok.Keys) { $s[$k] = $ok[$k] }; foreach ($k in $Over.Keys) { $s[$k] = $Over[$k] }; return $s }

try {
    Write-Host 'Aufruf und Testbetrieb:'
    $r = Invoke-Ar $ok -Main $repo
    Check '01_testschalter_ausserhalb_temp_exit2_ohne_abruf' ($r.Code -eq 2 -and -not $r.Calls.Count -and $r.Out -match 'abgelehnt') $r
    # Wie pr_merge.ps1: nur die angemeldete Leitung fordert an; jede andere Session (und eine ohne Kennung) endet vor dem ersten Abruf.
    $r = Invoke-Ar $ok -Session $other
    Check '01b_nicht_leitung_exit2_ohne_abruf' ($r.Code -eq 2 -and -not $r.Calls.Count -and $r.Out -match 'nicht als Sprint-Leitung') $r
    $r = Invoke-Ar $ok -Session ''
    Check '01c_ohne_kennung_exit2_ohne_abruf' ($r.Code -eq 2 -and -not $r.Calls.Count -and $r.Out -match 'nicht als Sprint-Leitung') $r
    $r = Invoke-Ar $ok -ScriptArgs @('-Pr', '7', '-Head', 'abc123')
    Check '02_head_kein_voller_hash_exit2' ($r.Code -eq 2 -and -not $r.Calls.Count) $r
    $r = Invoke-Ar $ok -ScriptArgs @('-Head', $H)
    Check '03_ohne_pr_exit2' ($r.Code -eq 2 -and -not $r.Calls.Count) $r

    Write-Host 'Anfrage:'
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ state = 'closed' }) })
    Check '04_geschlossen_nichts_angefordert' ($r.Code -eq 1 -and $r.First -match 'nicht offen' -and -not (Posts $r).Count) $r
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ draft = $true }) })
    Check '04b_entwurf_nichts_angefordert' ($r.Code -eq 1 -and $r.First -match 'Entwurf' -and -not (Posts $r).Count) $r
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ base = @{ ref = 'rel/s99' } }) })
    Check '05_base_nicht_main_nichts_angefordert' ($r.Code -eq 1 -and $r.First -match 'rel/s99' -and -not (Posts $r).Count) $r
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ head = @{ sha = $H2 } }) })
    Check '06_kopf_bewegt_nichts_angefordert' ($r.Code -eq 1 -and $r.Out -match $H2.Substring(0, 12) -and -not (Posts $r).Count) $r

    Write-Host 'Fall 1: Freigabe fuer den aktuellen Kopf liegt vor -> nichts:'
    $r = Invoke-Ar (Scen @{ 'GET pulls/7/reviews' = @(@{ __list = @(New-Review 'APPROVED') }) })
    Check '07_freigabe_am_kopf_nichts_getan' ($r.Code -eq 0 -and $r.First -match 'liegt.*schon vor' -and -not (Posts $r).Count -and -not (Count-Calls $r 'GET' '*/check-runs*')) $r
    $r = Invoke-Ar (Scen @{ 'GET pulls/7/reviews' = @(@{ __list = @((New-Review 'CHANGES_REQUESTED'), (New-Review 'APPROVED' $owner.ToUpperInvariant()), (New-Review 'COMMENTED')) }) })
    Check '08_kommentar_nach_freigabe_zaehlt_nicht' ($r.Code -eq 0 -and $r.First -match 'liegt.*schon vor' -and -not (Posts $r).Count) $r
    # Die Luecke von #54: Der Push verwarf die Freigabe, GitHub zeigt sie als DISMISSED (am alten Kopf); sie darf nicht als Freigabe gelten.
    $cases = [ordered]@{
        '09_stand_von_54_verworfene_freigabe_am_alten_kopf_eine_anforderung' = @((New-Review 'DISMISSED' $owner $H2))
        '10_verworfene_am_selben_kopf_zaehlt_nicht' = @((New-Review 'DISMISSED'))
        '11_freigabe_am_alten_kopf_zaehlt_nicht'    = @((New-Review 'APPROVED' $owner $H2))
        '12_freigabe_von_jemand_anderem'            = @((New-Review 'APPROVED' 'jemand-anders'))
        '13_aenderungswunsch_am_alten_kopf_nach_freigabe' = @((New-Review 'APPROVED'), (New-Review 'CHANGES_REQUESTED' $owner $H2))
        '14_nur_kommentar'                          = @((New-Review 'COMMENTED'))
    }
    foreach ($k in $cases.Keys) {
        $r = Invoke-Ar (Scen @{ 'GET pulls/7/reviews' = @(@{ __list = $cases[$k] }) })
        Check $k ($r.Code -eq 0 -and (Posts $r).Count -eq 1 -and (Posts $r)[0].u -like '*/pulls/7/requested_reviewers') $r
    }

    # Ein Aenderungswunsch an genau diesem Kopf ist keine offene Bitte um ein Ja: ohne neuen Stand keine zweite Meldung.
    $r = Invoke-Ar (Scen @{ 'GET pulls/7/reviews' = @(@{ __list = @((New-Review 'APPROVED'), (New-Review 'CHANGES_REQUESTED')) }) })
    Check '13b_aenderungswunsch_am_kopf_keine_zweite_meldung' ($r.Code -eq 1 -and $r.First -match 'Änderungen verlangt' -and -not (Posts $r).Count) $r

    Write-Host 'Fall 2: schon angefordert und offen -> nichts, "angefordert seit":'
    $ev = @{ __list = @(
            @{ event = 'review_requested'; created_at = '2026-12-18T10:00:00Z'; requested_reviewer = @{ login = $owner } },
            @{ event = 'review_requested'; created_at = '2026-12-18T15:40:00Z'; requested_reviewer = @{ login = $owner } },
            @{ event = 'review_requested'; created_at = '2026-12-18T17:00:00Z'; requested_reviewer = @{ login = 'jemand-anders' } },
            @{ event = 'labeled'; created_at = '2026-12-18T18:00:00Z' }) }
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ requested_reviewers = @(@{ login = $owner }) }); 'GET issues/7/events' = @($ev) })
    $since = ([datetime]'2026-12-18T15:40:00Z').ToLocalTime().ToString('dd.MM. HH:mm', [cultureinfo]::InvariantCulture)
    Check '15_angefordert_nichts_getan_mit_zeit' ($r.Code -eq 0 -and $r.First -match 'schon angefordert, seit ' -and $r.First.Contains($since) -and -not (Posts $r).Count -and $r.Out -notmatch 'nicht bereit') $r
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ requested_reviewers = @(@{ login = $owner.ToUpperInvariant() }) }); 'GET issues/7/events' = @(@{ __status = 500 }) })
    Check '16_angefordert_ohne_lesbare_zeit' ($r.Code -eq 0 -and $r.First -match 'schon angefordert' -and $r.First -match 'Zeitpunkt' -and -not (Posts $r).Count) $r
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ requested_reviewers = @(@{ login = $owner }) }); 'GET issues/7/events' = @(@{ __list = @(@{ event = 'review_requested'; created_at = 'kein-datum'; requested_reviewer = @{ login = $owner } }) }) })
    Check '16b_angefordert_zeit_unlesbar_keine_erfundene_uhrzeit' ($r.Code -eq 0 -and $r.First -match 'Zeitpunkt nicht lesbar' -and $r.First -notmatch 'seit ' -and -not (Posts $r).Count) $r
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ requested_reviewers = @(@{ login = 'jemand-anders' }) }) })
    Check '17_andere_anforderung_zaehlt_nicht' ($r.Code -eq 0 -and (Posts $r).Count -eq 1) $r

    Write-Host 'Zweig hinter main -> nichts, erst main einmischen (ein Einmisch-Push verwirft das Ja gleich wieder):'
    $r = Invoke-Ar (Scen @{ "GET compare/main...$H" = @(@{ ahead_by = 3; behind_by = 2 }) })
    Check '17b_hinter_main_nichts_angefordert' ($r.Code -eq 1 -and $r.First -match 'erst main einmischen' -and $r.First -match '2 Commit' -and -not (Posts $r).Count -and -not (Count-Calls $r 'GET' '*/check-runs*')) $r
    $r = Invoke-Ar (Scen @{ "GET compare/main...$H" = @(@{ ahead_by = 3 }) })
    Check '17c_abstand_unbekannt_exit2_nichts_angefordert' ($r.Code -eq 2 -and -not (Posts $r).Count) $r
    # Eine Freigabe am Kopf oder eine offene Anforderung gelten auch, wenn der Zweig hinter main liegt: Es bleibt bei "nichts tun".
    $r = Invoke-Ar (Scen @{ "GET compare/main...$H" = @(@{ behind_by = 2 }); 'GET pulls/7/reviews' = @(@{ __list = @(New-Review 'APPROVED') }) })
    Check '17d_freigabe_am_kopf_vor_dem_abstand_gelesen' ($r.Code -eq 0 -and $r.First -match 'liegt.*schon vor' -and -not (Count-Calls $r 'GET' '*/compare/*')) $r

    $r = Invoke-Ar (Scen @{ "GET compare/main...$H" = @(@{ behind_by = 2 }); 'GET pulls/7' = @(Pr @{ requested_reviewers = @(@{ login = $owner }) }) })
    Check '17e_offene_anforderung_hinter_main_exit0_mit_stand' ($r.Code -eq 0 -and $r.First -match 'schon angefordert' -and $r.First -match 'Der Stand ist gerade nicht bereit: erst main einmischen \(der Kopf liegt 2 Commit' -and $r.Out -notmatch 'Anfrage #7 liegt' -and -not (Posts $r).Count) $r

    # Schon angefordert, aber nach der Anforderung kam Nachschub und der Stand ist rot: Exit 0 bleibt, der Satz nennt den Stand dazu.
    $redRuns = @{}; $redRuns[$gate[0]] = New-Run $gate[0] 'failure'; $redRuns[$gate[1]] = New-Run $gate[1] '' 1 'in_progress'
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ requested_reviewers = @(@{ login = $owner }) }); "GET commits/$H/check-runs" = @(New-Runs $redRuns) })
    Check '17f_offene_anforderung_checks_rot_exit0_mit_stand_und_namen' ($r.Code -eq 0 -and $r.First -match 'schon angefordert' -and $r.First -match 'Der Stand ist gerade nicht bereit: nicht alle Pflicht-Checks gr' -and $r.First -notmatch 'Bei Anfrage #7 sind' -and $r.Out -match [regex]::Escape("$($gate[0]): rot (failure)") -and $r.Out -match [regex]::Escape("$($gate[1]): läuft") -and -not (Posts $r).Count) $r
    # Der Stand ist nur eine Zugabe: Scheitert sein Lesen, bleibt es bei "schon angefordert", Exit 0, ohne Fehler und ohne Stand.
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ requested_reviewers = @(@{ login = $owner }) }); "GET compare/main...$H" = @(@{ __status = 500 }) })
    Check '17g_offene_anforderung_stand_nicht_lesbar_exit0_ohne_stand' ($r.Code -eq 0 -and $r.First -match 'schon angefordert' -and $r.Out -notmatch 'nicht bereit' -and $r.Out -notmatch 'Fehler' -and -not (Posts $r).Count) $r
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @(Pr @{ requested_reviewers = @(@{ login = $owner }) }); "GET commits/$H/check-runs" = @(@{ __status = 500 }) })
    Check '17h_offene_anforderung_checks_nicht_lesbar_exit0_ohne_stand' ($r.Code -eq 0 -and $r.First -match 'schon angefordert' -and $r.Out -notmatch 'nicht bereit' -and $r.Out -notmatch 'Fehler' -and -not (Posts $r).Count) $r

    Write-Host 'Fall 3: Pflicht-Checks nicht gruen -> nichts, Grund:'
    $bad = @{}
    $bad[$gate[0]] = New-Run $gate[0] '' 1 'in_progress'
    $bad[$gate[1]] = $null
    $bad[$gate[2]] = New-Run $gate[2] 'failure'
    $bad[$gate[3]] = New-Run $gate[3] 'skipped'
    $bad[$gate[4]] = New-Run $gate[4] 'neutral'
    $r = Invoke-Ar (Scen @{ "GET commits/$H/check-runs" = @(New-Runs $bad) })
    Check '18_nicht_gruen_nichts_angefordert' ($r.Code -eq 1 -and -not (Posts $r).Count -and $r.First -match 'nicht alle Pflicht-Checks gr' -and $r.First -match "\($($gate.Count - 3) von $($gate.Count)\)") $r
    Check '19_grund_je_name' ($r.Out -match [regex]::Escape("$($gate[0]): läuft") -and $r.Out -match [regex]::Escape("$($gate[1]): noch nicht gemeldet") -and
        $r.Out -match [regex]::Escape("$($gate[2]): rot (failure)") -and $r.Out -notmatch [regex]::Escape("$($gate[3]):") -and $r.Out -notmatch [regex]::Escape("$($gate[4]):")) $r
    $r = Invoke-Ar (Scen @{ "GET commits/$H/check-runs" = @(New-Runs @{} @((New-Run 'frei-erfunden' 'failure'))) })
    Check '20_ein_nicht_verlangter_check_rot_stoert_nicht' ($r.Code -eq 0 -and (Posts $r).Count -eq 1) $r
    $runs = New-Runs @{ ($gate[0]) = $null } @((New-Run $gate[0] 'failure' 1), (New-Run $gate[0] 'success' 2))
    $r = Invoke-Ar (Scen @{ "GET commits/$H/check-runs" = @($runs) })
    Check '21_neuerer_lauf_gleichen_namens_zaehlt_gruen' ($r.Code -eq 0 -and (Posts $r).Count -eq 1) $r
    $runs = New-Runs @{ ($gate[0]) = $null } @((New-Run $gate[0] 'success' 1), (New-Run $gate[0] 'failure' 2))
    $r = Invoke-Ar (Scen @{ "GET commits/$H/check-runs" = @($runs) })
    Check '22_neuerer_lauf_rot_zaehlt_rot' ($r.Code -eq 1 -and -not (Posts $r).Count -and $r.Out -match [regex]::Escape("$($gate[0]): rot (failure)")) $r
    $r = Invoke-Ar (Scen @{ "GET commits/$H/check-runs" = @(@{ total_count = 0; check_runs = @() }) })
    Check '23_gar_keine_checks_nichts_angefordert' ($r.Code -eq 1 -and -not (Posts $r).Count -and $r.First -match '0 von ') $r

    Write-Host 'Fall 4: sonst genau eine Anforderung:'
    $r = Invoke-Ar $ok
    $post = @(Posts $r)
    $body = if ($post.Count) { $post[0].b | ConvertFrom-Json } else { $null }
    Check '24_genau_eine_anforderung_mit_besitzer' ($r.Code -eq 0 -and $post.Count -eq 1 -and $post[0].m -eq 'POST' -and $post[0].u -like '*/pulls/7/requested_reviewers' -and
        @($body.reviewers).Count -eq 1 -and $body.reviewers[0] -ceq $owner -and $post[0].t -ceq $fake) "$($post | ConvertTo-Json -Compress)"
    Check '25_satz_fuer_den_chat_mit_link_ohne_token' ($r.First -match 'Anfrage #7 ist fertig geprüft' -and $r.First -match 'Dein Ja' -and $r.First -match 'GitHub benachrichtigt dich jetzt einmal' -and $r.First -notmatch 'Handy' -and $r.First.Contains("https://github.com/$slug/pull/7") -and -not $r.Out.Contains($fake)) $r
    Check '26_nur_lesen_und_die_eine_anforderung' (@($r.Calls | Where-Object { $_.m -notin @('GET', 'POST') }).Count -eq 0 -and @($r.Calls | Where-Object { $_.m -eq 'POST' -and $_.u -notlike '*/requested_reviewers' }).Count -eq 0) $r
    # Antwort ohne den Besitzer: GitHub hat nicht angefordert (z. B. Besitzer ist der Verfasser) -> Fehler statt falscher Meldung.
    $r = Invoke-Ar (Scen @{ 'POST pulls/7/requested_reviewers' = @(@{ number = 7; requested_reviewers = @() }) })
    Check '27_antwort_ohne_besitzer_exit2_kein_erfolgssatz' ($r.Code -eq 2 -and (Posts $r).Count -eq 1 -and $r.Out -notmatch 'ist fertig geprüft') $r
    $r = Invoke-Ar (Scen @{ 'POST pulls/7/requested_reviewers' = @(@{ __status = 422 }) })
    Check '28_post_422_exit2_ohne_zweiten_versuch' ($r.Code -eq 2 -and (Posts $r).Count -eq 1 -and $r.First -match '422') $r
    $r = Invoke-Ar (Scen @{ 'POST pulls/7/requested_reviewers' = @(@{ __status = 0 }) })
    Check '29_post_ohne_antwort_exit2_offen_ohne_zweiten_versuch' ($r.Code -eq 2 -and (Posts $r).Count -eq 1 -and $r.First -match 'offen') $r

    Write-Host 'Vor dem Schreiben noch einmal gelesen:'
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @((Pr), (Pr @{ head = @{ sha = $H2 } })) })
    Check '29b_kopf_bewegt_waehrend_der_pruefung_nichts_angefordert' ($r.Code -eq 1 -and $r.Out -match 'bewegt' -and $r.Out -match $H2.Substring(0, 12) -and -not (Posts $r).Count -and (Count-Calls $r 'GET' '*/pulls/7') -eq 2) $r
    $r = Invoke-Ar (Scen @{ 'GET pulls/7' = @((Pr), (Pr @{ requested_reviewers = @(@{ login = $owner }) })) })
    Check '29c_inzwischen_angefordert_nichts_angefordert' ($r.Code -eq 0 -and $r.First -match 'inzwischen schon angefordert' -and -not (Posts $r).Count) $r

    Write-Host 'Zweite Seite (Antworten der Reihe nach: erst 100 fremde Eintraege, dann der entscheidende):'
    $filler = @(1..100 | ForEach-Object { New-Review 'COMMENTED' 'jemand-anders' })
    $r = Invoke-Ar (Scen @{ 'GET pulls/7/reviews' = @(@{ __list = $filler }, @{ __list = @(New-Review 'APPROVED') }) })
    Check '30a_freigabe_auf_seite_zwei_wird_gelesen' ($r.Code -eq 0 -and $r.First -match 'liegt.*schon vor' -and (Count-Calls $r 'GET' '*/pulls/7/reviews*') -eq 2 -and -not (Posts $r).Count) $r
    $fillerRuns = @(1..100 | ForEach-Object { New-Run "fremd-$_" 'success' $_ })
    $page2 = New-Runs
    $r = Invoke-Ar (Scen @{ "GET commits/$H/check-runs" = @(@{ total_count = 100 + $gate.Count; check_runs = $fillerRuns }, $page2) })
    Check '30b_pflicht_checks_auf_seite_zwei_werden_gelesen' ($r.Code -eq 0 -and (Count-Calls $r 'GET' '*/check-runs*') -eq 2 -and (Posts $r).Count -eq 1) $r

    Write-Host 'Lesefehler -> nichts angefordert:'
    foreach ($k in @('GET pulls/7', 'GET pulls/7/reviews', "GET compare/main...$H", "GET commits/$H/check-runs")) {
        $r = Invoke-Ar (Scen @{ $k = @(@{ __status = 500 }) })
        Check "30_lesefehler_$($k -replace '[^a-z0-9]+', '_')_exit2" ($r.Code -eq 2 -and -not (Posts $r).Count -and -not $r.Out.Contains($fake)) $r
    }
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

if ($failed) { Write-Host "$failed Fehler." -ForegroundColor Red } else { Write-Host 'Alle Pruefungen gruen.' -ForegroundColor Green }
exit $failed
