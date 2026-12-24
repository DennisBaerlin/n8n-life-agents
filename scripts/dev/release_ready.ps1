#Requires -Version 7.6
# release_ready.ps1 -- sagt, ob ein Release bereit ist und welche Zweige noch hochzuladen sind:
#   Release bereit: Ist seit dem letzten Tag Nutzer-Sichtbares auf main, hat jedes Stueck davon das Ja des Owners am Kopf seiner
#     Anfrage nach main (Abruf ueber Claudes App-Kennung: commits/<commit>/pulls, pulls/<n>/reviews) und sind ci, free-gates und
#     genericity dort mit vollem Lauf gruen, sagt er "Release bereit: <Umfang> - dem Owner das Release vorschlagen, mit Vorher/Nachher
#     des Gesamtstands auf derselben Karte", bis ein neuer Tag existiert. Unterbau-Aenderungen allein loesen ihn nie aus
#     (Urteil: scripts/lib/release_ready.ps1, Pfadliste Test-UiSurfacePath).
#   Push-bereit: je lokalem Branch, dessen Kopf origin nicht kennt und dessen Datenschutz-Stempel fuer sein eigenes Ziel gilt
#     (scripts/privacy_outgoing.ps1 -Check), eine Zeile "Push-bereit, noch nicht auf origin: <branch> @ <hash>".
# Stand: origin/main (fehlende Laeufe nennt er als Handstart scripts/dev/workflow_run.ps1).
# Usage:  .\scripts\dev\release_ready.ps1 [-NoFetch]
# Exit: 0 release-bereit, 1 nicht (Gruende in der Ausgabe), 2 nicht entschieden (kein Tag,
# GitHub nicht abrufbar). Push-bereit-Zeilen stehen in jedem Fall in der Ausgabe. Test: scripts/dev/release_ready_test.ps1.
param([switch]$NoFetch)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\release_ready.ps1')
. (Join-Path $PSScriptRoot '..\lib\github_runs.ps1')
. (Join-Path $PSScriptRoot '..\lib\github_app_cli.ps1')

$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

function Invoke-Git([string[]]$GitArgs) {
    $o = (& git -C $repo @GitArgs 2>$null); if ($LASTEXITCODE -ne 0) { return $null }; return $o
}

# GET ueber Claudes App-Kennung; wirft mit Pfad und Status, nie mit der GitHub-Meldung (sie kann Kopfzeilen tragen).
$script:ghSlug = ''; $script:ghToken = ''
function Get-ReleaseApi([string]$Path) {
    if (-not $script:ghToken) {
        try { $script:ghSlug = Get-GitHubRepoSlug $repo; $script:ghToken = Get-CliGitHubAppToken $script:ghSlug '' '' }
        catch { throw 'kein Zugang ueber Claudes App-Kennung (Repo-Name oder Token nicht lesbar)' }
    }
    try { return (& $script:GitHubAppCliRest 'GET' "https://api.github.com/repos/$($script:ghSlug)/$Path" $script:ghToken $null) }
    catch {
        $code = Get-CliHttpStatus $_
        throw "GitHub liefert $($Path -replace '\?.*$', '') nicht$(if ($code) { " (HTTP $code)" } else { ' (keine Antwort)' })"
    }
}
function Get-ReleaseApiPages([string]$Path) {
    $all = [System.Collections.Generic.List[object]]::new()
    for ($page = 1; $page -le 10; $page++) {
        $items = @((Get-ReleaseApi "${Path}?per_page=100&page=$page") | ForEach-Object { $_ })
        foreach ($i in $items) { $all.Add($i) }
        if ($items.Count -lt 100) { break }
    }
    return , $all.ToArray()
}

# Rueckgabe: @{ Decided; Ready; Line; Reasons }.
function Get-CurrentReadiness {
    $ref = 'origin/main'   # von dort startet version.yml
    $tip = Invoke-Git @('rev-parse', '--verify', '--quiet', "$ref^{commit}")
    $tag = Invoke-Git @('for-each-ref', '--sort=-creatordate', '--count=1', '--format=%(refname:short)', 'refs/tags/v*')
    if (-not $tip -or -not $tag) { return @{ Decided = $false; Reasons = @("Stand $ref oder letzter Tag unbekannt") } }
    $tip = ([string]$tip).Trim(); $tag = ([string]$tag).Trim()

    $lines = @(Invoke-Git @('rev-list', '--first-parent', '--parents', "$tag..$tip"))
    $subject = { param($rev) Invoke-Git @('log', '-1', '--format=%s', $rev) }
    $changed = { param($base, $rev) @(Invoke-Git @('diff', '--name-only', "$base...$rev")) }
    $commitFiles = { param($rev) @(Invoke-Git @('diff-tree', '--no-commit-id', '--name-only', '-r', '--root', $rev)) }
    $items = Get-ReleaseItems $lines $subject $changed $commitFiles

    $tree = ([string](Invoke-Git @('rev-parse', '--verify', '--quiet', "$tip^{tree}"))).Trim()
    try {
        # Dazu die juengsten Laeufe der grossen Workflows: Dort steht der Handstart auf main mit demselben Baum.
        $runs = @(Get-WorkflowRuns "per_page=100&head_sha=$tip") + @($script:CiGateMarkerJob.Keys | ForEach-Object { Get-WorkflowRuns 'per_page=100' -Workflow "$_.yml" })
        $full = Get-ReleaseVerdicts $runs $tip $tree { param($id) Get-WorkflowRunJobs $id }
        $verdicts = @{}; foreach ($k in $full.Keys) { $verdicts[$k] = "$($full[$k].verdict)" }
    } catch { return @{ Decided = $false; Reasons = @("GitHub nicht abrufbar: $($_.Exception.Message)") } }

    # Abgenommen wird mit dem Ja des Owners (Besitzer des Repos) am Kopf der Anfrage, die den Commit nach main brachte.
    try { $script:releaseOwner = (Get-GitHubRepoSlug $repo).Split('/')[0] } catch { return @{ Decided = $false; Reasons = @("Repo-Name nicht lesbar: $($_.Exception.Message)") } }
    $has = { param($item) Get-ReleaseApprovalState $item @(Get-ReleaseApiPages "commits/$($item.Commit)/pulls") { param($n) Get-ReleaseApiPages "pulls/$n/reviews" } $script:releaseOwner }
    $res = Get-ReleaseReadiness $items $verdicts $has "$tag ($ref)"
    return @{ Decided = $true; Ready = $res.Ready; Line = $res.Line; Reasons = @($res.Reasons) }
}

function Get-CurrentPushReady {
    $branches = @(Invoke-Git @('for-each-ref', '--format=%(refname:short) %(objectname)', 'refs/heads/') | ForEach-Object {
            $p = ([string]$_).Trim() -split ' '
            if ($p.Count -eq 2) { @{ Name = $p[0]; Head = $p[1] } }
        })
    $unknown = { param($h) [bool](Invoke-Git @('rev-list', '-1', $h, '--not', '--remotes=origin')) }
    $outgoing = Join-Path $PSScriptRoot '..\privacy_outgoing.ps1'
    $exe = (Get-Process -Id $PID).Path
    $stamped = {
        param($name)
        & $exe -NoProfile -ExecutionPolicy Bypass -File $outgoing -Check -Ref $name -Remote origin -DestRef $name *> $null; return ($LASTEXITCODE -eq 0)
    }.GetNewClosure()
    return @(Get-PushReadyLines $branches $unknown $stamped)
}

if (-not $NoFetch) { Invoke-Git @('fetch', '--quiet', '--tags', 'origin') | Out-Null }
foreach ($l in @(Get-CurrentPushReady)) { Write-Host $l -ForegroundColor Cyan }
$r = Get-CurrentReadiness
if (-not $r.Decided) { Write-Host "NICHT ENTSCHIEDEN: $($r.Reasons -join '; ')" -ForegroundColor Yellow; exit 2 }
if ($r.Ready) { Write-Host $r.Line -ForegroundColor Green; exit 0 }
Write-Host 'Nicht release-bereit:'
foreach ($x in $r.Reasons) { Write-Host "  - $x" }
exit 1
