#Requires -Version 7.6
# db_test_full_run_test.ps1 -- Gegenprobe am echten scripts/db_test.ps1: ohne -Filter bricht es auf dem Entwickler-Rechner mit der
# Sperr-Meldung aus scripts/lib/local_runs.ps1 ab, bevor ein Container startet; Docker wird nicht angefasst. Die Regel selbst und
# dass jedes Skript mit vollem Lauf sie vor dem ersten Docker-Schritt ruft, prueft scripts/dev/local_runs_test.ps1.
# Usage: .\scripts\dev\db_test_full_run_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}

$savedFull = $env:LIFEAGENTS_LOCAL_FULL; $savedCi = $env:GITHUB_ACTIONS; $savedC = $env:DBTEST_CONTAINER
try {
    # Die alte Ausnahme-Variable ist gesetzt und gibt nichts frei. Ein offenes Owner-Fenster liesse den Lauf starten: dann ist der
    # Fall nicht pruefbar und wird uebersprungen statt Docker zu starten.
    $env:LIFEAGENTS_LOCAL_FULL = 'Owner 30.11.: GitHub gestoert'; $env:GITHUB_ACTIONS = ''; $env:DBTEST_CONTAINER = 'local-runs-probe-nie-angelegt'
    . (Join-Path $PSScriptRoot '..\lib\local_runs.ps1')
    if (Test-OwnerWindowOpen) { Write-Host '  SKIP Owner-Fenster offen: der echte db_test.ps1 wuerde voll starten' -ForegroundColor Yellow; exit 0 }
    $shell = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $out = (& $shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot '..\db_test.ps1') 2>&1 | Out-String)
    $code = $LASTEXITCODE
    Check 'db_test.ps1 ohne -Filter: Abbruch mit der Sperr-Meldung, auch mit gesetzter LIFEAGENTS_LOCAL_FULL' ($code -ne 0 -and $out -match 'voller Prueflauf gestoppt') $out.Trim()
    Check 'db_test.ps1 ohne -Filter: kein Container angelegt' ($out -notmatch 'Starte .* als local-runs-probe') $out.Trim()
} finally { $env:LIFEAGENTS_LOCAL_FULL = $savedFull; $env:GITHUB_ACTIONS = $savedCi; $env:DBTEST_CONTAINER = $savedC }

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
