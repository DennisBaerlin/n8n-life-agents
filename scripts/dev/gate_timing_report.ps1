#Requires -Version 7.6
# gate_timing_report.ps1 -- Waechter fuer die Dauer der GitHub-Prueflaeufe: je Workflow der juengste abgeschlossene Lauf
# (Wanduhr, laengster Job, Warten auf Maschinen) und Befunde gegen die letzten -Runs Laeufe (Urteile und Schwellen:
# scripts/lib/gate_timing.ps1). Gedacht fuer die Leitung nach einem Push; nur lesend
# gegen die GitHub-API, Token aus dem Git-Credential-Store. Teil-Laeufe (free-gates [Auswahl]) und abgebrochene Laeufe zaehlen nicht.
#
# Usage:  .\scripts\dev\gate_timing_report.ps1                                   # alle Workflows, letzte 8 Laeufe je Workflow
#         .\scripts\dev\gate_timing_report.ps1 -Branch feat/s4-2026-11 -Runs 12 # nur Laeufe dieses Branches
#         .\scripts\dev\gate_timing_report.ps1 -Workflows free-gates,genericity -Factor 1.5 -QueueLimitMin 5
#         -LimitMin <Min> ueberschreibt die Wanduhr-Grenze; ohne ihn gilt -FailMin aus scripts/ci_job_budget.ps1 (die Grenze je Job und die
#         Wanduhr-Grenze eines Laufs sind absichtlich dieselbe Zahl).
#         .\scripts\dev\gate_timing_report.ps1 -Json                             # Zeiten + Befunde als JSON
# Exit-Code = Anzahl Befunde (0 = alles im Rahmen); Fehler beim Abruf -> throw, Exit 1.
param(
    [string[]]$Workflows,
    [string]$Branch,
    [int]$Runs = 8,
    [double]$LimitMin,
    [double]$Factor = 1.5,
    [double]$QueueLimitMin = 5,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\github_runs.ps1')
. (Join-Path $PSScriptRoot '..\lib\ci_wait.ps1')
. (Join-Path $PSScriptRoot '..\lib\gate_timing.ps1')
if (-not $PSBoundParameters.ContainsKey('LimitMin')) { $LimitMin = Get-GateJobBudgetLimit 'FailMin' }

$wfDir = Join-Path $PSScriptRoot '..\..\.github\workflows'
if (-not $Workflows) { $Workflows = @(Get-ChildItem $wfDir -Filter *.yml | ForEach-Object { $_.BaseName }) }
$Workflows = @($Workflows | ForEach-Object { $_ -split ',' } | Where-Object { $_ })

$timings = @()
foreach ($wf in $Workflows) {
    $q = "per_page=$([Math]::Min(100, $Runs * 3))&status=completed"
    if ($Branch) { $q += "&branch=$([uri]::EscapeDataString($Branch))" }
    $list = @(Get-WorkflowRuns $q -Workflow "$wf.yml" | Where-Object { "$($_.conclusion)" -in 'success', 'failure' -and -not (Test-CiPartialRun $_) } |
            Sort-Object { [datetime]$_.created_at } -Descending | Select-Object -First $Runs)
    foreach ($r in $list) { $timings += Get-GateRunTiming -Run $r -Jobs @(Get-WorkflowRunJobs ([long]$r.id)) }
}
$findings = @(Get-GateTimingFindings -Timings $timings -LimitMin $LimitMin -Factor $Factor -QueueLimitMin $QueueLimitMin)

if ($Json) {
    [pscustomobject]@{
        timings  = @($timings | ForEach-Object { $_ | Select-Object Workflow, RunId, Branch, Started, WallSec, LongestJob, LongestSec, QueueSec })
        findings = $findings
    } | ConvertTo-Json -Depth 5
    exit $findings.Count
}

function Format-Min([double]$Sec) { '{0,5:N1}' -f ($Sec / 60) }
Write-Host ("Prueflaeufe: juengster Lauf je Workflow (Grenze {0} Min, Trend > {1} x Median, Warten > {2} Min)" -f $LimitMin, $Factor, $QueueLimitMin)
Write-Host ('{0,-20} {1,-12} {2,6} {3,6} {4,6}  {5}' -f 'Workflow', 'Lauf', 'Wand', 'Warten', 'Job', 'laengster Job (Median der Vorlaeufe)')
foreach ($g in ($timings | Group-Object Workflow | Sort-Object Name)) {
    $wfRuns = @($g.Group | Sort-Object Started -Descending); $cur = $wfRuns[0]
    $hist = @($wfRuns | Select-Object -Skip 1 | ForEach-Object { $_.Jobs } | Where-Object { $_.Name -ceq $cur.LongestJob } | ForEach-Object { [double]$_.Sec })
    $med = if ($hist.Count) { ' (' + (Format-Min (Get-GateMedian $hist)).Trim() + ')' } else { '' }
    Write-Host ('{0,-20} {1,-12} {2} {3} {4}  {5}{6}' -f $cur.Workflow, $cur.RunId, (Format-Min $cur.WallSec), (Format-Min $cur.QueueSec), (Format-Min $cur.LongestSec), $cur.LongestJob, $med)
}
if ($findings.Count -eq 0) { Write-Host 'Keine Befunde.' -ForegroundColor Green; exit 0 }
Write-Host ''
Write-Host "Befunde ($($findings.Count)):" -ForegroundColor Yellow
foreach ($f in $findings) {
    $text = switch ($f.Kind) {
        'wall' { 'Wanduhr {0:N1} Min ueber der Grenze' -f $f.Minutes }
        'queue' { 'ein Job wartete {0:N1} Min auf eine Maschine (Kontingent voll: weniger Jobs oder kuerzere Matrix)' -f $f.Minutes }
        'limit' { "Job '$($f.Job)' allein {0:N1} Min: aufteilen oder parallelisieren" -f $f.Minutes }
        'trend' { "Job '$($f.Job)' {0:N1} Min statt sonst {1:N1} Min (Median)" -f $f.Minutes, $f.Median }
    }
    Write-Host ("  {0} (Lauf {1}): {2}" -f $f.Workflow, $f.RunId, $text) -ForegroundColor Yellow
}
exit $findings.Count
