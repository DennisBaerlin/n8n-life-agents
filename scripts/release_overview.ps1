#Requires -Version 7.6
# release_overview.ps1 -- Job overview in .github/workflows/version.yml: prueft vor dem Klick des Owners, ob aus diesem Stand eine
# Version werden darf, und schreibt die Uebersicht auf die Lauf-Seite.
#   1. Eingabe: Version im Format von scripts/lib/release_tag.ps1, Eingabe "Vorab" passt zur Form; die Marke gibt es noch nicht.
#   2. Stand: -Sha ist der Kopf von main auf GitHub.
#   3. Versions-Text docs/releases/<version>.md besteht scripts/release_notes_check.ps1 (wird die Nachricht der Marke).
#   4. Pflicht-Laeufe: ci, free-gates und genericity je ein voller gruener Lauf auf diesem Stand oder einem Commit mit demselben Baum
#      (Get-ReleaseVerdicts in scripts/lib/ci_wait.ps1, dieselbe Rechnung wie scripts/dev/release_ready.ps1). Urteile:
#      scripts/lib/release_overview.ps1.
#   5. Bezahlte Tests: Die Zusammenfassung zeigt je Suite den letzten Lauf aus docs/releases/<version>.paid.json. Die Datei ist eine
#      Angabe vom Rechner (GitHub sieht dessen Listen nicht); fehlt sie, sagt die Seite das, gesperrt wird nicht.
# Aufruf (nur in GitHub Actions, GITHUB_TOKEN mit actions: read, GITHUB_REPOSITORY):
#   ./scripts/release_overview.ps1 -Version v0.58.0 -Prerelease false -Sha <commit> [-Summary <datei>]
# Exit 0 = freigabefaehig, 1 = nicht (Gruende in der Ausgabe und in der Zusammenfassung).
# Am Rechner, vor der Anfrage mit dem Text der Version: sammelt aus .local/llm_cost_log.jsonl aller Arbeitsordner und schreibt
# docs/releases/<version>.paid.json (je Suite nur das Datum) in diesen Ordner; die Datei kommt in derselben Anfrage nach main wie
# <version>.md. Eine vorhandene Datei behaelt je Suite den spaeteren Tag. scripts/release_notes_check.ps1 ruft diesen Weg beim
# Pruefen des Versions-Texts selbst.
#   .\scripts\release_overview.ps1 -Version v0.58.0 -RecordPaidRuns
# Exit 0 = geschrieben, 1 = nichts geschrieben (keine Liste, ungueltige oder schon veroeffentlichte Version, vorhandene Datei
# nicht lesbar).
[CmdletBinding(DefaultParameterSetName = 'Check')]
param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory, ParameterSetName = 'Check')][string]$Prerelease,
    [Parameter(Mandatory, ParameterSetName = 'Check')][string]$Sha,
    [Parameter(ParameterSetName = 'Check')][string]$Summary,
    [Parameter(Mandatory, ParameterSetName = 'Record')][switch]$RecordPaidRuns
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib/release_overview.ps1')
$paidFile = Join-Path $RepoRoot 'docs/releases' "$Version.paid.json"

if ($RecordPaidRuns) {
    $null = Get-ReleaseTagKind $Version   # wirft bei falscher Form, bevor sie zum Dateinamen wird
    # Eine Datei zu einer veroeffentlichten Version truege spaetere Laeufe.
    & git -C $RepoRoot rev-parse -q --verify "refs/tags/$Version" *> $null
    if ($LASTEXITCODE -eq 0) {
        [Console]::Error.WriteLine("Die Version $Version gibt es schon; nichts geschrieben.")
        exit 1
    }
    # Jeder Lauf schreibt in den Ordner, aus dem er startete.
    $folders = @(& git -C $RepoRoot worktree list --porcelain | Where-Object { $_ -like 'worktree *' } | ForEach-Object { $_.Substring(9) })
    $logs = @($folders | ForEach-Object { Join-Path $_ '.local/llm_cost_log.jsonl' } | Where-Object { Test-Path -LiteralPath $_ })
    if (-not $logs.Count) {
        [Console]::Error.WriteLine('Keine Liste bezahlter Läufe gefunden (.local/llm_cost_log.jsonl in keinem Arbeitsordner); nichts geschrieben.')
        exit 1
    }
    $record = New-PaidRunRecord @($logs | ForEach-Object { [System.IO.File]::ReadAllLines($_) }) (Get-Date)
    $old = Read-PaidRunRecord $paidFile
    if ($old.State -eq 'unreadable') {
        [Console]::Error.WriteLine("Die vorhandene Datei $paidFile ist nicht lesbar; erst reparieren oder entfernen, nichts geschrieben.")
        exit 1
    }
    if ($old.State -eq 'ok') { $record = Merge-PaidRunRecord $record $old.Record }
    New-Item -ItemType Directory -Force (Split-Path $paidFile) | Out-Null
    [System.IO.File]::WriteAllText($paidFile, ((ConvertTo-Json $record -Depth 5) + "`n").Replace("`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
    Write-Host (Format-PaidRunSection (Read-PaidRunRecord $paidFile) $Version)
    Write-Host "`nGeschrieben: $paidFile (in derselben Anfrage nach main wie docs/releases/$Version.md)."
    exit 0
}

. (Join-Path $PSScriptRoot 'lib/github_runs.ps1')
$problems = @(Get-VersionInputProblems $Version $Prerelease)
$rows = @()
if (-not $problems.Count) {
    & git -C $RepoRoot rev-parse -q --verify "refs/tags/$Version" *> $null
    $tagExists = ($LASTEXITCODE -eq 0)
    $head = ([string](& git -C $RepoRoot ls-remote "https://github.com/$env:GITHUB_REPOSITORY.git" refs/heads/main) -split "`t")[0]
    $notes = Join-Path $RepoRoot 'docs/releases' "$Version.md"
    $notesExist = Test-Path -LiteralPath $notes
    $problems += @(Get-ReleaseStateProblems $Version $Sha $head $tagExists $notesExist)
    if ($notesExist) {
        & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'release_notes_check.ps1') -File $notes -NoRecord
        if ($LASTEXITCODE -ne 0) { $problems += "Der Text der Version (docs/releases/$Version.md) passt nicht zur Regel der Update-Karte (Einzelheiten im Protokoll des Jobs)." }
    }
    $tree = ([string](& git -C $RepoRoot rev-parse "$Sha^{tree}")).Trim()
    # Laeufe des Commits und die juengsten der Workflows mit Pruef-Teil: dort stehen die Laeufe der Anfrage mit demselben Baum.
    $runs = @(Get-WorkflowRuns "per_page=100&head_sha=$Sha") + @($script:CiGateMarkerJob.Keys | ForEach-Object { Get-WorkflowRuns 'per_page=100' -Workflow "$_.yml" })
    $res = Get-ReleaseRunRows $runs $Sha $tree { param($id) Get-WorkflowRunJobs $id }
    $rows = @($res.Rows); $problems += @($res.Problems)
}

$paid = Read-PaidRunRecord $paidFile
if ($paid.State -ne 'ok') {
    # Der Befehl steht in der Warnung fuer Claude, nicht auf der Seite, die der Owner liest.
    Write-Host ("::warning::Angabe zu den bezahlten Tests fehlt oder ist nicht lesbar (docs/releases/$Version.paid.json). Claude erzeugt sie mit " +
        ".\scripts\release_overview.ps1 -Version $Version -RecordPaidRuns und bringt sie mit dem Text der Version nach main.")
}
$text = Format-ReleaseOverview $Version $Sha $rows $problems (Format-PaidRunSection $paid $Version)
Write-Host $text
if ($Summary) { Add-Content -LiteralPath $Summary -Value $text -Encoding utf8 }
if ($problems.Count) { foreach ($p in $problems) { Write-Host "::error::$p" }; exit 1 }
exit 0
