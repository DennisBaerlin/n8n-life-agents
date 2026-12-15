#Requires -Version 7.6
# integ_head.ps1 -- Urteil ueber den Kopf eines Sammel-Zweigs bei GitHub: dieselben Workflows und dasselbe Lauf-Urteil wie die
# GRUEN-SPERRE (scripts/lib/rule_guards.ps1, IntegIncomingWorkflows; Get-CiWaitVerdict mit Zweig-Laeufen). Dot-sourcen.
# Nutzer: scripts/dev/sprint_merge.ps1 (Kopf-Sperre vor dem Einspielen). Test: scripts/dev/integ_head_test.ps1.
. (Join-Path $PSScriptRoot 'rule_guards.ps1')

# Get-IntegHeadVerdict -Sha <kopf> [-Runs <laeufe>] -> @{ Verdict = red | none | ok; Workflows = Namen dazu; Pending = Workflows, deren
# juengster Lauf noch laeuft; RedRuns = Nummern der roten Laeufe (fuer workflow_run.ps1 -RerunFailed) }. Ohne -Runs liest es
# GitHub (Get-WorkflowRuns, Frist 8 s je Abruf); ein Fehler beim Abruf wirft. Rot vor fehlend: ein roter Workflow entscheidet, auch
# wenn ein anderer keinen Lauf hat. Ein laufender Lauf ist weder rot noch fehlend: ok mit leerem Pending heisst fertig gruen.
function Get-IntegHeadVerdict {
    param([Parameter(Mandatory)][string]$Sha, [object[]]$Runs)
    if (-not $PSBoundParameters.ContainsKey('Runs')) { $Runs = @(Get-WorkflowRuns "head_sha=$Sha&per_page=100") }
    $red = @(); $none = @(); $pending = @(); $redRuns = @()
    foreach ($wf in $script:IntegIncomingWorkflows) {
        $v = Get-CiWaitVerdict -Runs $Runs -Workflow $wf -Sha $Sha -IncludeBranchRuns
        if ($v.verdict -eq 'red') { $red += $wf; if ($v.run.id) { $redRuns += [long]$v.run.id } } elseif ($v.verdict -eq 'none') { $none += $wf } elseif ($v.verdict -eq 'pending') { $pending += $wf }
    }
    if ($red.Count) { return [pscustomobject]@{ Verdict = 'red'; Workflows = $red; Pending = $pending; RedRuns = $redRuns } }
    if ($none.Count) { return [pscustomobject]@{ Verdict = 'none'; Workflows = $none; Pending = $pending; RedRuns = @() } }
    return [pscustomobject]@{ Verdict = 'ok'; Workflows = @(); Pending = $pending; RedRuns = @() }
}
