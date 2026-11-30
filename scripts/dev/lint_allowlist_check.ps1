#Requires -Version 5.1
# lint_allowlist_check.ps1 -- Commit-Haken fuer die Ausnahmelisten der Lints (scripts/build/<lint>_allowlist.json, Leser
# scripts/lib/lint_allowlist.ps1): Aendert sich eine Liste, laeuft ihr Lint; aendert sich der Leser, laufen alle Lints mit
# Liste. Dazu die Tests, die einen dieser Lints in ein Wegwerf-Repo kopieren ($copyTests): Sie brauchen Leser und Liste dort.
# Die Haken der Lints selbst springen nur auf ihre Quell-Pfade an.
# Usage:  .\scripts\dev\lint_allowlist_check.ps1 <geaenderte Dateien...>   (prek uebergibt sie)
# Exit-Code = Anzahl roter Laeufe.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$copyTests = @{
    'privacy_lint' = @('scripts/dev/privacy_lint_test.ps1', 'scripts/dev/privacy_review_hook_test.ps1', 'scripts/dev/release_pin_guard_test.ps1', 'scripts/dev/main_push_guard_test.ps1')
}
$all = @(Get-ChildItem (Join-Path $root 'scripts\build') -Filter '*_lint_allowlist.json' | ForEach-Object { $_.Name -replace '_allowlist\.json$', '' } |
        Where-Object { Test-Path (Join-Path $root "scripts\$_.ps1") })
# Alle Listen samt Leser auf einmal = Lauf ueber alle Dateien (CI, prek --all-files): Dort laeuft jeder Lint und jeder Kopier-Test
# als eigener Haken; hier noch einmal kostete rund 8 Minuten in einem Teil und risse das Job-Budget.
$given = @($args | ForEach-Object { ([string]$_) -replace '\\', '/' })
$allFiles = @($all | ForEach-Object { "scripts/build/${_}_allowlist.json" }) + 'scripts/lib/lint_allowlist.ps1'
if (-not @($allFiles | Where-Object { $given -notcontains $_ }).Count) {
    Write-Host 'lint_allowlist_check: Lauf ueber alle Dateien, die Lints laufen als eigene Haken'
    exit 0
}
$lints = @()
foreach ($f in $args) {
    $p = ([string]$f) -replace '\\', '/'
    if ($p -eq 'scripts/lib/lint_allowlist.ps1') { $lints += $all }
    elseif ($p -match '^scripts/build/([^/]+)_allowlist\.json$' -and $all -contains $Matches[1]) { $lints += $Matches[1] }
}
$runs = @()
foreach ($l in ($lints | Select-Object -Unique)) {
    $runs += (Join-Path 'scripts' "$l.ps1") -replace '\\', '/'
    if ($copyTests.ContainsKey($l)) { $runs += $copyTests[$l] }
}
$exe = (Get-Process -Id $PID).Path
$red = 0
foreach ($r in $runs) {
    # Tests mit Wegwerf-Repo laufen unter PowerShell 5.1 (hook_path_lint); die Lints unter der aufrufenden Version.
    $runner = if ($r -like 'scripts/dev/*') { 'powershell' } else { $exe }
    Write-Host "== $r"
    & $runner -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root $r) | Select-Object -Last 3 | ForEach-Object { Write-Host "   $_" }
    if ($LASTEXITCODE -ne 0) { $red++; Write-Host "   [FAIL] $r (Exit $LASTEXITCODE)" -ForegroundColor Red }
}
if (-not $runs.Count) { Write-Host 'lint_allowlist_check: keine Liste betroffen' }
exit $red
