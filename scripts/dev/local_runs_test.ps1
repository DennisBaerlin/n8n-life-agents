#Requires -Version 5.1
# Sperre fuer volle Docker-Laeufe auf dem Entwickler-Rechner (scripts/lib/local_runs.ps1): ohne Ausnahme gesperrt mit dem Weg ueber
# GitHub, auf einem GitHub-Runner frei, Ausnahme mit Begruendung ausreichender Laenge; bezahlte Laeufe (-PaidRun) frei im offenen Owner-Fenster. Waechter: jeder volle Docker-Start
# (db_test ohne -Filter, Test-Verbund, schema_upgrade_test, apt_repo_test) ruft die Sperre, und die Haken-Liste fuer
# pre_push_check.ps1 nennt genau die Haken dieser Skripte. Gegenprobe am echten db_test.ps1: ohne -Filter Abbruch vor dem ersten
# Container, Docker wird nicht angefasst.
# Usage: .\scripts\dev\local_runs_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
. (Join-Path $PSScriptRoot '..\lib\ps51_env.ps1')
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\local_runs.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
function Get-Throw([scriptblock]$Do) { try { & $Do; return '' } catch { return $_.Exception.Message } }

$m = Get-Throw { Assert-LocalFullRunAllowed -What 'db_test ueber alle Dateien' -EnvReason '' -EnvCi '' }
Check 'ohne Ausnahme gesperrt' ($m -match 'Voller Lauf lokal gesperrt') $m
Check 'Meldung nennt den Weg ueber GitHub (Leitung pusht, Handstart)' ($m -match 'Leitung pusht' -and $m -match 'gh workflow run') $m
Check 'Meldung nennt, was lokal erlaubt bleibt (auch bezahlte Suiten im Owner-Fenster)' ($m -match 'db_test\.ps1 -Filter' -and $m -match 'Owner-Fenster') $m
Check 'Meldung nennt, was gestartet werden sollte' ($m -match 'db_test ueber alle Dateien') $m
Check 'auf einem GitHub-Runner frei' ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvReason '' -EnvCi 'true' }) -eq '') ''
Check 'Ausnahme mit Begruendung frei' ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvReason 'Owner 30.11.: GitHub gestoert' -EnvCi '' }) -eq '') ''
$m = Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvReason 'weil' -EnvCi '' }
Check 'zu kurze Begruendung gesperrt, Meldung sagt warum' ($m -match 'zu kurz') $m
Check 'Test-LocalFullRunAllowed folgt derselben Regel' (-not (Test-LocalFullRunAllowed -EnvReason '' -EnvCi '') -and (Test-LocalFullRunAllowed -EnvReason '' -EnvCi 'true')) ''

# --- Bezahlte Suiten: das offene Owner-Fenster ist das Owner-Wort, nur fuer -PaidRun -------------------------------------------
Check 'bezahlter Lauf im offenen Owner-Fenster frei' ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -PaidRun -EnvReason '' -EnvCi '' -OwnerWindow $true }) -eq '') ''
$m = Get-Throw { Assert-LocalFullRunAllowed -What 'x' -PaidRun -EnvReason '' -EnvCi '' -OwnerWindow $false }
Check 'bezahlter Lauf bei geschlossenem Fenster gesperrt, Meldung nennt das Fenster' ($m -match 'Voller Lauf lokal gesperrt' -and $m -match 'Owner-Fenster ist zu') $m
$m = Get-Throw { Assert-LocalFullRunAllowed -What 'x' -EnvReason '' -EnvCi '' -OwnerWindow $true }
Check 'Owner-Fenster gibt ohne -PaidRun nichts frei (Push faehrt keine Docker-Haken lokal)' ($m -match 'Voller Lauf lokal gesperrt') $m
# Ohne -OwnerWindow fragt die Sperre die Datei im Haupt-Checkout; das Urteil muss dem der Hooks gleichen.
. (Join-Path $PSScriptRoot '..\..\.claude\hooks\lib\grant_window.ps1')
$hook = [bool](Test-GrantWindow 'owner_grant.txt')
$open = ((Get-Throw { Assert-LocalFullRunAllowed -What 'x' -PaidRun -EnvReason '' -EnvCi '' }) -eq '')
Check 'ohne -OwnerWindow gilt dasselbe Fenster wie fuer die Hooks' ($open -eq $hook) "Sperre=$open Hook=$hook"
$txt = [System.IO.File]::ReadAllText((Join-Path (git -C $PSScriptRoot rev-parse --show-toplevel) 'scripts/dev/bootstrap_test_stack.ps1'))
Check 'Test-Verbund meldet -RealLlm als bezahlten Lauf' ($txt -match 'Assert-LocalFullRunAllowed -What [^\r\n]*-PaidRun:\$RealLlm') ''

# --- Waechter: jeder volle Docker-Start ruft die Sperre; Haken-Liste = Haken dieser Skripte ------------------------------------
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel)
$guarded = @{ 'db-test' = 'scripts/db_test.ps1'; 'schema-upgrade-test' = 'scripts/dev/schema_upgrade_test.ps1'; 'apt-repo-test' = 'scripts/dev/apt_repo_test.ps1' }
foreach ($rel in @($guarded.Values) + 'scripts/dev/bootstrap_test_stack.ps1') {
    $txt = [System.IO.File]::ReadAllText((Join-Path $repo $rel))
    Check "$rel ruft Assert-LocalFullRunAllowed" ($txt -match '(?m)^[^#\r\n]*Assert-LocalFullRunAllowed -What') ''
}
$cfg = [System.IO.File]::ReadAllText((Join-Path $repo '.pre-commit-config.yaml'))
foreach ($id in $LocalFullRunHooks) {
    $blk = [regex]::Match($cfg, "(?ms)^\s*- id:\s*$([regex]::Escape($id))\s*$.*?(?=^\s*- id:|\z)").Value
    Check "Haken $id startet $($guarded[$id])" ($guarded.ContainsKey($id) -and $blk -match [regex]::Escape($guarded[$id])) ''
}
Check 'Haken-Liste nennt genau die Haken der gesperrten Skripte' ((@($LocalFullRunHooks | Sort-Object) -join ',') -eq (@($guarded.Keys | Sort-Object) -join ',')) ($LocalFullRunHooks -join ',')

# --- Gegenprobe am echten Skript: db_test ohne -Filter bricht vor Docker ab --------------------------------------------------------
$savedFull = $env:LIFEAGENTS_LOCAL_FULL; $savedCi = $env:GITHUB_ACTIONS; $savedC = $env:DBTEST_CONTAINER
try {
    $env:LIFEAGENTS_LOCAL_FULL = ''; $env:GITHUB_ACTIONS = ''; $env:DBTEST_CONTAINER = 'local-runs-probe-nie-angelegt'
    $shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    # 5.1: stderr des Kinds per 2>&1 waere unter ErrorActionPreference Stop ein Abbruch (NativeCommandError) -> hier Continue.
    $ErrorActionPreference = 'Continue'
    $out = (& $shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'scripts\db_test.ps1') 2>&1 | Out-String)
    $code = $LASTEXITCODE; $ErrorActionPreference = 'Stop'
    Check 'db_test.ps1 ohne -Filter: Abbruch mit der Sperr-Meldung' ($code -ne 0 -and $out -match 'Voller Lauf lokal gesperrt') $out.Trim()
    Check 'db_test.ps1 ohne -Filter: kein Container angelegt' ($out -notmatch 'Starte .* als local-runs-probe') $out.Trim()
} finally { $env:LIFEAGENTS_LOCAL_FULL = $savedFull; $env:GITHUB_ACTIONS = $savedCi; $env:DBTEST_CONTAINER = $savedC }

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
