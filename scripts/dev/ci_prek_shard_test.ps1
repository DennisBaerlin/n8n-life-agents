#Requires -Version 5.1
# Selbsttest von scripts/ci_prek_shard.ps1: die Teile 1..n zusammen sind genau die Commit-Haken (jeder einmal), kein Teil leer,
# ein ungueltiger Teil wirft. Braucht prek im PATH; startet keinen Haken.
# Usage:  .\scripts\dev\ci_prek_shard_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script = Join-Path $PSScriptRoot '..\ci_prek_shard.ps1'
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
$cfg = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.pre-commit-config.yaml'))
$n = 6
$parts = @(1..$n | ForEach-Object { , @(((& $script -Shard "$_/$n" -List | Out-String).Trim() | ConvertFrom-Json)) })
$all = @($parts | ForEach-Object { $_ })
Check 'kein Teil leer' (-not @($parts | Where-Object { $_.Count -eq 0 }).Count) (($parts | ForEach-Object { $_.Count }) -join '/')
Check 'jeder Haken genau einmal' (@($all | Group-Object | Where-Object { $_.Count -gt 1 }).Count -eq 0) (($all | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object Name) -join ',')
Check 'die Teile enthalten die Commit-Haken (Stichproben aus der Konfiguration)' ((@('end-of-file-fixer', 'ps-lint', 'gate-timing-test') | Where-Object { $_ -notin $all }).Count -eq 0) ($all -join ',')
$heavy = @('workflow-drift-test', 'privacy-review-hook-test', 'hook-autoload-lint-test', 'shellcheck', 'release-pin-guard-test', 'ps-lint')
Check 'die sechs schwersten Haken stehen in sechs verschiedenen Teilen' (@($parts | Where-Object { @($_ | Where-Object { $_ -in $heavy }).Count -gt 1 }).Count -eq 0) (($parts | ForEach-Object { @($_ | Where-Object { $_ -in $heavy }) -join '+' }) -join ' | ')
Check 'ein Push-Haken steht in keinem Teil' ('db-test' -notin $all -and $cfg -match 'id: db-test') ''
$threw = $false; try { [void](& $script -Shard '5/4' -List) } catch { $threw = $true }
Check "Teil '5/4' wirft" $threw ''
if ($fails) { Write-Host "ci_prek_shard_test: $fails FAIL" -ForegroundColor Red } else { Write-Host 'ci_prek_shard_test: alles gruen' -ForegroundColor Green }
exit $fails
