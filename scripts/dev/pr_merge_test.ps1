#Requires -Version 7.6
# pr_merge_test.ps1 -- Test von scripts/dev/pr_merge.ps1 ohne Netz und ohne App-Schluessel: -Rest ersetzt den Abruf (Antworten aus einer
# Szenario-Datei je "METHODE pfad", der Reihe nach; jeder Abruf landet in einer Liste), -TokenScript liefert ein erfundenes Token.
# Der Haupt-Ordner ist ein Wegwerf-Repo im Temp-Ordner (-MainRoot) mit einem Wegwerf-origin; dort steht der Kopf, den die Attrappe
# als neuen Kopf von main meldet. Prueft Rolle, Testbetrieb, Zustand der Anfrage, Freigabe, Einspielen, Vorspulen, Tagebuch, Exit-Codes.
# Usage: .\scripts\dev\pr_merge_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8 = [System.Text.UTF8Encoding]::new($false)
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$script = Join-Path $PSScriptRoot 'pr_merge.ps1'
$shell = (Get-Process -Id $PID).Path
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
. (Join-Path $PSScriptRoot '..\lib\github_app.ps1')
$failed = 0
function Check([string]$Name, [bool]$Ok, $Got = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $(if ($Got -is [string]) { $Got } else { "(Exit $($Got.Code)) $($Got.Out)" })" -ForegroundColor Red; $script:failed++ }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('prmerge_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $tmp
$fake = 'test-fake-app-token-0000'
$tokenScript = Join-Path $tmp 'token.ps1'
[System.IO.File]::WriteAllText($tokenScript, "'$fake'", $Utf8)
$scen = Join-Path $tmp 'szenario.json'
$calls = Join-Path $tmp 'calls.jsonl'
$counts = Join-Path $tmp 'counts.json'
$lead = 'local_11111111-2222-3333-4444-555555555555'
$other = 'local_99999999-8888-7777-6666-555555555555'
# Besitzer aus dem Slug, wie das Skript ihn liest: kein Name im Test.
$owner = (Get-GitHubRepoSlug $repo).Split('/')[0]
$H = '1234567890abcdef1234567890abcdef12345678'
$H2 = 'fedcba0987654321fedcba0987654321fedcba09'

# Wegwerf-origin und Haupt-Ordner: A ist der Stand hier, B der Stand von main bei "GitHub" nach dem Einspielen.
$origin = Join-Path $tmp 'origin.git'
$haupt = Join-Path $tmp 'haupt'
function G([string]$Dir) { $o = @(& git -C $Dir @args 2>&1); if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' '): $($o -join ' ')" }; return "$($o | Select-Object -Last 1)".Trim() }
$null = & git init -q --bare -b main $origin
$null = & git init -q -b main $haupt
G $haupt config user.email 'test@example.invalid' | Out-Null
G $haupt config user.name 'Test' | Out-Null
G $haupt config core.hooksPath (Join-Path $tmp 'keine-haken') | Out-Null
[System.IO.File]::WriteAllText((Join-Path $haupt 'a.txt'), "eins`n", $Utf8)
G $haupt add a.txt | Out-Null; G $haupt commit -q -m eins | Out-Null
$A = G $haupt rev-parse HEAD
G $haupt remote add origin $origin | Out-Null
G $haupt push -q origin main | Out-Null
[System.IO.File]::WriteAllText((Join-Path $haupt 'b.txt'), "zwei`n", $Utf8)
G $haupt add b.txt | Out-Null; G $haupt commit -q -m zwei | Out-Null
$B = G $haupt rev-parse HEAD
G $haupt push -q origin main | Out-Null
$null = Register-SprintLead -MainRoot $haupt -Id $lead -Sprint 's99'
$journal = Get-JournalPath $haupt

function Reset-Haupt {
    G $haupt remote set-url origin $origin | Out-Null
    $null = & git -C $haupt checkout -q -f main 2>&1
    G $haupt reset -q --hard $A | Out-Null
    G $haupt update-ref refs/remotes/origin/main $A | Out-Null
    $null = & git -C $haupt branch -D anders 2>&1
    Remove-Item -LiteralPath (Join-Path $haupt 'frei.txt') -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $journal -ErrorAction SilentlyContinue
}

function Pr([hashtable]$Over = @{}) {
    $p = [ordered]@{ number = 7; state = 'open'; draft = $false; mergeable = $true; mergeable_state = 'clean'; base = @{ ref = 'main' }; head = @{ sha = $H } }
    foreach ($k in $Over.Keys) { $p[$k] = $Over[$k] }
    return $p
}
function New-Review([string]$State, [string]$Login = $owner, [string]$Commit = $H) { return @{ state = $State; user = @{ login = $Login }; commit_id = $Commit } }

# Szenario: Schluessel "METHODE pfad" -> Liste von Antworten, der Reihe nach (die letzte gilt weiter). @{ __status = 409 } wirft wie GitHub,
# @{ __status = 0 } wie ein Netzfehler.
function Invoke-Pm([hashtable]$Scenario, [string[]]$ScriptArgs = @('-Pr', '7', '-Head', $H), [string]$Session = $lead, [string]$Main = $haupt) {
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

$ok = @{ 'GET pulls/7' = @(Pr); 'GET pulls/7/reviews' = @(@{ __list = @(New-Review 'APPROVED') }); 'PUT pulls/7/merge' = @(@{ sha = $B; merged = $true; message = 'ok' }) }
function Scen([hashtable]$Over) { $s = @{}; foreach ($k in $ok.Keys) { $s[$k] = $ok[$k] }; foreach ($k in $Over.Keys) { $s[$k] = $Over[$k] }; return $s }

try {
    Write-Host 'Rolle und Testbetrieb:'
    Reset-Haupt
    $r = Invoke-Pm $ok -Session $other
    Check '01_nicht_leitung_exit2_ohne_abruf' ($r.Code -eq 2 -and -not $r.Calls.Count -and $r.Out -match 'nicht als Sprint-Leitung') $r
    $r = Invoke-Pm $ok -Main $repo
    Check '02_testschalter_ausserhalb_temp_exit2_ohne_abruf' ($r.Code -eq 2 -and -not $r.Calls.Count -and $r.Out -match 'abgelehnt') $r
    $r = Invoke-Pm $ok -ScriptArgs @('-Pr', '7', '-Head', 'abc123')
    Check '03_head_kein_voller_hash_exit2' ($r.Code -eq 2 -and -not $r.Calls.Count) $r
    $r = Invoke-Pm $ok -ScriptArgs @('-Head', $H)
    Check '04_ohne_pr_exit2' ($r.Code -eq 2 -and -not $r.Calls.Count) $r

    Write-Host 'Zustand der Anfrage (einzeln geprueft, nichts aus clean geschlossen):'
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ base = @{ ref = 'integ/s99' } }) })
    Check '05_base_nicht_main' ($r.Code -eq 1 -and $r.First -match 'integ/s99' -and -not (Count-Calls $r 'PUT' '*')) $r
    # Wie pulls/22: geschlossen und Entwurf, mergeable_state trotzdem clean.
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ state = 'closed'; draft = $true; mergeable = $null }) })
    Check '06_geschlossen_trotz_clean' ($r.Code -eq 1 -and $r.First -match 'nicht offen' -and -not (Count-Calls $r 'PUT' '*') -and (Count-Calls $r 'GET' '*/pulls/7') -eq 1) $r
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ draft = $true }) })
    Check '07_entwurf_trotz_clean' ($r.Code -eq 1 -and $r.First -match 'Entwurf' -and -not (Count-Calls $r 'PUT' '*')) $r
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ head = @{ sha = $H2 } }) })
    Check '08_kopf_bewegt' ($r.Code -eq 1 -and $r.First -match 'Kopf' -and $r.Out -match $H2.Substring(0, 12) -and -not (Count-Calls $r 'PUT' '*')) $r
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ mergeable = $null; mergeable_state = 'unknown' }) })
    Check '09_dreimal_nachgefragt_dann_ende' ($r.Code -eq 1 -and $r.First -match 'unknown' -and (Count-Calls $r 'GET' '*/pulls/7') -eq 4 -and -not (Count-Calls $r 'PUT' '*')) $r
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @((Pr @{ mergeable = $null; mergeable_state = 'unknown' }), (Pr)) }) -ScriptArgs @('-Pr', '7', '-Head', $H, '-Check')
    Check '10_unknown_dann_clean_pruefung_ok_ohne_einspielen' ($r.Code -eq 0 -and $r.First -match 'wuerde einspielen' -and (Count-Calls $r 'GET' '*/pulls/7') -eq 2 -and -not (Count-Calls $r 'PUT' '*') -and
        (G $haupt rev-parse HEAD) -eq $A -and -not (Test-Path -LiteralPath $journal)) $r
    $runs = @{ total_count = 3; check_runs = @(@{ name = 'gate-gruen'; status = 'completed'; conclusion = 'success' }, @{ name = 'gate-rot'; status = 'completed'; conclusion = 'failure' },
            @{ name = 'gate-laeuft'; status = 'in_progress'; conclusion = $null }) }
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ mergeable_state = 'unstable' }); "GET commits/$H/check-runs" = @($runs); "GET commits/$H/status" = @(@{ statuses = @(@{ context = 'alt-status'; state = 'pending' }) }) })
    Check '11a_unstable_rot_und_laufend_gezaehlt' ($r.Code -eq 1 -and $r.First -match 'nicht als sauber \(unstable\)\. Pruefungen am Kopf, die nicht success sind:' -and $r.Out -match 'gate-rot: failure' -and
        $r.Out -match 'gate-laeuft: in_progress' -and $r.Out -match 'alt-status: pending' -and $r.Out -notmatch 'gate-gruen' -and
        $r.Out -match 'davon rot, abgebrochen oder laufend: 3; nur uebersprungen oder neutral: 0' -and -not (Count-Calls $r 'PUT' '*')) $r
    $runs2 = @{ total_count = 4; check_runs = @(@{ name = 'gate-gruen'; status = 'completed'; conclusion = 'success' }, @{ name = 'gate-ueber'; status = 'completed'; conclusion = 'skipped' },
            @{ name = 'gate-neutral'; status = 'completed'; conclusion = 'neutral' }, @{ name = 'gate-ab'; status = 'completed'; conclusion = 'cancelled' }) }
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ mergeable_state = 'unstable' }); "GET commits/$H/check-runs" = @($runs2); "GET commits/$H/status" = @(@{ statuses = @() }) })
    Check '11b_unstable_abgebrochen_zaehlt_rot' ($r.Code -eq 1 -and $r.Out -match 'gate-ab: cancelled' -and $r.Out -match 'davon rot, abgebrochen oder laufend: 1; nur uebersprungen oder neutral: 2') $r
    $runs2.check_runs = @($runs2.check_runs | Where-Object { $_.name -ne 'gate-ab' }); $runs2.total_count = 3
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ mergeable_state = 'unstable' }); "GET commits/$H/check-runs" = @($runs2); "GET commits/$H/status" = @(@{ statuses = @() }) })
    Check '11c_unstable_nur_uebersprungen_oder_neutral' ($r.Code -eq 1 -and $r.Out -match 'gate-ueber: skipped' -and $r.Out -match 'gate-neutral: neutral' -and
        $r.Out -match 'davon rot, abgebrochen oder laufend: 0; nur uebersprungen oder neutral: 2' -and -not (Count-Calls $r 'PUT' '*')) $r
    $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ mergeable = $null }) })
    Check '11d_clean_aber_mergeable_null' ($r.Code -eq 1 -and $r.First -match 'mergeable' -and (Count-Calls $r 'GET' '*/pulls/7') -eq 4 -and -not (Count-Calls $r 'PUT' '*')) $r
    foreach ($st in @(@('blocked', 'Freigabe oder Pflicht-Pruefung'), @('behind', 'hinter main'), @('dirty', 'Konflikt'), @('has_hooks', 'nur bei clean'), @('seltsam', 'unbekannt'))) {
        $r = Invoke-Pm (Scen @{ 'GET pulls/7' = @(Pr @{ mergeable_state = $st[0] }) })
        Check "12_$($st[0])_eigener_satz" ($r.Code -eq 1 -and $r.First -match [regex]::Escape($st[1]) -and $r.First -match $st[0] -and -not (Count-Calls $r 'PUT' '*')) $r
    }

    Write-Host 'Freigabe (selbst gelesen):'
    $cases = [ordered]@{
        '13_freigabe_an_aelterem_kopf' = @((New-Review 'APPROVED' $owner $H2))
        '14_freigabe_von_jemand_anderem' = @((New-Review 'APPROVED' 'jemand-anders'))
        '15_freigabe_zurueckgezogen' = @((New-Review 'DISMISSED'))
        '16_aenderungswunsch_nach_freigabe' = @((New-Review 'APPROVED'), (New-Review 'CHANGES_REQUESTED'))
        '17_keine_freigabe' = @((New-Review 'COMMENTED'))
    }
    foreach ($k in $cases.Keys) {
        $r = Invoke-Pm (Scen @{ 'GET pulls/7/reviews' = @(@{ __list = $cases[$k] }) })
        Check $k ($r.Code -eq 1 -and $r.First -match 'Freigabe' -and -not (Count-Calls $r 'PUT' '*')) $r
    }
    $r = Invoke-Pm (Scen @{ 'GET pulls/7/reviews' = @(@{ __list = @((New-Review 'CHANGES_REQUESTED'), (New-Review 'APPROVED' $owner.ToUpperInvariant()), (New-Review 'COMMENTED')) }) }) -ScriptArgs @('-Pr', '7', '-Head', $H, '-Check')
    Check '18_kommentar_nach_freigabe_zaehlt_nicht' ($r.Code -eq 0 -and $r.First -match 'wuerde einspielen' -and -not (Count-Calls $r 'PUT' '*')) $r

    Write-Host 'Einspielen:'
    foreach ($st in @(@(409, 'Kopf'), @(405, 'nicht einspielbar'))) {
        Reset-Haupt
        $r = Invoke-Pm (Scen @{ 'PUT pulls/7/merge' = @(@{ __status = $st[0] }) })
        Check "19_put_$($st[0])_nicht_eingespielt" ($r.Code -eq 1 -and $r.First -match '^Nicht eingespielt' -and $r.First -match $st[1] -and (G $haupt rev-parse HEAD) -eq $A -and -not (Test-Path -LiteralPath $journal)) $r
    }
    Reset-Haupt
    $r = Invoke-Pm (Scen @{ 'PUT pulls/7/merge' = @(@{ __status = 0 }) })
    Check '20_put_ohne_antwort_offen_exit2' ($r.Code -eq 2 -and $r.First -match 'offen' -and (G $haupt rev-parse HEAD) -eq $A) $r
    foreach ($st in 500, 502, 503, 504) {
        Reset-Haupt
        $r = Invoke-Pm (Scen @{ 'PUT pulls/7/merge' = @(@{ __status = $st }) })
        Check "20_put_${st}_offen_exit2" ($r.Code -eq 2 -and $r.First -match 'offen' -and $r.First -match "HTTP $st" -and (G $haupt rev-parse HEAD) -eq $A -and -not (Test-Path -LiteralPath $journal)) $r
    }

    Reset-Haupt
    [System.IO.File]::WriteAllText((Join-Path $haupt 'frei.txt'), "unversioniert`n", $Utf8)
    $r = Invoke-Pm $ok
    $put = @($r.Calls | Where-Object { $_.m -eq 'PUT' })
    $body = if ($put.Count) { $put[0].b | ConvertFrom-Json } else { $null }
    Check '21_erfolg_exit0_vorgespult' ($r.Code -eq 0 -and (G $haupt rev-parse HEAD) -eq $B -and $r.First -match 'Eingespielt' -and $r.First -match $B.Substring(0, 12) -and $r.Out -match 'vorgespult: ja') $r
    Check '22_put_koerper_merge_und_kopf' ($put.Count -eq 1 -and $put[0].u -like '*/pulls/7/merge' -and $body.merge_method -ceq 'merge' -and $body.sha -ceq $H -and $put[0].t -ceq $fake) "$($put | ConvertTo-Json -Compress)"
    $jl = if (Test-Path -LiteralPath $journal) { [System.IO.File]::ReadAllText($journal) } else { '' }
    Check '23_tagebuch_zeile' ($jl -match "\| Einspielen \| main $($B.Substring(0, 12)) \| Anfrage #7 \($($H.Substring(0, 12))\), Haupt-Ordner vorgespult: ja \|") $jl
    Check '24_lade_satz_und_kein_token' ($r.Out -match 'ab ihrem naechsten Befehl' -and $r.Out -match 'laut Doku' -and -not $r.Out.Contains($fake)) $r

    Write-Host 'Eingespielt, Haupt-Ordner nicht vorgespult (Exit 3):'
    Reset-Haupt
    G $haupt checkout -q -b anders | Out-Null
    $r = Invoke-Pm $ok
    $jl = if (Test-Path -LiteralPath $journal) { [System.IO.File]::ReadAllText($journal) } else { '' }
    Check '25_anderer_zweig_exit3' ($r.Code -eq 3 -and $r.First -match '^eingespielt, Haupt-Ordner NICHT vorgespult: .*anders' -and (G $haupt rev-parse HEAD) -eq $A -and $jl -match 'vorgespult: nein') $r
    Reset-Haupt
    [System.IO.File]::WriteAllText((Join-Path $haupt 'a.txt'), "geaendert`n", $Utf8)
    $r = Invoke-Pm $ok
    Check '26_geaenderte_datei_exit3_datei_bleibt' ($r.Code -eq 3 -and $r.First -match '^eingespielt, Haupt-Ordner NICHT vorgespult: .*a\.txt' -and (G $haupt rev-parse HEAD) -eq $A -and
        [System.IO.File]::ReadAllText((Join-Path $haupt 'a.txt')) -eq "geaendert`n") $r
    Reset-Haupt
    G $haupt remote set-url origin (Join-Path $tmp 'gibt-es-nicht.git') | Out-Null
    $r = Invoke-Pm $ok
    Check '27_fetch_scheitert_exit3' ($r.Code -eq 3 -and $r.First -match '^eingespielt, Haupt-Ordner NICHT vorgespult: .*fetch' -and (G $haupt rev-parse HEAD) -eq $A) $r
    Reset-Haupt
    $r = Invoke-Pm (Scen @{ 'PUT pulls/7/merge' = @(@{ sha = $H2; merged = $true }) })
    Check '28_neuer_kopf_noch_nicht_abrufbar_exit3' ($r.Code -eq 3 -and $r.First -match '^eingespielt, Haupt-Ordner NICHT vorgespult: .*noch nicht' -and (G $haupt rev-parse HEAD) -eq $A) $r
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "Fehler: $failed"
exit $failed
