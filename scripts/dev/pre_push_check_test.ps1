#Requires -Version 7.6
# pre_push_check.ps1 mit einer prek-Attrappe auf dem PATH (protokolliert Argumente und SKIP, prueft nichts): Commit-, manual- und Push-Stufe
# laufen nacheinander, in der Commit-Stufe stehen genau die Haken mit `-full`-Zwilling in SKIP (der Zwilling prueft voll), die anderen Stufen
# laufen ohne diese Liste, ein vorhandenes SKIP bleibt erhalten, und ein roter Lauf einer Stufe macht das Skript rot. -Branch faehrt nur
# die Stufe manual ab der Abzweigung von origin/main.
# Usage: .\scripts\dev\pre_push_check_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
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

    Remove-Item -LiteralPath (Join-Path $fake 'calls.log') -ErrorAction SilentlyContinue
    $env:SKIP = ''; $env:FAKE_PREK_RED = 'nie-rot'
    $null = & $shell -NoProfile -ExecutionPolicy Bypass -File $check -Branch -Base HEAD~1
    $calls = @(Get-Content -LiteralPath (Join-Path $fake 'calls.log'))
    Check '-Branch: ein Lauf, Stufe manual ab der Basis bis HEAD, Docker-Haken uebersprungen' ($LASTEXITCODE -eq 0 -and $calls.Count -eq 1 -and $calls[0] -match '--hook-stage manual --from-ref HEAD~1 --to-ref HEAD' -and ($calls[0] -split '\|SKIP=')[1] -ceq $docker) ($calls -join ' ## ')
    # Gegenprobe: mit Ausnahme-Schalter laufen die Docker-Haken mit.
    $env:LIFEAGENTS_LOCAL_FULL = 'Owner erlaubt: GitHub gestoert'
    $r = Invoke-Check '' 'nie-rot'
    Check 'mit Ausnahme: manual-Stufe ohne SKIP' (($r.Calls[1] -split '\|SKIP=')[1] -eq '') ($r.Calls -join ' ## ')
    $env:LIFEAGENTS_LOCAL_FULL = ''
    $env:FAKE_PREK_RED = 'manual'
    $null = & $shell -NoProfile -ExecutionPolicy Bypass -File $check -Branch -Base HEAD~1
    Check '-Branch: rote manual-Stufe -> Exit 1' ($LASTEXITCODE -eq 1) "Exit $LASTEXITCODE"
} finally {
    $env:PATH = $savedPath; $env:SKIP = $savedSkip; $env:FAKE_PREK_RED = $savedRed; $env:LIFEAGENTS_LOCAL_FULL = $savedFull; $env:GITHUB_ACTIONS = $savedCi
    Remove-Item -Recurse -Force $fake
}
if ($fails -eq 0) { Write-Host 'PASS pre_push_check_test' -ForegroundColor Green } else { Write-Host "FAIL pre_push_check_test ($fails)" -ForegroundColor Red }
exit $fails
