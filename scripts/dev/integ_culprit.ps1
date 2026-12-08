#Requires -Version 7.6
# integ_culprit.ps1 -- Roter Lauf auf dem Sammel-Zweig: nennt je rotem Job die zusammengefuehrten Zweige, die in Frage kommen
# (Urteil scripts/lib/integ_culprit.ps1). free-gates-Suiten ueber config/ci_suite_paths.json, db-Jobs ueber eine feste Liste,
# genericity ueber ihren Pfad-Filter; jeder andere Job ist unklar. Nur Kandidaten: der Lauf ohne den Kandidaten bestaetigt.
# Kein eindeutiger Kandidat -> rote Jobs einmal wiederholen, dann halbieren (docs/reference/sessions.md *Release-Ablauf*).
# Zweige = zweite Eltern der Merges auf der ersten Eltern-Linie seit -Base (direkte Commits zaehlen als eigener Eintrag).
#
# Usage:  .\scripts\dev\integ_culprit.ps1 -Branch integ/s11g [-Base origin/main] [-NoFetch]
#         ... -RedJobs 'free-gates:db','genericity:compose-stack-cold (lan)'   rote Jobs von Hand statt von GitHub
# Voraussetzung: Netz zu api.github.com und Token im Git-Credential-Store (wie git push), ausser mit -RedJobs.
# Exit 0 = genau ein Kandidat, 1 = keiner eindeutig (wiederholen/halbieren), 2 = nicht pruefbar (Stand, GitHub), 3 = kein roter Job.
param([Parameter(Mandatory)][string]$Branch, [string]$Base = 'origin/main', [string[]]$RedJobs, [switch]$NoFetch)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $repo 'scripts/lib/ci_suite_paths.ps1')
. (Join-Path $repo 'scripts/lib/main_push.ps1')
. (Join-Path $repo 'scripts/lib/ci_wait.ps1')
. (Join-Path $repo 'scripts/lib/github_runs.ps1')
. (Join-Path $repo 'scripts/lib/integ_culprit.ps1')

function Stop-Undecided([string]$Why) { Write-Host "NICHT PRUEFBAR: $Why" -ForegroundColor Yellow; exit 2 }
function Invoke-Git([string[]]$GitArgs) {
    $o = @(& git -C $repo -c core.quotepath=off @GitArgs 2>$null); if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') scheiterte" }; return $o
}

if (-not $NoFetch) { & git -C $repo fetch --quiet origin 2>$null | Out-Null }
$ref = if ($Branch -match '^origin/') { $Branch } else { "origin/$Branch" }
try {
    $tip = ([string]@(Invoke-Git @('rev-parse', '--verify', "$ref^{commit}"))[0]).Trim()
    $items = @()
    foreach ($line in (Invoke-Git @('rev-list', '--first-parent', '--parents', "$Base..$tip"))) {
        $p = @(([string]$line).Trim() -split '\s+' | Where-Object { $_ })
        $subj = [string]@(Invoke-Git @('log', '-1', '--format=%s', $p[0]))[0]
        if ($p.Count -ge 3) {
            $label = if ($subj -match "^Merge (?:branch |remote-tracking branch )?'?([^'\s]+)'?") { $Matches[1] -replace '^origin/', '' } else { $subj }
            $items += [pscustomobject]@{ Label = $label; Files = @(Invoke-Git @('diff', '--name-only', '--no-renames', "$($p[1])...$($p[2])")) }
        } elseif ($p.Count -eq 2) {
            $items += [pscustomobject]@{ Label = "$($p[0].Substring(0, 8)) $subj"; Files = @(Invoke-Git @('diff-tree', '--no-commit-id', '--name-only', '-r', $p[0])) }
        }
    }
} catch { Stop-Undecided "Stand $ref gegen $Base nicht lesbar ($($_.Exception.Message))" }
if (-not $items.Count) { Stop-Undecided "keine Commits zwischen $Base und $ref" }

$jobs = @()
if ($RedJobs) {
    foreach ($j in ($RedJobs | ForEach-Object { $_ -split ',(?=[a-z-]+:)' })) {
        if ($j -notmatch '^([a-z-]+):(.+)$') { Stop-Undecided "-RedJobs '$j': Form <workflow>:<job>" }
        $jobs += [pscustomobject]@{ Workflow = $Matches[1]; Name = $Matches[2].Trim(); Run = $null }
    }
} else {
    try {
        $runs = @(Get-WorkflowRuns "per_page=100&head_sha=$tip")
        foreach ($wf in 'ci', 'free-gates', 'genericity') {
            $v = Get-CiWaitVerdict -Runs $runs -Workflow $wf -Sha $tip
            if ($v.verdict -ne 'red') { continue }
            foreach ($job in @(Get-WorkflowRunJobs ([long]$v.run.id))) {
                if ("$($job.conclusion)" -in @('failure', 'timed_out', 'cancelled')) { $jobs += [pscustomobject]@{ Workflow = $wf; Name = [string]$job.name; Run = [long]$v.run.id } }
            }
        }
    } catch { Stop-Undecided "GitHub nicht abrufbar ($($_.Exception.Message)); rote Jobs mit -RedJobs nennen" }
}
if (-not $jobs.Count) { Write-Host "Kein roter Job auf $ref ($($tip.Substring(0, 8)))." -ForegroundColor Green; exit 3 }

$gen = Get-WorkflowPushFilter ((Invoke-Git @('show', "${tip}:.github/workflows/genericity.yml")) -join "`n")
$results = Get-IntegCulprits $items $jobs (Read-CiSuitePaths $repo) (Get-CiSuiteScripts $repo) $gen
Write-Host "Sammel-Zweig $ref ($($tip.Substring(0, 8))), $($items.Count) Eintraege seit ${Base}:"
foreach ($r in $results) {
    $c = if ($r.Unclear) { 'unklar' } else { "Kandidaten: $(@($r.Candidates) -join ', ')" }
    Write-Host "  $($r.Workflow) / $($r.Name): $c"
}
$culprit = Get-IntegCulpritVerdict $results
if ($culprit) {
    Write-Host "Wahrscheinlich: $culprit. Zurueck an seine Session; neuer Sammel-Zweig ohne ihn (gleiche Hashes, Owner-Ja gilt weiter)." -ForegroundColor Cyan
    exit 0
}
$ids = @($jobs | Where-Object { $_.Run } | ForEach-Object { $_.Run } | Select-Object -Unique)
$rerun = if ($ids.Count) { ($ids | ForEach-Object { "gh run rerun $_ --failed" }) -join '; ' } else { 'gh run rerun <run-id> --failed' }
Write-Host "Kein eindeutiger Kandidat: erst die roten Jobs einmal wiederholen ($rerun), bleibt es rot, halbieren (neuer Sammel-Zweig mit der Haelfte der Zweige)." -ForegroundColor Yellow
exit 1
