#Requires -Version 7.6
# ci_affected_suites.ps1 -- Welche free-gates-Suiten betrifft ein feat-Branch? Geaenderte Dateien seit dem Abzweig von -Base
# (git merge-base), Zuordnung config/ci_suite_paths.json (scripts/lib/ci_suite_paths.ps1). Plan-Job von free-gates.yml fuer einen
# gezielten Probelauf auf einem feat-Branch (der Regelweg prueft gebuendelt auf integ/*); main, integ/* und Tags fragen nicht, sie
# fahren immer alle.
# Aufruf: .\scripts\ci_affected_suites.ps1 -Base origin/integ/s4-2026-11   [-Changed a,b]  (-Changed statt git, fuer den Selbsttest)
# Ausgabe eine Zeile: 'ALL' (alle Suiten), 'NONE' (keine) oder die Suiten-Namen fuer run_free_gates.ps1 -Suites (Grundnamen, Komma).
# Exit 0; ein Fehler (Base unbekannt) wirft -- der Plan-Job faehrt dann alles.
param([string]$Base, [string[]]$Changed)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Root = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $Root 'scripts/lib/ci_suite_paths.ps1')

if (-not $PSBoundParameters.ContainsKey('Changed')) {
    if (-not $Base) { throw '-Base <ref> oder -Changed angeben.' }
    $mb = (git -C $Root merge-base HEAD $Base).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $mb) { throw "Kein gemeinsamer Vorfahr mit $Base." }
    $Changed = @(git -C $Root diff --name-only "$mb" HEAD)
    if ($LASTEXITCODE -ne 0) { throw 'git diff scheiterte.' }
}
$Changed = @($Changed | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$r = Get-CiAffectedSuites (Read-CiSuitePaths $Root) (Get-CiSuiteScripts $Root) $Changed
if ($r -eq 'ALL') { 'ALL' } elseif (-not @($r).Count) { 'NONE' } else { @($r) -join ',' }
exit 0
