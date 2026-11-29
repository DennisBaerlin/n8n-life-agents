#Requires -Version 5.1
# ci_job_budget.ps1 -- Waechter "Jobs bleiben klein": Schluss-Job jedes GitHub-Workflows (needs: alle, if: always()). Liest die
# Dauer jedes abgeschlossenen Jobs des eigenen Laufs und meldet Jobs ueber -WarnMin als Warnung (Annotation + Zusammenfassung),
# ueber -FailMin rot. Ein Job, der allein lange laeuft, bestimmt die Wanduhr des ganzen Laufs: dann teilen (Matrix-Stuecke,
# Fall-Shards) statt warten. Trend gegen den Median der Vorlaeufe: scripts/dev/gate_timing_report.ps1 (braucht die Vorgeschichte).
# Grenzen (Owner-Entscheid): Warnung ab 5 Min je Job (Ziel), rot ab 10 Min (doppeltes Ziel: Runner schwanken um ~20 %, eine harte
# 5-Min-Grenze wackelte). Die Stuecke von free-gates haelt run_free_gates.ps1 statisch klein (Summe der Richtwerte Min).
# Usage (CI):  pwsh -File scripts/ci_job_budget.ps1 -Self job-budget       # GITHUB_RUN_ID, GITHUB_REPOSITORY, GITHUB_TOKEN
#        lokal: .\scripts\ci_job_budget.ps1 -RunId 46289781028             # Token aus dem Git-Credential-Store
# Exit-Code: 0 = kein Job ueber -FailMin, 1 = mindestens einer (oder Abruf gescheitert).
param(
    [long]$RunId,
    [double]$WarnMin = 5,
    [double]$FailMin = 10,
    [string[]]$Self = @()
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'lib\github_runs.ps1')
. (Join-Path $PSScriptRoot 'lib\gate_timing.ps1')

if (-not $RunId) { $RunId = [long]$env:GITHUB_RUN_ID }
if (-not $RunId) { throw 'ci_job_budget: -RunId fehlt (oder GITHUB_RUN_ID)' }
$run = Invoke-GitHubRepoApi "actions/runs/$RunId"
$timing = Get-GateRunTiming -Run $run -Jobs @(Get-WorkflowRunJobs $RunId)
$v = Get-GateBudgetVerdict -Timing $timing -WarnMin $WarnMin -FailMin $FailMin -ExcludeJob $Self

$gha = $env:GITHUB_ACTIONS -eq 'true'
$lines = @("### Job-Budget: Warnung ab $WarnMin Min, rot ab $FailMin Min", '', '| Job | Minuten | Urteil |', '|---|---|---|')
foreach ($j in $v.Fail) {
    $msg = "Job '$($j.Name)' lief {0:N1} Min (rot ab $FailMin): teilen statt warten" -f ($j.Sec / 60)
    if ($gha) { Write-Host "::error title=Job-Budget::$msg" } else { Write-Host "  [FAIL] $msg" -ForegroundColor Red }
    $lines += '| {0} | {1:N1} | rot |' -f $j.Name, ($j.Sec / 60)
}
foreach ($j in $v.Warn) {
    $msg = "Job '$($j.Name)' lief {0:N1} Min (Ziel $WarnMin)" -f ($j.Sec / 60)
    if ($gha) { Write-Host "::warning title=Job-Budget::$msg" } else { Write-Host "  [WARN] $msg" -ForegroundColor Yellow }
    $lines += '| {0} | {1:N1} | Warnung |' -f $j.Name, ($j.Sec / 60)
}
if (-not ($v.Fail.Count + $v.Warn.Count)) { $lines += '| (alle) | | im Rahmen |' }
if ($env:GITHUB_STEP_SUMMARY) { [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, ($lines -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false))) }
Write-Host ("ci_job_budget: {0} Jobs geprueft, {1} rot, {2} Warnung" -f @($timing.Jobs).Count, $v.Fail.Count, $v.Warn.Count)
exit ([int]($v.Fail.Count -gt 0))
