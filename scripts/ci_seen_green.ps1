#Requires -Version 7.6
# ci_seen_green.ps1 -- Schritt des Jobs seen in free-gates.yml und genericity.yml (nur beim Push auf main): schreibt green=true nach
# GITHUB_OUTPUT, wenn dieser Stand (GITHUB_SHA oder ein Commit mit demselben Git-Baum, etwa die Anfrage nach main vor ihrem Merge-Commit)
# schon einen gruenen vollen Lauf des Workflows hat (Test-CiSeenGreen, scripts/lib/ci_wait.ps1); dann ueberspringen die Pruef-Jobs.
# Jeder Fehler (API, Token, Netz, Baum unlesbar) schreibt green=false: voller Lauf, nie rot, nie still uebersprungen.
# Aufruf (nur in GitHub Actions): ./scripts/ci_seen_green.ps1 -Workflow free-gates
# Voraussetzung: GITHUB_TOKEN mit actions: read, GITHUB_REPOSITORY, GITHUB_SHA, GITHUB_RUN_ID, GITHUB_OUTPUT. Exit immer 0.
param([Parameter(Mandatory)][string]$Workflow)
$ErrorActionPreference = 'Stop'
$line = 'green=false'
try {
    . (Join-Path $PSScriptRoot 'lib/ci_wait.ps1')
    . (Join-Path $PSScriptRoot 'lib/github_runs.ps1')
    $tree = "$(git -C $PSScriptRoot rev-parse "$env:GITHUB_SHA^{tree}")".Trim()
    if ($LASTEXITCODE -ne 0 -or $tree -notmatch '^[0-9a-f]{40,64}$') { throw "Baum von $env:GITHUB_SHA nicht lesbar" }
    # Juengste abgeschlossene Laeufe des Workflows: dort steht der Lauf der Anfrage mit gleichem Baum; dazu die des Commits selbst.
    $runs = @(Get-WorkflowRuns "per_page=100&head_sha=$env:GITHUB_SHA") + @(Get-WorkflowRuns 'per_page=100&status=completed' -Workflow "$Workflow.yml")
    if (Test-CiSeenGreen -Runs $runs -Workflow $Workflow -Sha $env:GITHUB_SHA -Tree $tree -OwnRunId ([long]$env:GITHUB_RUN_ID) -FetchJobs { param($id) Get-WorkflowRunJobs $id }) { $line = 'green=true' }
    Write-Host "Stand $env:GITHUB_SHA (Baum $tree), $Workflow schon gruen gesehen: $($line -eq 'green=true')"
} catch {
    Write-Host "::warning::Urteil nicht moeglich, voller Lauf: $($_.Exception.Message)"
    $line = 'green=false'
}
if ($env:GITHUB_OUTPUT) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value $line -Encoding utf8 }
exit 0
