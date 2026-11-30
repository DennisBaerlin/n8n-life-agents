#Requires -Version 5.1
# release_ready.ps1 -- Release-bereit-Waechter: Ist seit dem letzten Tag Nutzer-Sichtbares auf dem Integrations-Branch, alles davon
# vom Owner abgenommen (Vermerk abnahme) und sind ci, free-gates und genericity auf dessen Kopf gruen, sagt er
# "Release bereit: <Umfang> - dem Owner rc vorschlagen", bis ein neuer Tag existiert. Unterbau-Aenderungen loesen ihn nie aus und
# halten ihn nie auf (Urteil: scripts/lib/release_ready.ps1, Pfadliste Test-UiSurfacePath wie die Abnahme-Sperre).
# -Hook: Einblendung in der Leit-Session bei jedem Zug (UserPromptSubmit), still in jeder anderen Session, bei "nicht bereit" und
# bei Fehlern; das Ergebnis haelt -MaxAgeMin Minuten in .local/release_ready_cache.json (Haupt-Checkout), danach neu mit git fetch.
#
# Usage:  .\scripts\dev\release_ready.ps1 [-Integ origin/integ/<name>] [-NoFetch]
#         .\scripts\dev\release_ready.ps1 -Hook [-MaxAgeMin 10]
# Exit (ohne -Hook): 0 bereit, 1 nicht bereit (Gruende in der Ausgabe), 2 nicht entschieden (kein Integrations-Branch, kein Tag,
# GitHub nicht abrufbar). Test: scripts/dev/release_ready_test.ps1.
param([switch]$Hook, [string]$Integ, [switch]$NoFetch, [int]$MaxAgeMin = 10)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\release_ready.ps1')
. (Join-Path $PSScriptRoot '..\lib\ci_wait.ps1')
. (Join-Path $PSScriptRoot '..\lib\github_runs.ps1')

$u8 = [System.Text.UTF8Encoding]::new($false)
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$mainRoot = Get-OwnerMainRoot $repo
if (-not $mainRoot) { $mainRoot = $repo }

function Invoke-Git([string[]]$GitArgs) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $o = (& git -C $repo @GitArgs 2>$null); if ($LASTEXITCODE -ne 0) { return $null }; return $o } finally { $ErrorActionPreference = $prev }
}

# Rueckgabe: @{ Decided; Ready; Line; Reasons }.
function Get-CurrentReadiness {
    if (-not $NoFetch) { Invoke-Git @('fetch', '--quiet', '--tags', 'origin') | Out-Null }
    $ref = $Integ
    if (-not $ref) {
        $ref = Invoke-Git @('for-each-ref', '--sort=-committerdate', '--count=1', '--format=%(refname:short)', 'refs/remotes/origin/integ/')
        if ($ref) { $ref = ([string]$ref).Trim() }
    }
    if (-not $ref) { return @{ Decided = $false; Reasons = @('kein Integrations-Branch origin/integ/* gefunden') } }
    $tip = Invoke-Git @('rev-parse', '--verify', '--quiet', "$ref^{commit}")
    $tag = Invoke-Git @('for-each-ref', '--sort=-creatordate', '--count=1', '--format=%(refname:short)', 'refs/tags/v*')
    if (-not $tip -or -not $tag) { return @{ Decided = $false; Reasons = @("Stand $ref oder letzter Tag unbekannt") } }
    $tip = ([string]$tip).Trim(); $tag = ([string]$tag).Trim()

    $lines = @(Invoke-Git @('rev-list', '--first-parent', '--parents', "$tag..$tip"))
    $subject = { param($rev) Invoke-Git @('log', '-1', '--format=%s', $rev) }
    $changed = { param($base, $rev) @(Invoke-Git @('diff', '--name-only', "$base...$rev")) }
    $commitFiles = { param($rev) @(Invoke-Git @('diff-tree', '--no-commit-id', '--name-only', '-r', '--root', $rev)) }
    $items = Get-ReleaseItems $lines $subject $changed $commitFiles

    $verdicts = @{}
    try {
        $runs = @(Get-WorkflowRuns "per_page=100&head_sha=$tip")
        foreach ($w in $script:ReleaseReadyWorkflows) { $verdicts[$w] = (Get-CiWaitVerdict -Runs $runs -Workflow $w -Sha $tip).verdict }
    } catch { return @{ Decided = $false; Reasons = @("GitHub nicht abrufbar: $($_.Exception.Message)") } }

    $root = $mainRoot
    $has = { param($art, $r) Test-OwnerVermerk $root $art $r }.GetNewClosure()
    $res = Get-ReleaseReadiness $items $verdicts $has "$tag ($ref)"
    return @{ Decided = $true; Ready = $res.Ready; Line = $res.Line; Reasons = @($res.Reasons) }
}

if ($Hook) {
    try {
        $lead = Read-FirstLine (Join-Path $mainRoot '.claude\lead_session.txt')
        if (-not $lead -or -not $env:CLAUDE_CODE_HOST_SESSION_ID -or $lead -ne $env:CLAUDE_CODE_HOST_SESSION_ID) { exit 0 }
        $cache = Join-Path $mainRoot '.local\release_ready_cache.json'
        $line = $null; $fresh = $false
        if (Test-Path -LiteralPath $cache) {
            $c = [System.IO.File]::ReadAllText($cache, $u8) | ConvertFrom-Json
            if (([datetime]::UtcNow - [datetime]::Parse([string]$c.at).ToUniversalTime()).TotalMinutes -lt $MaxAgeMin) { $fresh = $true; $line = [string]$c.line }
        }
        if (-not $fresh) {
            $r = Get-CurrentReadiness
            $line = if ($r.Decided -and $r.Ready) { $r.Line } else { '' }
            $null = New-Item -ItemType Directory -Force (Split-Path -Parent $cache)
            [System.IO.File]::WriteAllText($cache, (@{ at = [datetime]::UtcNow.ToString('o'); line = $line } | ConvertTo-Json -Compress), $u8)
        }
        if ($line) {
            @{ hookSpecificOutput = @{ hookEventName = 'UserPromptSubmit'; additionalContext = $line } } | ConvertTo-Json -Compress -Depth 4
        }
    } catch { }
    exit 0
}

$r = Get-CurrentReadiness
if (-not $r.Decided) { Write-Host "NICHT ENTSCHIEDEN: $($r.Reasons -join '; ')" -ForegroundColor Yellow; exit 2 }
if ($r.Ready) { Write-Host $r.Line -ForegroundColor Green; exit 0 }
Write-Host 'Nicht release-bereit:'
foreach ($x in $r.Reasons) { Write-Host "  - $x" }
exit 1
