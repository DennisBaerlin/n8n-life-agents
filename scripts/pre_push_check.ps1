#Requires -Version 5.1
# Duenner Wrapper: die Gates selbst stehen in .pre-commit-config.yaml (prek; welche Pruefung in welcher Stufe laeuft,
# steht nur dort: `stages:` je Hook). Der echte .git/hooks/pre-push
# ist prek-eigen (Installer: scripts/install_git_hooks.ps1). Dieses Skript ist der manuelle Befehl
# "alle Gates jetzt voll ueber alle Dateien laufen lassen" (Commit-, manual- und Push-Stufe; lokal, was sonst erst GitHub prueft).
# Usage:  .\scripts\pre_push_check.ps1            # alle Stufen ueber alle Dateien
#         .\scripts\pre_push_check.ps1 -Branch    # nur Stufe manual (die schweren Pruefungen, die beim Commit nicht laufen) auf den
#                                                 # Dateien seit der Abzweigung von origin/main: einmal je Branch vor "fertig"
#         -Base <ref>   statt der Abzweigung von origin/main (Test; flacher Checkout ohne origin/main)
# Voraussetzung: prek (winget install --id j178.Prek). Exit 0 = alle Stufen gruen, 1 = mindestens eine rot.

param([switch]$Branch, [string]$Base)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

$prek = (Get-Command prek -ErrorAction SilentlyContinue).Source
if (-not $prek) {
    $cand = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Links\prek.exe'
    if (Test-Path $cand) { $prek = $cand }
}
if (-not $prek) {
    $pkg = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages') -Recurse -Filter prek.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pkg) { $prek = $pkg.FullName }
}
if (-not $prek) {
    throw "prek nicht gefunden. Installieren:  winget install --id j178.Prek  (dann Shell neu starten)."
}

# Drei Stufen wie die CI zusammen: Commit-Haken ueber alle Dateien, die Stufe manual (schwere Vollpruefungen, die vor dem Push nicht
# mehr laufen; auf GitHub in ci.yml bzw. free-gates.yml) und die Push-Stufe. Haken mit `-full`-Zwilling (nur bei -Staged, Stufe manual)
# ueberspringt die Commit-Stufe, der Zwilling prueft dasselbe voll. Test: scripts/dev/pre_push_check_test.ps1.
$ids = @([regex]::Matches([System.IO.File]::ReadAllText((Join-Path $RepoRoot '.pre-commit-config.yaml')), '(?m)^\s*- id:\s*(\S+)') | ForEach-Object { $_.Groups[1].Value })
$twins = @($ids | Where-Object { $ids -ccontains "$_-full" } | Sort-Object -Unique)

# Docker-Haken (db_test, Schema-Upgrade, apt) laufen nur auf GitHub (scripts/lib/local_runs.ps1): lokal uebersprungen, mit
# Ausnahme-Schalter oder auf einem GitHub-Runner gefahren.
. (Join-Path $PSScriptRoot 'lib\local_runs.ps1')
$dockerSkip = @()
if (-not (Test-LocalFullRunAllowed)) {
    $dockerSkip = $LocalFullRunHooks
    Write-Host "Docker-Pruefungen ($($dockerSkip -join ', ')) laufen auf GitHub, hier uebersprungen." -ForegroundColor Yellow
}
$savedSkip = $env:SKIP
$manualSkip = (@($savedSkip -split ',') + $dockerSkip | Where-Object { $_ }) -join ','

if ($Branch) {
    $base = if ($Base) { $Base } else { ((git -C $RepoRoot merge-base origin/main HEAD) | Out-String).Trim() }
    if (-not $base) { throw 'Keine Abzweigung von origin/main gefunden (git fetch origin?).' }
    Push-Location $RepoRoot
    try { $env:SKIP = $manualSkip; & $prek run --hook-stage manual --from-ref $base --to-ref HEAD; $code = $LASTEXITCODE }
    finally { $env:SKIP = $savedSkip; Pop-Location }
    $short = $base.Substring(0, [math]::Min(8, $base.Length))
    if ($code -ne 0) { Write-Host "`nBranch-Pruefung ROT (Stufe manual seit $short) -- erst fixen." -ForegroundColor Red; exit 1 }
    Write-Host "`nBranch-Pruefung OK (Stufe manual seit $short)." -ForegroundColor Green
    exit 0
}
Push-Location $RepoRoot
$rc = [ordered]@{}
try {
    foreach ($stage in 'pre-commit', 'manual', 'pre-push') {
        $env:SKIP = if ($stage -eq 'pre-commit') { (@($savedSkip -split ',') + $twins | Where-Object { $_ }) -join ',' } elseif ($stage -eq 'manual') { $manualSkip } else { $savedSkip }
        & $prek run --all-files --hook-stage $stage
        $rc[$stage] = $LASTEXITCODE
    }
} finally {
    $env:SKIP = $savedSkip
    Pop-Location
}

if (@($rc.Values | Where-Object { $_ -ne 0 }).Count) {
    Write-Host ""
    Write-Host ("Volllauf ROT (" + (($rc.Keys | ForEach-Object { "$_=$($rc[$_])" }) -join ', ') + ") -- erst fixen.") -ForegroundColor Red
    exit 1
}
Write-Host ""
Write-Host "Volllauf OK (alle Stufen gruen)." -ForegroundColor Green
exit 0