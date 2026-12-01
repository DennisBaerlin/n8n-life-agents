#Requires -Version 7.6
# ci_workflow.ps1 -- Zeilen-Leser fuer GitHub-Workflows (kein YAML-Modul auf den Runnern): Bloecke, Jobs und ihre Schritte.
# Nutzer: scripts/ci_hub_lint.ps1, scripts/ci_download_lint.ps1. Dot-sourcen.

# Block ab Zeile $Start bis zur naechsten Zeile mit Einrueckung <= der von Zeile $Start.
function Get-YamlBlock([string[]]$Lines, [int]$Start) {
    $ind = ($Lines[$Start] -replace '^(\s*).*$', '$1').Length
    $end = $Start + 1
    while ($end -lt $Lines.Count -and ($Lines[$end] -match '^\s*$' -or ($Lines[$end] -replace '^(\s*).*$', '$1').Length -gt $ind)) { $end++ }
    return @($Lines[$Start..($end - 1)])
}

# Jobs eines Workflows: Name, Block (Zeilen), Steps (Text je Schritt, leer wenn keine Liste unter steps: steht).
function Get-WorkflowJobBlocks([string[]]$Lines) {
    $jobsAt = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -match '^jobs:\s*(#.*)?$') { $jobsAt = $i; break } }
    if ($jobsAt -lt 0) { return }
    # Einrueckung aus der Datei statt fester Zahlen: Job-Kopf = Einrueckung der ersten Zeile unter jobs:.
    $ji = $jobsAt + 1
    while ($ji -lt $Lines.Count -and $Lines[$ji] -match '^\s*(#.*)?$') { $ji++ }
    if ($ji -ge $Lines.Count) { return }
    $jobIndent = ($Lines[$ji] -replace '^(\s*).*$', '$1').Length
    for ($i = $jobsAt + 1; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -notmatch "^ {$jobIndent}([\w-]+):\s*(#.*)?$") { continue }
        $name = $Matches[1]
        $block = @(Get-YamlBlock $Lines $i)
        $steps = New-Object System.Collections.Generic.List[string]
        $stepsAt = -1
        for ($k = 0; $k -lt $block.Count; $k++) { if ($block[$k] -match '^\s+steps:\s*(#.*)?$') { $stepsAt = $k; break } }
        if ($stepsAt -ge 0 -and $stepsAt + 1 -lt $block.Count) {
            $item = $null; $cur = $null
            foreach ($l in $block[($stepsAt + 1)..($block.Count - 1)]) {
                if ($null -eq $item -and $l -match '^(\s*)- ') { $item = $Matches[1].Length }
                if ($null -ne $item -and $l -match "^ {$item}- ") { if ($null -ne $cur) { $steps.Add($cur) }; $cur = $l }
                elseif ($null -ne $cur) { $cur += "`n$l" }
            }
            if ($null -ne $cur) { $steps.Add($cur) }
        }
        [pscustomobject]@{ Name = $name; Block = $block; Steps = $steps }
    }
}
