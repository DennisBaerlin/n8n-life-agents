#Requires -Version 7.6
# push_branch_test.ps1 -- prueft scripts/dev/push_branch.ps1 in einem Wegwerf-Repo mit Wegwerf-Remote (bare): Push nur aus
# dem Ordner lead-push (angelegt, losgeloest auf dem Branch-Kopf, sauber, ohne laufenden Push), nie main/Tags, nie bei Push-Sperre oder fehlendem Stempel, eigene Test-Container,
# volle Ausgabe im Log, GitHub-Laeufe nur nach Erfolg. Stempel und gh sind Ersatz-Skripte; kein Netz, kein Docker.
# Usage: .\scripts\dev\push_branch_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
$Script = Join-Path $PSScriptRoot 'push_branch.ps1'
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$root = Join-Path ([IO.Path]::GetTempPath()) ('push_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $root | Out-Null

function Check([string]$name, [bool]$ok, $detail) {
    if ($ok) { Write-Host "[PASS] $name" }
    else { Write-Host "[FAIL] $name"; if ($detail) { Write-Host ($detail | Out-String) }; $script:failed++ }
}
function Save([string]$path, [string]$text) { [IO.File]::WriteAllText($path, $text, $Utf8); $path }

$stampOk = Save (Join-Path $root 'stamp_ok.ps1') 'exit 0'
$stampBad = Save (Join-Path $root 'stamp_bad.ps1') "Write-Output 'Stempel fehlt'; exit 1"
$ghLog = Join-Path $root 'gh_calls.txt'
$downLog = Join-Path $root 'down_calls.txt'
$down = Save (Join-Path $root 'down.ps1') "Add-Content -LiteralPath '$downLog' -Value (`$env:DBTEST_CONTAINER + ' ' + (`$args -join ' ')) -Encoding utf8; exit 0"
$gh = Save (Join-Path $root 'gh.ps1') "Add-Content -LiteralPath '$ghLog' -Value (`$args -join ' ') -Encoding utf8; exit 0"
$res = Join-Path $root 'res.txt'
$logDir = Join-Path $root 'logs'
$remote = Join-Path $root 'remote.git'

function New-Repo([string]$name) {
    $dir = Join-Path $root $name
    New-Item -ItemType Directory -Force $dir | Out-Null
    Initialize-GitSandbox $dir
    $script:sandbox = $dir
    Write-SandboxFile 'a.txt' "eins`n"
    Invoke-SandboxGit @('add', '-A')
    Invoke-SandboxGit @('commit', '-qm', 'start')
    Invoke-SandboxGit @('checkout', '-qb', 'feat/probe')
    Write-SandboxFile 'b.txt' "zwei`n"
    Invoke-SandboxGit @('add', '-A')
    Invoke-SandboxGit @('commit', '-qm', 'probe')
    $dir
}
function Run-Push([string]$repo, [string[]]$extra, [hashtable]$envs = @{}) {
    if (Test-Path $ghLog) { Remove-Item $ghLog }
    if (Test-Path $downLog) { Remove-Item $downLog }
    $exe = (Get-Process -Id $PID).Path
    $stamp = if ($extra -contains '-StampScript') { @() } else { @('-StampScript', $stampOk) }
    $ghArg = if ($extra -contains '-GhScript') { @() } else { @('-GhScript', $gh) }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script, '-RepoDir', $repo, '-Remote', 'origin') + $stamp + $ghArg + @(
        '-DbDownScript', $down, '-LogDir', $logDir, '-ReservationsFile', $res, '-InUsePorts', '55432') + $extra
    $saved = @{}
    foreach ($k in @('DBTEST_CONTAINER', 'DBTEST_PG_PORT', 'N8NTEST_CONTAINER', 'N8NTEST_PORT')) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); Set-Item "Env:$k" $null }
    foreach ($k in $envs.Keys) { Set-Item "Env:$k" $envs[$k] }
    try { $out = & $exe @argList 2>&1 | Out-String; $code = $LASTEXITCODE }
    finally { foreach ($k in $saved.Keys) { Set-Item "Env:$k" $saved[$k] } }
    @{ out = $out; code = $code; gh = $(if (Test-Path $ghLog) { [IO.File]::ReadAllText($ghLog) } else { '' })
       down = $(if (Test-Path $downLog) { [IO.File]::ReadAllText($downLog) } else { '' }) }
}
function Remote-Has([string]$branch) {
    & git -C $remote rev-parse --verify --quiet "refs/heads/$branch" *> $null
    $LASTEXITCODE -eq 0
}

try {
    & git init -q --bare $remote *> $null
    $repo = New-Repo 'repo'
    Invoke-SandboxGit @('remote', 'add', 'origin', $remote) $repo

    # 1: sauberer Ordner, Stempel gueltig -> Push, Log, Laeufe
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '01_push_ok_exit_0' ($r.code -eq 0 -and (Remote-Has 'feat/probe')) $r
    $log = @(Get-ChildItem $logDir -Filter '*.log' -ErrorAction SilentlyContinue)
    Check '02_log_mit_voller_ausgabe' ($log.Count -eq 1 -and ([IO.File]::ReadAllText($log[0].FullName)) -match 'feat/probe' -and $r.out -match [regex]::Escape($log[0].Name)) $r
    Check '03_arbeits_zweig_startet_nur_ci' ($r.gh -match 'workflow run ci\.yml --ref feat/probe' -and $r.gh -notmatch 'free-gates|genericity' -and $r.out -match 'Anfrage nach main') $r
    Check '04_eigene_container' ($r.out -match 'DBTEST_CONTAINER=push-feat-probe-dbtest' -and $r.out -match 'DBTEST_PG_PORT=55433' -and $r.out -match 'N8NTEST_CONTAINER=push-feat-probe-n8ntest') $r
    Check '05_wait_befehl' ($r.out -match 'check_ci_status\.ps1 -Wait ci -Sha [0-9a-f]{7,}') $r
    Check '06b_eigene_test_db_abgebaut' ($r.down -match 'push-feat-probe-dbtest -Down') $r
    Check '06c_db_port_wieder_frei' (-not ((Test-Path $res) -and ([IO.File]::ReadAllText($res)) -match 'push-feat-probe-dbtest')) $null
    $lp = Join-Path $repo '.claude\worktrees\lead-push'
    $lpHead = "$(& git -C $lp rev-parse HEAD)".Trim()
    Check '06a_lead_push_angelegt_losgeloest_auf_branch' ((Test-Path $lp) -and $lpHead -eq "$(& git -C $repo rev-parse feat/probe)".Trim() -and "$(& git -C $lp rev-parse --abbrev-ref HEAD)".Trim() -eq 'HEAD' -and $r.out -match [regex]::Escape($lp)) $r
    $lock = Join-Path "$(& git -C $lp rev-parse --absolute-git-dir)".Trim() 'push_branch.lock'
    Check '06_sperrdatei_weg' (-not (Test-Path $lock)) $null

    # 7: uncommittete Arbeit im Ordner des Branches stoert nicht (gepusht wird aus lead-push, der neue Kopf zaehlt)
    Write-SandboxFile 'b.txt' "geaendert`n"
    Invoke-SandboxGit @('commit', '-qam', 'zwei') $repo
    Write-SandboxFile 'a.txt' "ungespeichert`n"
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '07_arbeit_im_branch_ordner_bleibt_unberuehrt' ($r.code -eq 0 -and ([IO.File]::ReadAllText((Join-Path $repo 'a.txt'))) -match 'ungespeichert' -and "$(& git -C $remote rev-parse feat/probe)".Trim() -eq "$(& git -C $repo rev-parse feat/probe)".Trim()) $r
    Invoke-SandboxGit @('checkout', '--', 'a.txt') $repo
    # 7b: uncommittete Aenderung in lead-push -> verweigert, nichts gepusht
    [IO.File]::WriteAllText((Join-Path $lp 'a.txt'), "verirrt`n", $Utf8)
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '07b_lead_push_unsauber_verweigert' ($r.code -eq 2 -and $r.out -match 'lead-push hat 1 uncommittete' -and -not $r.gh) $r
    & git -C $lp checkout -- . *> $null
    # 7c: Ordner lead-push da, aber kein Worktree -> verweigert
    $repo2 = New-Repo 'repo2'
    Invoke-SandboxGit @('remote', 'add', 'origin', $remote) $repo2
    New-Item -ItemType Directory -Force (Join-Path $repo2 '.claude\worktrees\lead-push') | Out-Null
    $r = Run-Push $repo2 @('-Branch', 'feat/probe', '-NoRuns')
    Check '07c_fremder_ordner_verweigert' ($r.code -eq 2 -and $r.out -match 'kein git-Worktree') $r
    $script:sandbox = $repo

    # 8: laufender Push (lebende PID in der Sperrdatei) -> verweigert; tote PID -> geht durch
    [IO.File]::WriteAllText($lock, "$PID", $Utf8)
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '08_laufender_push_verweigert' ($r.code -eq 2 -and $r.out -match 'laeuft schon' -and (Test-Path $lock)) $r
    [IO.File]::WriteAllText($lock, '999999', $Utf8)
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '09_tote_sperre_ignoriert' ($r.code -eq 0 -and -not (Test-Path $lock)) $r

    # 09b: Kopf steht schon auf GitHub -> nichts hochgeladen, kein Lauf (auch nicht mit -All), Exit 0, Meldung nennt den Handstart
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '09b_nichts_hochzuladen_kein_lauf' ($r.code -eq 0 -and -not $r.gh -and $r.out -match 'Nichts hochgeladen' -and $r.out -match 'workflow_run\.ps1 -Workflow ci -Ref feat/probe') $r
    $r = Run-Push $repo @('-Branch', 'feat/probe', '-All')
    Check '09c_nichts_hochzuladen_auch_mit_all_kein_lauf' ($r.code -eq 0 -and -not $r.gh -and $r.out -match 'Nichts hochgeladen') $r
    # 09d: Ausgabe eines Pre-Push-Hakens (auch eine Zeile mit Leerzeichen am Anfang) macht aus "aktuell" kein "hochgeladen";
    # ein echter Push danach startet den Lauf wie bisher. Zeile mit Tab nur, wo git sie als Hochlade-Zeile schreibt.
    $hk = Join-Path $root 'hooks09'; New-Item -ItemType Directory -Force $hk | Out-Null
    [IO.File]::WriteAllText((Join-Path $hk 'pre-push'), "#!/bin/sh`necho ' eingerueckte Zeile des Hakens'`necho 'Haken sagt hallo'`nexit 0`n", $Utf8)
    Invoke-SandboxGit @('config', 'core.hooksPath', ($hk -replace '\\', '/')) $repo
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '09d_haken_ausgabe_ohne_hochladen_kein_lauf' ($r.code -eq 0 -and -not $r.gh -and $r.out -match 'Nichts hochgeladen') $r
    Write-SandboxFile 'e.txt' "neu`n"
    Invoke-SandboxGit @('add', '-A') $repo
    Invoke-SandboxGit @('commit', '-qm', 'neu') $repo
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '09e_neuer_commit_startet_ci' ($r.code -eq 0 -and $r.gh -match 'workflow run ci\.yml --ref feat/probe' -and $r.out -notmatch 'Nichts hochgeladen') $r
    & git -C $repo config --unset core.hooksPath

    # 10: Stempel fehlt -> verweigert
    $r = Run-Push $repo @('-Branch', 'feat/probe', '-StampScript', $stampBad)
    Check '10_stempel_fehlt_verweigert' ($r.code -eq 2 -and $r.out -match 'Stempel' -and -not $r.gh) $r

    Check '10b_sperre_nach_verweigerung_frei' (-not (Test-Path $lock)) $null

    # 10c: lead-push eingetragen, Ordner von Hand geloescht -> neu angelegt, Push geht
    Remove-Item -Recurse -Force $lp
    $r = Run-Push $repo @('-Branch', 'feat/probe', '-NoRuns')
    Check '10c_geloeschter_lead_push_neu_angelegt' ($r.code -eq 0 -and (Test-Path $lp)) $r

    # 10d: Push-Sperre im Ordner, der den Branch ausgecheckt hat -> verweigert
    $wtB = Join-Path $root 'wt-b'
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'feat/b', $wtB) $repo
    New-Item -ItemType Directory -Force (Join-Path $wtB '.claude') | Out-Null
    $npB = Save (Join-Path $wtB '.claude\no_push.txt') 'gesperrt'
    $r = Run-Push $repo @('-Branch', 'feat/b', '-NoRuns')
    Check '10d_sperre_im_branch_ordner_verweigert' ($r.code -eq 2 -and $r.out -match 'Push-Sperre' -and -not (Remote-Has 'feat/b')) $r
    Remove-Item $npB

    # 10e: Aufruf ausserhalb von git -> verweigert mit Grund, kein Absturz
    $r = Run-Push $root @('-Branch', 'feat/probe', '-NoRuns')
    Check '10e_kein_git_ordner_verweigert' ($r.code -eq 2 -and $r.out -match 'kein git-Ordner') $r

    # 11: Push-Sperre -> verweigert
    New-Item -ItemType Directory -Force (Join-Path $repo '.claude') | Out-Null
    $np = Save (Join-Path $repo '.claude\no_push.txt') 'gesperrt'
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '11_push_sperre_verweigert' ($r.code -eq 2 -and $r.out -match 'Push-Sperre') $r
    Remove-Item $np

    # 12: main und Tags nie ueber dieses Skript
    $r = Run-Push $repo @('-Branch', 'main')
    $r2 = Run-Push $repo @('-Branch', 'v1.2.3')
    Check '12_main_und_tag_verweigert' ($r.code -eq 2 -and $r2.code -eq 2 -and -not (Remote-Has 'main')) @($r, $r2)

    # 13: Branch gibt es nicht -> verweigert; ein Branch ohne eigenen Ordner geht aus lead-push
    $r = Run-Push $repo @('-Branch', 'feat/gibtsnicht')
    Check '13_unbekannter_branch_verweigert' ($r.code -eq 2 -and $r.out -match 'gibt es lokal nicht') $r
    Invoke-SandboxGit @('branch', 'feat/ohne-ordner', 'feat/probe') $repo
    $r = Run-Push $repo @('-Branch', 'feat/ohne-ordner', '-NoRuns')
    Check '13b_branch_ohne_ordner_geht' ($r.code -eq 0 -and (Remote-Has 'feat/ohne-ordner')) $r

    # 13c-13k: geschuetzte Zweige (.local/protected-branches.txt im Haupt-Checkout) nie hochladen; eine fehlende Liste sperrt nur auf der
    # Owner-Maschine (Merkmal: .local/privacy_denylist.txt), alle Faelle davor liefen ohne beides.
    $local = Join-Path $repo '.local'; New-Item -ItemType Directory -Force $local | Out-Null
    $listFile = Join-Path $local 'protected-branches.txt'
    [IO.File]::AppendAllText((Join-Path $repo '.git\info\exclude'), ".local/`n")
    foreach ($b in 'feat/geheim', 'feat/abgeleitet', 'feat/frei') {
        & git -C $repo branch $b $(if ($b -eq 'feat/abgeleitet') { 'feat/geheim' } else { 'feat/probe' }) *> $null
        $tree = "$(& git -C $repo rev-parse "$b^{tree}")".Trim()
        $new = "$(& git -C $repo -c user.name=Test -c user.email=test@example.test commit-tree $tree -p $b -m "stand $b")".Trim()
        & git -C $repo update-ref "refs/heads/$b" $new
    }
    [void](Save $listFile "# Kopf`nfeat/geheim | erfundener Grund`n")
    $r = Run-Push $repo @('-Branch', 'feat/geheim', '-NoRuns')
    Check '13c_geschuetzter_zweig_verweigert' ($r.code -eq 2 -and $r.out -match 'VERWEIGERT: ZWEIG-SPERRE: .*wird nie hochgeladen' -and $r.out -notmatch 'feat/geheim' -and -not (Remote-Has 'feat/geheim')) $r
    $r = Run-Push $repo @('-Branch', 'refs/heads/FEAT/geheim', '-NoRuns')
    Check '13d_andere_schreibweise_verweigert' ($r.code -eq 2 -and $r.out -match 'wird nie hochgeladen' -and -not (Remote-Has 'feat/geheim') -and -not (Remote-Has 'FEAT/geheim')) $r
    $r = Run-Push $repo @('-Branch', 'feat/abgeleitet', '-NoRuns')
    Check '13e_geschuetzte_commits_verweigert' ($r.code -eq 2 -and $r.out -match 'unveroeffentlichte Commits eines geschuetzten Zweigs' -and -not (Remote-Has 'feat/abgeleitet')) $r
    $r = Run-Push $repo @('-Branch', 'feat/frei', '-NoRuns')
    Check '13f_anderer_zweig_geht' ($r.code -eq 0 -and (Remote-Has 'feat/frei')) $r
    [void](Save (Join-Path $local 'privacy_denylist.txt') "erfunden`n")
    $r = Run-Push $repo @('-Branch', 'feat/ohne-ordner', '-NoRuns')
    Check '13g_owner_maschine_mit_liste_geht' ($r.code -eq 0) $r
    Remove-Item $listFile
    & git -C $repo branch 'feat/ohne-liste' 'feat/probe' *> $null
    $r = Run-Push $repo @('-Branch', 'feat/ohne-liste', '-NoRuns')
    Check '13h_liste_fehlt_verweigert' ($r.code -eq 2 -and $r.out -match 'protected-branches\.txt fehlt oder ist leer' -and -not (Remote-Has 'feat/ohne-liste')) $r
    [void](Save $listFile "# Format: <zweig> | <grund>`n")
    $r = Run-Push $repo @('-Branch', 'feat/ohne-liste', '-NoRuns')
    Check '13i_nur_kopfzeile_verweigert' ($r.code -eq 2 -and $r.out -match 'fehlt oder ist leer' -and -not (Remote-Has 'feat/ohne-liste')) $r
    [void](Save $listFile "# keine`n")
    $r = Run-Push $repo @('-Branch', 'feat/ohne-liste', '-NoRuns')
    Check '13k_bewusst_keine_geht' ($r.code -eq 0 -and (Remote-Has 'feat/ohne-liste')) $r
    Remove-Item -Recurse -Force $local

    # 14: Push scheitert (Remote weiter, kein Fast-Forward) -> Exit 1, keine Laeufe
    $other = Join-Path $root 'other'
    & git clone -q $remote $other *> $null
    $script:sandbox = $other
    Invoke-SandboxGit @('checkout', '-q', 'feat/probe') $other
    Write-SandboxFile 'c.txt' "fremd`n"
    Invoke-SandboxGit @('add', '-A') $other
    Invoke-SandboxGit @('commit', '-qm', 'fremd') $other
    Invoke-SandboxGit @('push', '-q', 'origin', 'feat/probe') $other
    $script:sandbox = $repo
    Write-SandboxFile 'd.txt' "lokal`n"
    Invoke-SandboxGit @('add', '-A') $repo
    Invoke-SandboxGit @('commit', '-qm', 'lokal') $repo
    $r = Run-Push $repo @('-Branch', 'feat/probe')
    Check '14_push_rot_exit_1_ohne_laeufe' ($r.code -eq 1 -and -not $r.gh -and $r.out -match '\.log') $r
    Check '14b_abbau_auch_nach_rotem_push' ($r.down -match '-Down') $r

    # 15: gesetzte Container aus der Umgebung bleiben
    $r = Run-Push $repo @('-Branch', 'feat/probe', '-NoRuns') @{ DBTEST_CONTAINER = 'eigen-dbtest'; DBTEST_PG_PORT = '55499' }
    Check '15_vorhandene_container_bleiben' ($r.out -match 'DBTEST_CONTAINER=eigen-dbtest' -and $r.out -match 'DBTEST_PG_PORT=55499' -and -not $r.down) $r
    $r = Run-Push $repo @('-Branch', 'feat/probe', '-NoRuns', '-KeepDb')
    Check '16_keepdb_behaelt' (-not $r.down) $r

    # 17-21: Ein Arbeits-Zweig startet nur ci, die grossen Laeufe kommen aus seiner Anfrage nach main; -All startet alle drei.
    function Get-Started($r) { @('ci', 'free-gates', 'genericity' | Where-Object { $r.gh -match "workflow run $_\.yml" }) -join ',' }
    Invoke-SandboxGit @('branch', 'feat/nur-ci', 'feat/ohne-ordner') $repo
    $r = Run-Push $repo @('-Branch', 'refs/heads/feat/nur-ci')
    Check '17_arbeits_zweig_startet_nur_ci' ($r.code -eq 0 -and (Remote-Has 'feat/nur-ci') -and (Get-Started $r) -eq 'ci') $r
    Check '18_nennt_die_anfrage' ($r.out -match 'Anfrage nach main') $r
    # Ein Zweig, der auf GitHub noch fehlt: Auf einem schon hochgeladenen Kopf startet -All nichts (09c).
    Invoke-SandboxGit @('branch', 'feat/alle-drei', 'feat/ohne-ordner') $repo
    $r = Run-Push $repo @('-Branch', 'feat/alle-drei', '-All')
    Check '21_all_auf_arbeits_zweig_startet_alle_drei' ($r.code -eq 0 -and (Get-Started $r) -eq 'ci,free-gates,genericity') $r

    # 24-30: GitHub-Remote nur ueber Claudes App-Kennung. Der Push geht per pushInsteadOf in das Wegwerf-Remote, das Skript sieht die
    # GitHub-Adresse. Ein Pre-Push-Haken schreibt, was git dabei sieht; das Token ist erfunden.
    $fake = 'ghs_' + ('Z' * 36)
    $basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("x-access-token:$fake"))
    $tokenScript = Save (Join-Path $root 'token.ps1') "Write-Output '$fake'"
    $noApp = Join-Path $root 'kein-app-ordner'; New-Item -ItemType Directory -Force $noApp | Out-Null
    $seenFile = Join-Path $root 'hook_seen.txt'
    $hooks = Join-Path $root 'hooks'; New-Item -ItemType Directory -Force $hooks | Out-Null
    $seenSh = $seenFile -replace '\\', '/'
    [IO.File]::WriteAllText((Join-Path $hooks 'pre-push'), "#!/bin/sh`nprintf 'LAST=[%s]\n' `"`$(git config --get-all credential.helper | tail -n 1)`" > '$seenSh'`nprintf 'KEY=[%s]\n' `"`$GIT_CONFIG_KEY_0`" >> '$seenSh'`nexit 0`n", $Utf8)
    $ghTok = Save (Join-Path $root 'gh_tok.ps1') "Add-Content -LiteralPath '$ghLog' -Value ((`$args -join ' ') + ' TOKEN=' + [string](`$env:GH_TOKEN -eq '$fake')) -Encoding utf8; Write-Output `"lauf fuer `$env:GH_TOKEN`"; exit 0"
    $remote4 = Join-Path $root 'remote4.git'
    & git init -q --bare $remote4 *> $null
    $repo4 = New-Repo 'repo4'
    Invoke-SandboxGit @('remote', 'add', 'origin', 'https://github.com/example/probe.git') $repo4
    Invoke-SandboxGit @('config', "url.$($remote4 -replace '\\', '/').pushInsteadOf", 'https://github.com/example/probe.git') $repo4
    Invoke-SandboxGit @('config', 'credential.helper', 'store --file=nirgends') $repo4
    Invoke-SandboxGit @('config', 'core.hooksPath', ($hooks -replace '\\', '/')) $repo4
    function Remote4-Has([string]$branch) { & git -C $remote4 rev-parse --verify --quiet "refs/heads/$branch" *> $null; $LASTEXITCODE -eq 0 }

    $r = Run-Push $repo4 @('-Branch', 'feat/probe', '-AppDir', $noApp)
    Check '24_ohne_app_schluessel_verweigert' ($r.code -eq 2 -and $r.out -match 'App-Schluessel fehlt' -and -not $r.gh -and -not (Remote4-Has 'feat/probe')) $r
    Check '25_verweigerung_vor_dem_pre_push_lauf' (-not (Test-Path $seenFile) -and -not $r.down) $r
    Invoke-SandboxGit @('remote', 'set-url', 'origin', 'git@github.com:example/probe.git') $repo4
    $r = Run-Push $repo4 @('-Branch', 'feat/probe', '-TokenScript', $tokenScript)
    Check '26_github_per_ssh_verweigert' ($r.code -eq 2 -and $r.out -match 'nicht per SSH' -and -not (Remote4-Has 'feat/probe')) $r
    Invoke-SandboxGit @('remote', 'set-url', 'origin', 'https://github.com/example/probe.git') $repo4
    # 26b/26c: Abruf-Adresse https, hochgeladen wuerde aber per SSH (pushurl bzw. pushInsteadOf).
    Invoke-SandboxGit @('config', 'remote.origin.pushurl', 'git@github.com:example/probe.git') $repo4
    $r = Run-Push $repo4 @('-Branch', 'feat/probe', '-TokenScript', $tokenScript)
    Check '26b_ssh_pushurl_verweigert' ($r.code -eq 2 -and $r.out -match 'git@github\.com:example/probe\.git\): .*nicht per SSH' -and -not (Remote4-Has 'feat/probe')) $r
    Invoke-SandboxGit @('config', '--unset', 'remote.origin.pushurl') $repo4
    Invoke-SandboxGit @('config', '--unset', "url.$($remote4 -replace '\\', '/').pushInsteadOf") $repo4
    Invoke-SandboxGit @('config', 'url.ssh://git@github.com/.pushInsteadOf', 'https://github.com/') $repo4
    $r = Run-Push $repo4 @('-Branch', 'feat/probe', '-TokenScript', $tokenScript)
    Check '26c_ssh_pushinsteadof_verweigert' ($r.code -eq 2 -and $r.out -match 'ssh://git@github\.com/example/probe\.git\): .*nicht per SSH' -and -not (Remote4-Has 'feat/probe')) $r
    Invoke-SandboxGit @('config', '--unset', 'url.ssh://git@github.com/.pushInsteadOf') $repo4
    Invoke-SandboxGit @('config', "url.$($remote4 -replace '\\', '/').pushInsteadOf", 'https://github.com/example/probe.git') $repo4

    $r = Run-Push $repo4 @('-Branch', 'feat/probe', '-TokenScript', $tokenScript, '-GhScript', $ghTok)
    $seen = if (Test-Path $seenFile) { [IO.File]::ReadAllText($seenFile) } else { '' }
    Check '27_push_ueber_app_geht' ($r.code -eq 0 -and (Remote4-Has 'feat/probe')) $r
    Check '28_git_ohne_credential_helfer_mit_kopfzeile' ($seen -match 'LAST=\[\]' -and $seen -match 'KEY=\[http\.https://github\.com/\.extraheader\]') $seen
    Check '29_gh_bekommt_das_app_token' ($r.gh -match 'workflow run ci\.yml --ref feat/probe TOKEN=True') $r
    $logs = (@(Get-ChildItem $logDir -Filter '*.log') | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
    Check '30_token_nie_in_ausgabe_oder_log' (-not $r.out.Contains($fake) -and -not $r.out.Contains($basic) -and -not $logs.Contains($fake) -and -not $logs.Contains($basic)) $r
    $ghFail = Save (Join-Path $root 'gh_fail.ps1') "Write-Output `"abgelehnt fuer `$env:GH_TOKEN`"; exit 1"
    # Ein neuer Kopf: Auf einem schon hochgeladenen startet das Skript keinen Lauf (09b), das Ablehnen von gh waere nicht erreicht.
    $script:sandbox = $repo4
    Write-SandboxFile 'g.txt' "neu`n"; Invoke-SandboxGit @('add', '-A') $repo4; Invoke-SandboxGit @('commit', '-qm', 'neu') $repo4
    $r = Run-Push $repo4 @('-Branch', 'feat/probe', '-TokenScript', $tokenScript, '-GhScript', $ghFail)
    Check '30b_gh_fehler_geschwaerzt' ($r.code -eq 3 -and $r.out -match 'abgelehnt fuer \*\*\*' -and -not $r.out.Contains($fake)) $r

    # 31: git bricht mit Fehler ab (Remote weiter, kein Fast-Forward): Token weder in Ausgabe noch Log.
    $other4 = Join-Path $root 'other4'
    & git clone -q $remote4 $other4 *> $null
    $script:sandbox = $other4
    Invoke-SandboxGit @('checkout', '-q', 'feat/probe') $other4
    Write-SandboxFile 'e.txt' "fremd`n"; Invoke-SandboxGit @('add', '-A') $other4; Invoke-SandboxGit @('commit', '-qm', 'fremd') $other4
    Invoke-SandboxGit @('push', '-q', 'origin', 'feat/probe') $other4
    $script:sandbox = $repo4
    Write-SandboxFile 'f.txt' "lokal`n"; Invoke-SandboxGit @('add', '-A') $repo4; Invoke-SandboxGit @('commit', '-qm', 'lokal') $repo4
    Get-ChildItem $logDir -Filter '*.log' | Remove-Item
    $r = Run-Push $repo4 @('-Branch', 'feat/probe', '-TokenScript', $tokenScript, '-GhScript', $ghTok)
    $logs = (@(Get-ChildItem $logDir -Filter '*.log') | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
    Check '31_git_fehler_ohne_token' ($r.code -eq 1 -and $logs -match 'rejected' -and -not $r.out.Contains($fake) -and -not $r.out.Contains($basic) -and -not $logs.Contains($fake) -and -not $logs.Contains($basic)) $r
} finally {
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "$($script:failed) rot" -ForegroundColor Red } else { Write-Host 'alle gruen' -ForegroundColor Green }
exit $script:failed
