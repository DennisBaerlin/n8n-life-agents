#Requires -Version 7.6
# integ_head_test.ps1 -- prueft das Urteil ueber den Kopf eines Sammel-Zweigs (scripts/lib/integ_head.ps1) mit erfundenen Laeufen:
# je Lauf-Lage das Urteil red, none oder ok und die Workflows dazu; ohne -Runs wird abgerufen, ein Fehler beim Abruf wirft.
# Kein Netz (der Abruf ist ersetzt), kein Docker.
# Usage: .\scripts\dev\integ_head_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
. (Join-Path $PSScriptRoot '..\lib\integ_head.ps1')
$script:failed = 0

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}

$sha = 'a' * 40; $other = 'b' * 40
function New-Run([string]$Sha, [string]$Status, [string]$Conclusion, [string]$Created, [string]$EventName = 'push', [string]$Branch = 'integ/s9', [string]$Name = 'ci') {
    [pscustomobject]@{ name = $Name; path = ".github/workflows/$Name.yml"; head_sha = $Sha; status = $Status; conclusion = $Conclusion
        created_at = $Created; event = $EventName; head_branch = $Branch; display_title = 'x'; head_commit = [pscustomobject]@{ tree_id = 't' } }
}
$t1 = '2026-01-01T10:00:00Z'; $t2 = '2026-01-01T11:00:00Z'
$cases = @(
    @{ n = 'keine Laeufe: none'; runs = @(); want = 'none' }
    @{ n = 'gruener Lauf: ok'; runs = @((New-Run $sha 'completed' 'success' $t1)); want = 'ok'; pending = '' }
    @{ n = 'roter Lauf: red'; runs = @((New-Run $sha 'completed' 'failure' $t1)); want = 'red' }
    @{ n = 'laufender Lauf sperrt nicht: ok, noch laufend'; runs = @((New-Run $sha 'in_progress' '' $t1)); want = 'ok'; pending = 'ci' }
    @{ n = 'nur Laeufe eines anderen Kopfs: none'; runs = @((New-Run $other 'completed' 'failure' $t1)); want = 'none' }
    @{ n = 'juengster Lauf gruen nach rot: ok'; runs = @((New-Run $sha 'completed' 'failure' $t1), (New-Run $sha 'completed' 'success' $t2)); want = 'ok'; pending = '' }
    @{ n = 'juengster Lauf rot nach gruen: red'; runs = @((New-Run $sha 'completed' 'success' $t1), (New-Run $sha 'completed' 'failure' $t2)); want = 'red' }
    @{ n = 'uebersprungen ist nicht gruen: red'; runs = @((New-Run $sha 'completed' 'skipped' $t1)); want = 'red' }
    @{ n = 'abgebrochen ist nicht gruen: red'; runs = @((New-Run $sha 'completed' 'cancelled' $t1)); want = 'red' }
    @{ n = 'nur ein anderer Workflow: none'; runs = @((New-Run $sha 'completed' 'failure' $t1 -Name 'free-gates')); want = 'none' }
    @{ n = 'Handstart zaehlt: red'; runs = @((New-Run $sha 'completed' 'failure' $t1 -EventName 'workflow_dispatch')); want = 'red' }
    @{ n = 'Lauf mit kurzem Kopf zaehlt nicht: none'; runs = @((New-Run $sha.Substring(0, 12) 'completed' 'failure' $t1)); want = 'none' }
    @{ n = 'Lauf einer Anfrage auf anderem Zweig zaehlt: red'; runs = @((New-Run $sha 'completed' 'failure' $t1 -EventName 'pull_request' -Branch 'feat/x')); want = 'red' }
)
foreach ($c in $cases) {
    $v = Get-IntegHeadVerdict -Sha $sha -Runs $c.runs
    $wf = if ($c.want -eq 'ok') { '' } else { 'ci' }
    Check $c.n ($v.Verdict -ceq $c.want -and (@($v.Workflows) -join ',') -ceq $wf -and (-not $c.ContainsKey('pending') -or (@($v.Pending) -join ',') -ceq $c.pending)) "($($v.Verdict): $(@($v.Workflows) -join ','))"
}

# Rot: die Nummer des roten (juengsten) Laufs fuer das Wiederholen; ohne Rot keine.
$older = New-Run $sha 'completed' 'failure' $t1; $older | Add-Member id 101
$newest = New-Run $sha 'completed' 'failure' $t2; $newest | Add-Member id 202
$v = Get-IntegHeadVerdict -Sha $sha -Runs @($older, $newest)
Check 'rot: Nummer des juengsten roten Laufs' ($v.Verdict -ceq 'red' -and (@($v.RedRuns) -join ',') -ceq '202') "($($v.Verdict): $(@($v.RedRuns) -join ','))"
$green = New-Run $sha 'completed' 'success' $t1; $green | Add-Member id 303
$v = Get-IntegHeadVerdict -Sha $sha -Runs @($green)
Check 'gruen: keine roten Laeufe' ($v.Verdict -ceq 'ok' -and -not @($v.RedRuns).Count) "($($v.Verdict): $(@($v.RedRuns) -join ','))"

# Ohne -Runs: genau ein Abruf fuer diesen Kopf; ein Fehler beim Abruf kommt beim Aufrufer an (kein Urteil ohne Laeufe).
$script:asked = @()
function Get-WorkflowRuns([string]$Query, [string]$Workflow) { $script:asked += $Query; return @((New-Run $sha 'completed' 'failure' $t1)) }
$v = Get-IntegHeadVerdict -Sha $sha
Check 'ohne -Runs: ruft die Laeufe dieses Kopfs ab' ($script:asked.Count -eq 1 -and $script:asked[0] -ceq "head_sha=$sha&per_page=100" -and $v.Verdict -ceq 'red') "($($script:asked -join ' | '); $($v.Verdict))"
function Get-WorkflowRuns([string]$Query, [string]$Workflow) { throw 'nicht erreichbar' }
$threw = $false; try { $null = Get-IntegHeadVerdict -Sha $sha } catch { $threw = $_.Exception.Message -like '*nicht erreichbar*' }
Check 'Abruf scheitert: wirft, kein Urteil' $threw
$script:asked = @()
function Get-WorkflowRuns([string]$Query, [string]$Workflow) { $script:asked += $Query; return @() }
$v = Get-IntegHeadVerdict -Sha $sha -Runs @()
Check 'leere -Runs: kein Abruf, none' ($script:asked.Count -eq 0 -and $v.Verdict -ceq 'none') "($($script:asked.Count) Abrufe; $($v.Verdict))"

if ($script:failed) { Write-Host "integ_head_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'integ_head_test: gruen' -ForegroundColor Green }
exit ([Math]::Min($script:failed, 255))
