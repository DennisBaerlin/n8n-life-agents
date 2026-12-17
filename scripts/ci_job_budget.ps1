#Requires -Version 7.6
# ci_job_budget.ps1 -- Waechter "Jobs bleiben klein": Schluss-Job jedes GitHub-Workflows (needs: alle, if: always()). Liest die
# Dauer jedes abgeschlossenen Jobs des eigenen Laufs und meldet Jobs ueber -WarnMin als Warnung (Annotation + Zusammenfassung),
# ueber -FailMin rot. Ein Job, der allein lange laeuft, bestimmt die Wanduhr des ganzen Laufs: dann teilen (Matrix-Stuecke,
# Fall-Shards) statt warten. Trend gegen den Median der Vorlaeufe: scripts/dev/gate_timing_report.ps1 (braucht die Vorgeschichte).
# Dazu die Setup-Zeit je Job (Checkout, Spiegel, Zwischenspeicher, Installieren; Schritt-Namen in scripts/lib/gate_timing.ps1):
# Tabelle in der Zusammenfassung, ueber -WarnSetupSec Warnung, ueber -FailSetupSec rot. So faellt auf, wenn Werkzeuge wieder je
# Lauf neu geladen werden, lange bevor ein Job die Dauer-Grenze reisst.
# Grenzen (Owner-Entscheid): Warnung ab 5 Min je Job (Ziel), rot ab 10 Min (doppeltes Ziel: Runner schwanken um ~20 %, eine harte
# 5-Min-Grenze wackelte). Die Parameterliste unten ist die einzige Adresse der Job- und Setup-Grenzen: scripts/lib/gate_timing.ps1 hat fuer
# Job-, Setup- und Wanduhr-Grenze keine Standardwerte, scripts/dev/gate_timing_report.ps1 liest -FailMin hier als Wanduhr-Grenze
# (Get-GateJobBudgetLimit), und scripts/dev/gate_timing_test.ps1 prueft, dass kein Aufrufer eine eigene Zahl traegt. Der Selbsttest
# scripts/dev/ci_prek_shard_test.ps1 liest die Warngrenze hier. Die Stuecke von free-gates haelt run_free_gates.ps1 statisch klein (Summe der Richtwerte Min).
# Setup: Warnung ab 120 s, rot ab 300 s (ein Teil-Job mit kaltem Zwischenspeicher liegt gemessen unter 180 s).
# Usage (CI):  pwsh -File scripts/ci_job_budget.ps1 -Self job-budget       # GITHUB_RUN_ID, GITHUB_REPOSITORY, GITHUB_TOKEN
#        lokal: .\scripts\ci_job_budget.ps1 -RunId 46289781028             # Token aus dem Git-Credential-Store
# Exit-Code: 0 = kein Job ueber -FailMin oder -FailSetupSec, 1 = mindestens einer (oder Abruf gescheitert).
param(
    [long]$RunId,
    [double]$WarnMin = 5,
    [double]$FailMin = 10,
    [int]$WarnSetupSec = 120,
    [int]$FailSetupSec = 300,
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
$s = Get-GateSetupVerdict -Timing $timing -WarnSec $WarnSetupSec -FailSec $FailSetupSec -ExcludeJob $Self

$gha = $env:GITHUB_ACTIONS -eq 'true'
function Report([string]$Level, [string]$Msg) {
    if ($gha) { Write-Host "::$Level title=Job-Budget::$Msg" }
    elseif ($Level -eq 'error') { Write-Host "  [FAIL] $Msg" -ForegroundColor Red }
    else { Write-Host "  [WARN] $Msg" -ForegroundColor Yellow }
}
$lines = @("### Job-Budget: Warnung ab $WarnMin Min, rot ab $FailMin Min", '', '| Job | Minuten | Urteil |', '|---|---|---|')
foreach ($j in $v.Fail) {
    Report 'error' ("Job '$($j.Name)' lief {0:N1} Min (rot ab $FailMin): teilen statt warten" -f ($j.Sec / 60))
    $lines += '| {0} | {1:N1} | rot |' -f $j.Name, ($j.Sec / 60)
}
foreach ($j in $v.Warn) {
    Report 'warning' ("Job '$($j.Name)' lief {0:N1} Min (Ziel $WarnMin)" -f ($j.Sec / 60))
    $lines += '| {0} | {1:N1} | Warnung |' -f $j.Name, ($j.Sec / 60)
}
if (-not ($v.Fail.Count + $v.Warn.Count)) { $lines += '| (alle) | | im Rahmen |' }

$lines += @('', "### Setup-Zeit je Job: Warnung ab $WarnSetupSec s, rot ab $FailSetupSec s (Summe $($s.Total) s)", '', '| Job | Setup (s) |', '|---|---|')
foreach ($j in $s.Jobs) { $lines += '| {0} | {1} |' -f $j.Name, $j.SetupSec }
foreach ($j in $s.Fail) { Report 'error' "Job '$($j.Name)' brauchte $($j.SetupSec) s Setup (rot ab $FailSetupSec): Werkzeuge kommen nicht aus dem Zwischenspeicher?" }
foreach ($j in $s.Warn) { Report 'warning' "Job '$($j.Name)' brauchte $($j.SetupSec) s Setup (Warnung ab $WarnSetupSec)" }

if ($env:GITHUB_STEP_SUMMARY) { [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, ($lines -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false))) }
foreach ($j in $s.Jobs) { Write-Host ("  Setup {0,4} s  {1}" -f $j.SetupSec, $j.Name) }
$failed = $v.Fail.Count + $s.Fail.Count
Write-Host ("ci_job_budget: {0} Jobs geprueft, {1} rot, {2} Warnung, Setup-Summe {3} s" -f @($timing.Jobs).Count, $failed, ($v.Warn.Count + $s.Warn.Count), $s.Total)
exit ([int]($failed -gt 0))
