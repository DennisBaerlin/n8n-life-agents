#Requires -Version 7.6
# ci_affected_suites.ps1 -- Welche free-gates-Suiten betrifft ein feat-Branch? Geaenderte Dateien seit dem Abzweig von -Base
# (git merge-base), Zuordnung config/ci_suite_paths.json (scripts/lib/ci_suite_paths.ps1). Plan-Job von free-gates.yml fuer einen
# gezielten Probelauf auf einem feat-Branch (den grossen Lauf macht die Anfrage nach main); main, Tags und Anfragen nach main fragen
# nicht, sie fahren immer alle.
# Aufruf: .\scripts\ci_affected_suites.ps1 -Base origin/main   [-Changed a,b]  (-Changed statt git, fuer den Selbsttest)
#         -GitDir <repo>: Diff aus einem anderen Repo (Selbsttest des Git-Wegs); Zuordnung und Suiten bleiben die dieses Repos.
# Ausgabe eine Zeile: 'ALL' (alle Suiten), 'NONE' (keine) oder die Suiten-Namen fuer run_free_gates.ps1 -Suites (Grundnamen, Komma).
# Exit 0; ein Fehler (Base unbekannt) wirft -- der Plan-Job faehrt dann alles.
param([string]$Base, [string[]]$Changed, [string]$GitDir)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Root = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $Root 'scripts/lib/ci_suite_paths.ps1')
. (Join-Path $Root 'scripts/lib/git_names.ps1')

if ($PSBoundParameters.ContainsKey('Changed')) {
    # Nur die Liste des Selbsttests teilt an Kommas; Namen aus git kommen woertlich (ein Komma gehoert zum Namen).
    $Changed = @($Changed | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
} else {
    if (-not $Base) { throw '-Base <ref> oder -Changed angeben.' }
    $repo = if ($GitDir) { $GitDir } else { $Root }
    $mb = (git -C $repo merge-base HEAD $Base).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $mb) { throw "Kein gemeinsamer Vorfahr mit $Base." }
    Push-Location -LiteralPath $repo
    # Ohne @(): Die Funktion gibt ihr Feld mit 'return ,' zurueck; @() machte ein Feld mit einem Feld daraus, und [string[]] fuegte alle
    # Namen mit Leerzeichen zu einem (eine Doku-Datei vorn machte NONE). Selbsttest: scripts/dev/ci_suite_paths_lint_test.ps1 (Git-Weg).
    try { $Changed = ConvertTo-CiChangedFiles (Get-GitDiffNameBytes @($mb, 'HEAD')) } finally { Pop-Location }
}
$r = Get-CiAffectedSuites (Read-CiSuitePaths $Root) (Get-CiSuiteScripts $Root) $Changed
if ($r -eq 'ALL') { 'ALL' } elseif (-not @($r).Count) { 'NONE' } else { @($r) -join ',' }
exit 0
