#Requires -Version 7.6
# release_overview.ps1 -- Job uebersicht in .github/workflows/version.yml: prueft vor dem Klick des Owners, ob aus diesem Stand eine
# Version werden darf, und schreibt die Uebersicht auf die Lauf-Seite.
#   1. Eingabe: Version im Format von scripts/lib/release_tag.ps1, Eingabe "Vorab" passt zur Form; die Marke gibt es noch nicht.
#   2. Stand: -Sha ist der Kopf von main auf GitHub.
#   3. Versions-Text docs/releases/<version>.md besteht scripts/release_notes_check.ps1 (wird die Nachricht der Marke).
#   4. Pflicht-Laeufe: ci, free-gates und genericity je ein voller gruener Lauf auf diesem Stand oder einem Commit mit demselben Baum
#      (Get-ReleaseVerdicts in scripts/lib/ci_wait.ps1, dieselbe Rechnung wie scripts/dev/release_ready.ps1). Urteile:
#      scripts/lib/release_overview.ps1.
# Aufruf (nur in GitHub Actions, GITHUB_TOKEN mit actions: read, GITHUB_REPOSITORY):
#   ./scripts/release_overview.ps1 -Version v0.58.0 -Prerelease false -Sha <commit> [-Summary <datei>]
# Exit 0 = freigabefaehig, 1 = nicht (Gruende in der Ausgabe und in der Zusammenfassung).
param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$Prerelease,
    [Parameter(Mandatory)][string]$Sha,
    [string]$Summary
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib/release_overview.ps1')
. (Join-Path $PSScriptRoot 'lib/github_runs.ps1')

$problems = @(Get-VersionInputProblems $Version $Prerelease)
$rows = @()
if (-not $problems.Count) {
    & git -C $RepoRoot rev-parse -q --verify "refs/tags/$Version" *> $null
    $tagExists = ($LASTEXITCODE -eq 0)
    $head = ([string](& git -C $RepoRoot ls-remote "https://github.com/$env:GITHUB_REPOSITORY.git" refs/heads/main) -split "`t")[0]
    $notes = Join-Path $RepoRoot 'docs/releases' "$Version.md"
    $notesExist = Test-Path -LiteralPath $notes
    $problems += @(Get-ReleaseStandProblems $Version $Sha $head $tagExists $notesExist)
    if ($notesExist) {
        & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'release_notes_check.ps1') -File $notes
        if ($LASTEXITCODE -ne 0) { $problems += "Der Text der Version (docs/releases/$Version.md) passt nicht zur Regel der Update-Karte (Einzelheiten im Protokoll des Jobs)." }
    }
    $tree = ([string](& git -C $RepoRoot rev-parse "$Sha^{tree}")).Trim()
    # Laeufe des Commits und die juengsten der Workflows mit Pruef-Teil: dort stehen die Laeufe der Anfrage mit demselben Baum.
    $runs = @(Get-WorkflowRuns "per_page=100&head_sha=$Sha") + @($script:CiGateMarkerJob.Keys | ForEach-Object { Get-WorkflowRuns 'per_page=100' -Workflow "$_.yml" })
    $res = Get-ReleaseRunRows $runs $Sha $tree { param($id) Get-WorkflowRunJobs $id }
    $rows = @($res.Rows); $problems += @($res.Problems)
}

# Bezahlte Tests gehen erst mit Paket D2 in die Uebersicht ein (config/process.json release.2).
$text = Format-ReleaseOverview $Version $Sha $rows $problems 'Bezahlte Tests gehören nicht zu dieser Prüfung (sie kommen mit Paket D2).'
Write-Host $text
if ($Summary) { Add-Content -LiteralPath $Summary -Value $text -Encoding utf8 }
if ($problems.Count) { foreach ($p in $problems) { Write-Host "::error::$p" }; exit 1 }
exit 0
