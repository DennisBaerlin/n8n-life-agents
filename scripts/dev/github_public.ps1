#Requires -Version 7.6
# github_public.ps1 -- liest die oeffentliche REST-Schnittstelle dieses Repos ohne Anmeldung (Baustein scripts/lib/github_public.ps1) und gibt
# das JSON aus: der Weg fuer Skills und pruefende Sessions, wo frueher `gh release/pr/issue list` stand. Nur lesen, nur Veroeffentlichtes
# (Pfad-Liste im Baustein: releases, issues, pulls, commits/<sha>(/check-runs), actions/runs(/jobs), git/ref); Job-Protokolle gehen nicht
# anonym, dafuer workflow_run.ps1 -LogFailed. Grenze ohne Anmeldung: 60 Abrufe je Stunde; sinkt der Rest unter 10, steht eine Warnung dabei.
# -All blaettert (per_page=100 haengt das Skript selbst an) und meldet Exit 1, wenn die Liste nicht vollstaendig zu lesen war.
# Usage:
#   .\scripts\dev\github_public.ps1 -Path releases -All -OutFile $env:TEMP\releases.json
#   .\scripts\dev\github_public.ps1 -Path 'issues?state=all&since=2026-12-01T00:00:00Z' -All
#   .\scripts\dev\github_public.ps1 -Path pulls/10/reviews -All
#   .\scripts\dev\github_public.ps1 -Path 'commits/<sha>/check-runs'
#   -Slug <owner/repo>, -Rest { param($Uri) ... } nur fuer den Test (scripts/dev/github_public_test.ps1).
# Exit-Code: 0 gelesen; 1 GitHub antwortet nicht oder nicht vollstaendig (Meldung nennt den Status); 2 Pfad nicht in der Liste.
param(
    [Parameter(Mandatory)][string]$Path,
    [switch]$All,
    [string]$OutFile,
    [string]$Slug,
    [scriptblock]$Rest
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\github_public.ps1')

if (-not (Test-GitHubPublicPath $Path)) {
    Write-Host "  [FAIL] Pfad '$Path' ist nicht in der Liste der anonym lesbaren Adressen (scripts/lib/github_public.ps1)." -ForegroundColor Red
    exit 2
}
if (-not $Slug) { $Slug = Get-GitHubRepoSlug $PSScriptRoot }
$r = if ($All) { Invoke-GitHubPublicAll $Path -Slug $Slug -Rest $Rest } else { Invoke-GitHubPublic $Path -Slug $Slug -Rest $Rest }
if (-not $r.Ok) {
    Write-Host "  [FAIL] $Path nicht gelesen: $(if ($r.Reason) { $r.Reason } else { "HTTP $($r.Status)" })$(if ($r.Status -in 403, 429) { ' (anonyme Grenze erreicht? In einer Stunde erneut)' })." -ForegroundColor Red
    exit 1
}
$json = ConvertTo-Json -InputObject $r.Data -Depth 20
if ($OutFile) { [System.IO.File]::WriteAllText($OutFile, $json, [System.Text.UTF8Encoding]::new($false)); Write-Host "  [OK] $Path -> $OutFile" -ForegroundColor Green }
else { Write-Output $json }
if ($r.Remaining -ge 0 -and $r.Remaining -lt 10) { Write-Host "  [WARN] noch $($r.Remaining) anonyme Abrufe in dieser Stunde." -ForegroundColor Yellow }
exit 0
