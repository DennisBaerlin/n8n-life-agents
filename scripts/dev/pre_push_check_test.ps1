#Requires -Version 7.6
# pre_push_check.ps1 mit einer prek-Attrappe auf dem PATH (protokolliert Argumente und SKIP, prueft nichts): Commit-, manual- und Push-Stufe
# laufen nacheinander, in der Commit-Stufe stehen genau die Haken mit `-full`-Zwilling in SKIP (der Zwilling prueft voll), die anderen Stufen
# laufen ohne diese Liste, ein vorhandenes SKIP bleibt erhalten, und ein roter Lauf einer Stufe macht das Skript rot. -Branch faehrt nur
# die Stufe manual ab der Abzweigung von origin/main, nennt Basis und Zahl der Dateien und ist ohne zu pruefende Datei, mit unbekannter
# Basis oder mit einem ueberzaehligen Argument rot.
# Usage: .\scripts\dev\pre_push_check_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ('ppcrepo_' + [guid]::NewGuid().ToString('N'))
$check = Join-Path $PSScriptRoot '..\pre_push_check.ps1'
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green }
    else { Write-Host "  FAIL $Name $Detail" -ForegroundColor Red; $script:fails++ }
}

$cfg = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.pre-commit-config.yaml'), $u8)
$ids = @([regex]::Matches($cfg, '(?m)^\s*- id:\s*(\S+)') | ForEach-Object { $_.Groups[1].Value })
$twins = @($ids | Where-Object { $ids -ccontains "$_-full" } | Sort-Object -Unique)

$fake = New-TestTree @{ 'prek.cmd' = "@echo off`r`necho %*^|SKIP=%SKIP%>>`"%~dp0calls.log`"`r`necho %* | findstr /c:`"%FAKE_PREK_RED%`" >nul && exit /b 1`r`nexit /b 0`r`n" } 'ppc'
$savedPath = $env:PATH; $savedSkip = $env:SKIP; $savedRed = $env:FAKE_PREK_RED; $savedFull = $env:LIFEAGENTS_LOCAL_FULL; $savedCi = $env:GITHUB_ACTIONS
# Lokal ohne Ausnahme (wie auf dem Entwickler-Rechner), auch wenn der Test selbst in der CI laeuft: die Docker-Haken stehen in SKIP der Stufe manual.
. (Join-Path $PSScriptRoot '..\lib\local_runs.ps1')
$docker = $LocalFullRunHooks -join ','
try {
    $env:PATH = "$fake;$env:PATH"; $env:LIFEAGENTS_LOCAL_FULL = ''; $env:GITHUB_ACTIONS = ''
    $shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    function Invoke-Check([string]$Skip, [string]$RedStage) {
        Remove-Item -LiteralPath (Join-Path $fake 'calls.log') -ErrorAction SilentlyContinue
        $env:SKIP = $Skip; $env:FAKE_PREK_RED = $RedStage
        $null = & $shell -NoProfile -ExecutionPolicy Bypass -File $check
        return @{ Code = $LASTEXITCODE; Calls = @(Get-Content -LiteralPath (Join-Path $fake 'calls.log')) }
    }

    $r = Invoke-Check '' 'nie-rot'
    Check 'drei Laeufe: Commit-, manual-, Push-Stufe' ($r.Calls.Count -eq 3 -and $r.Calls[0] -match '--hook-stage pre-commit' -and $r.Calls[1] -match '--hook-stage manual' -and $r.Calls[2] -match '--hook-stage pre-push') ($r.Calls -join ' ## ')
    $skip1 = @(($r.Calls[0] -split '\|SKIP=')[1] -split ',' | Where-Object { $_ })
    Check "Commit-Stufe ueberspringt genau die $($twins.Count) Haken mit -full-Zwilling" ((@($skip1 | Sort-Object) -join ',') -ceq ($twins -join ',')) "SKIP=$($skip1 -join ',')"
    Check 'manual-Stufe ueberspringt lokal die Docker-Haken, Push-Stufe nichts' (($r.Calls[1] -split '\|SKIP=')[1] -ceq $docker -and ($r.Calls[2] -split '\|SKIP=')[1] -eq '') ($r.Calls -join ' ## ')
    Check 'alle gruen -> Exit 0' ($r.Code -eq 0) "Exit $($r.Code)"

    $r = Invoke-Check 'gitleaks' 'nie-rot'
    Check 'vorhandenes SKIP gilt in allen Stufen weiter' ((($r.Calls[0] -split '\|SKIP=')[1] -split ',') -ccontains 'gitleaks' -and ($r.Calls[1] -split '\|SKIP=')[1] -ceq "gitleaks,$docker" -and ($r.Calls[2] -split '\|SKIP=')[1] -ceq 'gitleaks') ($r.Calls -join ' ## ')
    $r = Invoke-Check '' 'pre-commit'
    Check 'rote Commit-Stufe -> Exit 1, die anderen Stufen laufen trotzdem' ($r.Code -eq 1 -and $r.Calls.Count -eq 3) "Exit $($r.Code)"
    $r = Invoke-Check '' 'manual'
    Check 'rote manual-Stufe -> Exit 1' ($r.Code -eq 1) "Exit $($r.Code)"
    $r = Invoke-Check '' 'pre-push'
    Check 'rote Push-Stufe -> Exit 1' ($r.Code -eq 1) "Exit $($r.Code)"

    # Eine gesetzte LIFEAGENTS_LOCAL_FULL gibt nichts frei: die Docker-Haken bleiben lokal uebersprungen. Gegenprobe: auf einem GitHub-Runner laufen sie mit.
    $env:LIFEAGENTS_LOCAL_FULL = 'Owner erlaubt: GitHub gestoert'
    $r = Invoke-Check '' 'nie-rot'
    Check 'LIFEAGENTS_LOCAL_FULL gesetzt: Docker-Haken bleiben uebersprungen' (($r.Calls[1] -split '\|SKIP=')[1] -ceq $docker) ($r.Calls -join ' ## ')
    $env:LIFEAGENTS_LOCAL_FULL = ''
    $env:GITHUB_ACTIONS = 'true'
    $r = Invoke-Check '' 'nie-rot'
    Check 'auf einem GitHub-Runner: manual-Stufe ohne SKIP' (($r.Calls[1] -split '\|SKIP=')[1] -eq '') ($r.Calls -join ' ## ')
    $env:GITHUB_ACTIONS = ''

    # -Branch laeuft als Kopie in einem Wegwerf-Repo: fester Verlauf, unabhaengig von der Tiefe des echten Checkouts.
    New-Item -ItemType Directory -Force $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    foreach ($rel in 'pre_push_check.ps1', 'lib\local_runs.ps1') {
        $dst = Join-Path $sandbox "scripts\$rel"
        New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
        Copy-Item (Join-Path $PSScriptRoot "..\$rel") $dst
    }
    Write-SandboxFile '.pre-commit-config.yaml' $cfg
    function New-Commit([string]$Message) {
        Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', $Message)
        return [string](& git -C $sandbox rev-parse --short=8 HEAD)
    }
    $first = New-Commit 'eins'
    Write-SandboxFile 'a.txt' "a`n"; Write-SandboxFile 'b.txt' "b`n"
    $second = New-Commit 'zwei'
    $branchCheck = Join-Path $sandbox 'scripts\pre_push_check.ps1'
    function Invoke-Branch([string[]]$ScriptArgs, [string]$RedStage = 'nie-rot') {
        Remove-Item -LiteralPath (Join-Path $fake 'calls.log') -ErrorAction SilentlyContinue
        $env:SKIP = ''; $env:FAKE_PREK_RED = $RedStage
        $out = (& $shell -NoProfile -ExecutionPolicy Bypass -File $branchCheck @ScriptArgs *>&1 | ForEach-Object { "$_" }) -join ' '
        $code = $LASTEXITCODE
        $log = Join-Path $fake 'calls.log'
        return @{ Code = $code; Out = $out; Calls = @(if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log }) }
    }

    $r = Invoke-Branch @('-Branch', '-Base', 'HEAD~1')
    Check '-Branch: ein Lauf, Stufe manual ab der Basis bis HEAD, Docker-Haken uebersprungen' ($r.Code -eq 0 -and $r.Calls.Count -eq 1 -and $r.Calls[0] -match '--hook-stage manual --from-ref HEAD~1 --to-ref HEAD' -and ($r.Calls[0] -split '\|SKIP=')[1] -ceq $docker) "$($r.Calls -join ' ## ') $($r.Out)"
    Check '-Branch: OK nennt Basis, Stand und Zahl der Dateien' ($r.Out -match "OK .*$first.*$second.*2 Dateien") $r.Out
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', $first)
    $r = Invoke-Branch @('-Branch')
    Check '-Branch ohne -Base: Abzweigung von origin/main, 2 Dateien' ($r.Code -eq 0 -and $r.Calls.Count -eq 1 -and $r.Out -match "$first.*2 Dateien") $r.Out
    $r = Invoke-Branch @('-Branch') 'manual'
    Check '-Branch: rote manual-Stufe -> Exit 1' ($r.Code -eq 1 -and $r.Out -match 'ROT') "Exit $($r.Code) $($r.Out)"
    $r = Invoke-Branch @('-Branch', 'feat/x')
    Check '-Branch mit Namen dahinter -> rot ohne Lauf, Meldung nennt Namen und -Base' ($r.Code -ne 0 -and $r.Calls.Count -eq 0 -and $r.Out -match 'feat/x' -and $r.Out -match '-Base <ref>') "Exit $($r.Code) $($r.Out)"
    $r = Invoke-Branch @('feat/x')
    Check 'Name ohne Schalter -> rot ohne Lauf' ($r.Code -ne 0 -and $r.Calls.Count -eq 0) "Exit $($r.Code) $($r.Out)"
    $r = Invoke-Branch @('-Branch', '-Base', 'HEAD')
    Check '-Branch: leerer Bereich -> rot ohne Lauf, kein OK' ($r.Code -eq 1 -and $r.Calls.Count -eq 0 -and $r.Out -match 'keine Datei' -and $r.Out -notmatch 'Branch-Pruefung OK') "Exit $($r.Code) $($r.Out)"
    $r = Invoke-Branch @('-Branch', '-Base', 'gibtsnicht')
    Check '-Branch: unbekannte Basis -> rot ohne Lauf' ($r.Code -ne 0 -and $r.Calls.Count -eq 0 -and $r.Out -match 'gibtsnicht') "Exit $($r.Code) $($r.Out)"
    Remove-Item -LiteralPath (Join-Path $sandbox 'b.txt')
    $null = New-Commit 'weg'
    $r = Invoke-Branch @('-Branch', '-Base', 'HEAD~1')
    Check '-Branch: nur Loeschungen -> rot ohne Lauf' ($r.Code -eq 1 -and $r.Calls.Count -eq 0 -and $r.Out -match 'keine Datei') "Exit $($r.Code) $($r.Out)"
} finally {
    $env:PATH = $savedPath; $env:SKIP = $savedSkip; $env:FAKE_PREK_RED = $savedRed; $env:LIFEAGENTS_LOCAL_FULL = $savedFull; $env:GITHUB_ACTIONS = $savedCi
    Remove-Item -Recurse -Force $fake
    if (Test-Path -LiteralPath $sandbox) { Remove-Item -Recurse -Force $sandbox }
}
if ($fails -eq 0) { Write-Host 'PASS pre_push_check_test' -ForegroundColor Green } else { Write-Host "FAIL pre_push_check_test ($fails)" -ForegroundColor Red }
exit $fails
