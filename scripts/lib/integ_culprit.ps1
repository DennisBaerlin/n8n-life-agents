#Requires -Version 7.6
# integ_culprit.ps1 -- Urteil "welcher zusammengefuehrte Zweig kommt fuer einen roten Job auf integ/* in Frage", getrennt von git
# und GitHub, damit scripts/dev/integ_culprit_test.ps1 es an erfundenen Staenden prueft. Aufruf: scripts/dev/integ_culprit.ps1.
# Nur Kandidaten: bestaetigt wird durch den Lauf ohne sie (docs/reference/sessions.md *Release-Ablauf*). Braucht
# Get-CiAffectedSuites/Get-CiSuiteBase (ci_suite_paths.ps1) und Test-WorkflowTriggered (main_push.ps1). Dot-sourcen.

# db-Jobs (free-gates db, db-<datum>) lesen nur diese Pfade: Migrationen und fn, ihre Tests, den Treiber und dessen Bibliotheken.
$script:IntegCulpritDbGlobs = @('packages/*/db/**', 'tests/db/**', 'scripts/db_test.ps1', 'scripts/bootstrap_test_db.ps1', 'scripts/lib/**')

# $Items: @{ Label; Files } je zusammengefuehrtem Zweig; $RedJobs: @{ Workflow; Name }; $SuiteMap/$SuiteScripts wie
# Get-CiAffectedSuites; $GenericityFilter: Get-WorkflowPushFilter von genericity.yml.
# Rueckgabe je rotem Job @{ Workflow; Name; Candidates (Labels); Unclear (bool) }. Unklar sind Jobs, die keinen Pfaden folgen
# (ci war auf jedem Zweig vorher gruen, ein Rot im Buendel ist also Wechselwirkung) und Jobs ohne Kandidaten.
function Get-IntegCulprits([object[]]$Items, [object[]]$RedJobs, $SuiteMap, [hashtable]$SuiteScripts, $GenericityFilter) {
    $out = @()
    foreach ($j in $RedJobs) {
        $name = [string]$j.Name; $wf = [string]$j.Workflow
        $kind = $null; $suites = @()
        if ($wf -eq 'free-gates' -and $name -match '^suite-compose \((.+)\)$') {
            $kind = 'suite'; $suites = @($Matches[1] -split ',' | ForEach-Object { Get-CiSuiteBase $_.Trim() } | Select-Object -Unique)
        } elseif ($wf -eq 'free-gates' -and $name -match '^db(-|$)') { $kind = 'db' }
        # job-budget und seen pruefen Laufzeiten bzw. den Vorlauf, nicht die Pfade des Filters: bleiben unklar.
        elseif ($wf -eq 'genericity' -and $name -notin @('job-budget', 'seen')) { $kind = 'genericity' }
        $cand = @()
        if ($kind) {
            foreach ($it in @($Items | Where-Object { $_ })) {
                $files = @($it.Files | Where-Object { $_ } | ForEach-Object { $_ -replace '\\', '/' })
                $hit = switch ($kind) {
                    'suite' { $a = Get-CiAffectedSuites $SuiteMap $SuiteScripts $files; ($a -eq 'ALL' -or @($a | Where-Object { $suites -contains $_ }).Count -gt 0) }
                    'db' { @($files | Where-Object { Test-CiGlob $_ $script:IntegCulpritDbGlobs }).Count -gt 0 }
                    'genericity' { Test-WorkflowTriggered $GenericityFilter $files }
                }
                if ($hit) { $cand += [string]$it.Label }
            }
        }
        $out += [pscustomobject]@{ Workflow = $wf; Name = $name; Candidates = $cand; Unclear = (-not $kind -or $cand.Count -eq 0) }
    }
    return , $out
}

# Gesamturteil: genau ein Kandidat ueber alle roten Jobs und kein unklarer Job -> dieser; sonst $null (wiederholen, dann halbieren).
function Get-IntegCulpritVerdict([object[]]$Results) {
    if (-not @($Results).Count -or @($Results | Where-Object { $_.Unclear }).Count) { return $null }
    $all = @($Results | ForEach-Object { $_.Candidates } | Select-Object -Unique)
    if ($all.Count -eq 1) { return $all[0] }
    return $null
}
