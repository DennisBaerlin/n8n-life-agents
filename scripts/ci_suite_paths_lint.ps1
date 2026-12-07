#Requires -Version 7.6
# ci_suite_paths_lint.ps1 -- Waechter der Zuordnung Datei -> free-gates-Suite (config/ci_suite_paths.json), nach der feat-Branches
# nur betroffene Suiten fahren (scripts/ci_affected_suites.ps1):
#   (1) Jede getrackte Datei trifft all, none, eine Suite oder ein Treiber-Skript (keine Datei faellt durch).
#   (2) all und none tragen kein Allesfresser-Muster (** oder *), sonst waere (1) wertlos.
#   (3) Jede Suite in suites gibt es in run_free_gates.ps1.
#   (4) Jede Datei, die ein Treiber transitiv nennt (scripts/lib/ci_suite_paths.ps1 Get-CiScriptRefs), gehoert zu seiner Suite oder
#       zu all: sonst liefe die Suite nach einer Aenderung dieser Datei nicht.
#   (4b) Jede Datei, die eine all-Datei aus scripts/ oder tests/ per Ladezeile mitlaedt, gehoert selbst zu all.
#   (5) Jedes Muster trifft mindestens eine getrackte Datei (keine toten Eintraege).
# Aufruf: .\scripts\ci_suite_paths_lint.ps1 [-MapPath <json>]   (-MapPath nur fuer scripts/dev/ci_suite_paths_lint_test.ps1)
# Exit-Code = Anzahl Fehler. Kein Netz, kein Docker.
param([string]$MapPath)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$Root = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $Root 'scripts/lib/ci_suite_paths.ps1')
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

$map = if ($MapPath) { [System.IO.File]::ReadAllText($MapPath, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json } else { Read-CiSuitePaths $Root }
$scripts = Get-CiSuiteScripts $Root
$tracked = @(git -C $Root ls-files)
if ($LASTEXITCODE -ne 0) { Write-Host "  [FAIL] ci_suite_paths_lint: git ls-files nicht lesbar (Exit $LASTEXITCODE); ohne Dateiliste keine Pruefung." -ForegroundColor Red; exit 1 }
$suiteGlobs = @()
if ($map.suites) { foreach ($p in $map.suites.PSObject.Properties) { $suiteGlobs += @($p.Value) } }
$driverPaths = @($scripts.Values | ForEach-Object { $_ })

# (2)
foreach ($g in @($map.all) + @($map.none)) { if ($g -in '**', '*', '**/*') { Fail "Allesfresser-Muster '$g' in all/none" } }
# (3)
if ($map.suites) { foreach ($p in $map.suites.PSObject.Properties) { if (-not $scripts.ContainsKey($p.Name)) { Fail "suites.$($p.Name): keine Suite dieses Namens in run_free_gates.ps1" } } }
# (1)
$every = @($map.all) + @($map.none) + $suiteGlobs + $driverPaths
$rx = @($every | ForEach-Object { ConvertTo-CiGlobRegex $_ })
$loose = @($tracked | Where-Object { $f = $_; -not ($rx | Where-Object { $f -cmatch $_ } | Select-Object -First 1) })
foreach ($f in $loose) { Fail "$f ist keiner Suite zugeordnet (all, none oder suites in config/ci_suite_paths.json)" }
# (4)
foreach ($b in $scripts.Keys) {
    $globs = Get-CiSuiteGlobs $map $b $scripts[$b]
    foreach ($d in $scripts[$b]) {
        foreach ($ref in (Get-CiScriptRefs $Root $d $tracked @($map.all))) {
            if (-not (Test-CiGlob $ref $globs)) { Fail "Suite ${b}: $d laedt $ref, das weder zu suites.$b noch zu all gehoert" }
        }
    }
}
# (4b) Was eine all-Datei des Test-Unterbaus per Ladezeile mitlaedt (scripts/, tests/), betrifft ebenfalls jede Suite und gehoert zu all.
foreach ($f in @($tracked | Where-Object { $_ -match '^(scripts|tests)/.*\.(ps1|sh|js)$' -and (Test-CiGlob $_ @($map.all)) })) {
    foreach ($ref in (Get-CiScriptRefs $Root $f $tracked @($map.all) -LoadsOnly)) {
        if (-not (Test-CiGlob $ref @($map.all))) { Fail "$f (all) laedt $ref, das nicht zu all gehoert" }
    }
}
# (5)
foreach ($g in @($map.all) + @($map.none) + $suiteGlobs) {
    $r = ConvertTo-CiGlobRegex $g
    if (-not ($tracked | Where-Object { $_ -cmatch $r } | Select-Object -First 1)) { Fail "Muster '$g' trifft keine getrackte Datei" }
}

if ($fails) { Write-Host "ci_suite_paths_lint: $fails Fehler" -ForegroundColor Red } else { Write-Host 'ci_suite_paths_lint: gruen' -ForegroundColor Green }
exit ([Math]::Min($fails, 255))
