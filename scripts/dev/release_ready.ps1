#Requires -Version 7.6
# release_ready.ps1 -- Waechter der Leitung gegen Zurueckhalten (eingeblendet bei jedem Zug der Leit-Session):
#   Release bereit: Ist seit dem letzten Tag Nutzer-Sichtbares auf dem Integrations-Branch, jedes Stueck davon und der Kopf des
#     Stands vom Owner abgenommen (Vermerk abnahme) und sind ci, free-gates und genericity dort mit vollem Lauf gruen, sagt er "Release
#     bereit: <Umfang> - dem Owner das Release vorschlagen", bis ein neuer Tag existiert. Fehlt nur die Abnahme des Kopfs, sagt er
#     "Release fast bereit" und bittet um Vorher/Nachher des Gesamtstands. Unterbau-Aenderungen allein loesen ihn nie aus
#     (Urteil: scripts/lib/release_ready.ps1, Pfadliste Test-UiSurfacePath wie die Abnahme-Sperre).
#   Push-bereit: je lokalem Branch, dessen Kopf origin nicht kennt und dessen Datenschutz-Stempel fuer sein eigenes Ziel gilt
#     (scripts/privacy_outgoing.ps1 -Check), eine Zeile "Push-bereit, noch nicht auf origin: <branch> @ <hash>".
# -Hook: Einblendung (UserPromptSubmit) nur in der Leit-Session, still in jeder anderen und bei Fehlern. Zeigt den Stand aus
#   .local/release_ready_cache.json (Haupt-Checkout); ist er aelter als -MaxAgeMin, startet der Hook -Refresh im Hintergrund
#   (Stempel-Pruefung und GitHub-Abruf dauern Sekunden, der Zug wartet nicht darauf).
# -Refresh: rechnet neu (mit git fetch) und schreibt den Zwischenspeicher.
#
# Stand: der juengste origin/integ/*, der noch nicht in origin/main steckt, sonst origin/main (dort zaehlt die Abnahme des zweiten
#   Elters eines Merge-Kopfs, und fehlende Laeufe nennt er als Handstart scripts/dev/workflow_run.ps1).
# Usage:  .\scripts\dev\release_ready.ps1 [-Integ origin/integ/<name>] [-NoFetch]
#         .\scripts\dev\release_ready.ps1 -Hook [-MaxAgeMin 10]
# Exit (ohne -Hook/-Refresh): 0 release-bereit, 1 nicht (Gruende in der Ausgabe), 2 nicht entschieden (kein Tag,
# GitHub nicht abrufbar). Push-bereit-Zeilen stehen in jedem Fall in der Ausgabe. Test: scripts/dev/release_ready_test.ps1.
param([switch]$Hook, [switch]$Refresh, [string]$Integ, [switch]$NoFetch, [int]$MaxAgeMin = 10)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
# Hook: erst billig pruefen, ob dies die Leit-Session ist, bevor Bibliotheken laden (der Hook laeuft bei jedem Prompt jeder Session).
if ($Hook) {
    try {
        $gcd = (& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null)
        $lf = Join-Path (Split-Path -Parent ([string]$gcd).Trim()) '.claude\lead_session.txt'
        $leadId = if (Test-Path -LiteralPath $lf) { @([System.IO.File]::ReadAllLines($lf) | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0] } else { '' }
        if (-not $leadId -or $leadId -ne $env:CLAUDE_CODE_HOST_SESSION_ID) { exit 0 }
    } catch { exit 0 }
}
. (Join-Path $PSScriptRoot '..\lib\release_ready.ps1')
. (Join-Path $PSScriptRoot '..\lib\github_runs.ps1')

$u8 = [System.Text.UTF8Encoding]::new($false)
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$mainRoot = Get-OwnerMainRoot $repo
if (-not $mainRoot) { $mainRoot = $repo }
$cache = Join-Path $mainRoot '.local\release_ready_cache.json'
$refreshLock = Join-Path $mainRoot '.local\release_ready_refresh.lock'

function Invoke-Git([string[]]$GitArgs) {
    $o = (& git -C $repo @GitArgs 2>$null); if ($LASTEXITCODE -ne 0) { return $null }; return $o
}

# Rueckgabe: @{ Decided; Ready; Line; Reasons }.
function Get-CurrentReadiness {
    $ref = $Integ
    if (-not $ref) {
        $ref = Invoke-Git @('for-each-ref', '--sort=-committerdate', '--count=1', '--format=%(refname:short)', 'refs/remotes/origin/integ/')
        if ($ref) { $ref = ([string]$ref).Trim() }
        # Schon zusammengefuehrt (GitHub loescht den Zweig danach) oder keiner da: der Stand ist origin/main, von dort startet version.yml.
        if ($ref) { $null = Invoke-Git @('merge-base', '--is-ancestor', $ref, 'origin/main'); if ($LASTEXITCODE -eq 0) { $ref = $null } }
        if (-not $ref) { $ref = 'origin/main' }
    }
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

    $root = $mainRoot
    $tov = ${function:Test-OwnerVermerk}   # Verweis: ein GetNewClosure-Block saehe die Funktion dieses Skripts nicht
    # Auf main ist der Kopf der Merge-Commit der Anfrage; abgenommen wurde dessen zweiter Elter (der Kopf des Sammel-Zweigs).
    $tipAlt = if ($ref -eq 'origin/main') { ([string](Invoke-Git @('rev-parse', '--verify', '--quiet', "$tip^2"))).Trim() } else { '' }
    $has = { param($art, $r) (& $tov $root $art $r) -or ($tipAlt -and $art -eq 'abnahme' -and $r -eq $tip -and (& $tov $root $art $tipAlt)) }.GetNewClosure()
    $res = Get-ReleaseReadiness $items $verdicts $has "$tag ($ref)" $tip ($ref -replace '^origin/', '')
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

if ($Refresh) {
    try {
        $null = New-Item -ItemType Directory -Force (Split-Path -Parent $cache)
        [System.IO.File]::WriteAllText($refreshLock, "$PID", $u8)
        if (-not $NoFetch) { Invoke-Git @('fetch', '--quiet', '--tags', 'origin') | Out-Null }
        $r = Get-CurrentReadiness
        $lines = @()
        if ($r.Decided -and $r.Line) { $lines += $r.Line }
        $lines += @(Get-CurrentPushReady)
        [System.IO.File]::WriteAllText($cache, (@{ at = [datetime]::UtcNow.ToString('o'); lines = @($lines) } | ConvertTo-Json -Compress), $u8)
    } finally { Remove-Item -LiteralPath $refreshLock -Force -ErrorAction SilentlyContinue }
    exit 0
}

if ($Hook) {
    try {
        $lead = Read-FirstLine (Join-Path $mainRoot '.claude\lead_session.txt')
        if (-not $lead -or -not $env:CLAUDE_CODE_HOST_SESSION_ID -or $lead -ne $env:CLAUDE_CODE_HOST_SESSION_ID) { exit 0 }
        $lines = @(); $fresh = $false
        if (Test-Path -LiteralPath $cache) {
            $c = [System.IO.File]::ReadAllText($cache, $u8) | ConvertFrom-Json
            $lines = @($c.lines | Where-Object { $_ })
            $fresh = ([datetime]::UtcNow - [datetime]::Parse([string]$c.at).ToUniversalTime()).TotalMinutes -lt $MaxAgeMin
        }
        $running = (Test-Path -LiteralPath $refreshLock) -and (([datetime]::UtcNow - (Get-Item -LiteralPath $refreshLock).LastWriteTimeUtc).TotalMinutes -lt 5)
        if (-not $fresh -and -not $running) {
            Start-Process -FilePath (Get-Process -Id $PID).Path -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-Refresh') | Out-Null
        }
        # Sprint-Ende: bei jedem getippten Prompt frisch gerechnet (billig), nicht ueber den Zwischenspeicher.
        try { . (Join-Path $PSScriptRoot '..\lib\sprint_end_data.ps1'); $sn = Get-SprintEndNoticeLine $mainRoot $null; if ($sn) { $lines = @($sn) + $lines } } catch { }
        if ($lines.Count) {
            @{ hookSpecificOutput = @{ hookEventName = 'UserPromptSubmit'; additionalContext = ($lines -join "`n") } } | ConvertTo-Json -Compress -Depth 4
        }
    } catch { }
    exit 0
}

if (-not $NoFetch) { Invoke-Git @('fetch', '--quiet', '--tags', 'origin') | Out-Null }
foreach ($l in @(Get-CurrentPushReady)) { Write-Host $l -ForegroundColor Cyan }
$r = Get-CurrentReadiness
if (-not $r.Decided) { Write-Host "NICHT ENTSCHIEDEN: $($r.Reasons -join '; ')" -ForegroundColor Yellow; exit 2 }
if ($r.Ready) { Write-Host $r.Line -ForegroundColor Green; exit 0 }
Write-Host 'Nicht release-bereit:'
foreach ($x in $r.Reasons) { Write-Host "  - $x" }
exit 1
