#Requires -Version 7.6
# Weicher Pre-Push-Check, blockt nie (Exit immer 0): contract_test prueft externe API-Schemata und haengt am Netz -> Fehler = Warnung.
# Aufruf: .\scripts\infra_softcheck.ps1 (ohne Parameter)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

Write-Host "Contract-Smoke (externe APIs; nur Warnung) ..." -ForegroundColor Cyan
& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $RepoRoot 'scripts\contract_test.ps1')
if ($LASTEXITCODE -ne 0) {
    Write-Host "  WARNUNG: Contract-Smoke rot -- externe API ggf. down ODER Schema-Drift (Push NICHT blockiert)." -ForegroundColor Yellow
} else {
    Write-Host "  Contract-Smoke gruen." -ForegroundColor Green
}

exit 0
