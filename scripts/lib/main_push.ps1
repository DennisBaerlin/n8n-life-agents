#Requires -Version 7.6
# main_push.ps1 -- Urteil der main-Push-Sperre (scripts/main_push_guard.ps1), getrennt von git und Netz, damit
# scripts/dev/main_push_guard_test.ps1 es an erfundenen Workflow-Texten und Lauf-Listen pruefen kann. Dot-sourcen;
# braucht Get-CiWaitVerdict aus ci_wait.ps1. Get-WorkflowPushFilter und ConvertTo-PathRegex nutzt auch
# scripts/desktop_paths_lint.ps1.
. (Join-Path $PSScriptRoot 'git_names.ps1')   # Get-GitDiffNameBytes, ConvertTo-CiChangedFiles: Namen woertlich fuer den Pfad-Filter

# Pfad-Filter eines Ausloesers (Standard push; auch pull_request) aus dem Text einer Workflow-Datei: @{ Paths; Ignore }. Die Filter stehen nur in der
# Workflow-Datei; hier wird gelesen, nicht gespiegelt. Liest die Block-Form (push: / paths: / - 'muster'), die alle
# Workflows dieses Repos nutzen; eine Inline-Liste (paths: [a, b]) wirft, damit die Sperre nicht still zu wenig verlangt.
function Get-WorkflowPushFilter([string]$YamlText, [string]$Trigger = 'push') {
    $filter = @{ Paths = @(); Ignore = @() }
    $inTrigger = $false; $triggerIndent = -1; $key = $null
    foreach ($line in ($YamlText -split "\r?\n")) {
        if ($line -match '^\s*(#.*)?$') { continue }
        $indent = ($line -replace '^(\s*).*$', '$1').Length
        if (-not $inTrigger) {
            if ($line -match "^\s+$([regex]::Escape($Trigger)):\s*(#.*)?$") { $inTrigger = $true; $triggerIndent = $indent }
            continue
        }
        if ($indent -le $triggerIndent) { break }
        if ($line -match '^\s*(paths|paths-ignore):\s*(.*)$') {
            if ($Matches[2] -and $Matches[2] -notmatch '^#') { throw "Pfad-Filter ($Trigger) als Inline-Liste nicht lesbar: $($line.Trim())" }
            $key = if ($Matches[1] -eq 'paths') { 'Paths' } else { 'Ignore' }
            continue
        }
        if ($line -match '^\s*-\s*(.+?)\s*(#.*)?$' -and $key) { $filter[$key] += $Matches[1].Trim('"', "'"); continue }
        $key = $null
    }
    return $filter
}

# GitHub-Glob als Regex: * bleibt innerhalb eines Ordners, ** geht ueber Ordner. (?s) und \z: Ein Zeilenumbruch im Namen bricht **
# nicht ab, und $ traefe schon vor einem Zeilenumbruch am Ende (paths-ignore naehme "x.md`n" sonst als Ausnahme).
function ConvertTo-PathRegex([string]$Glob) {
    $rx = [regex]::Escape($Glob) -replace '\\\*\\\*/', '(?:.*/)?' -replace '\\\*\\\*', '.*' -replace '\\\*', '[^/]*'
    return "(?s)^$rx\z"
}

# Wuerde ein Push dieser Dateien den Workflow starten? paths: eine Datei passt; paths-ignore: eine Datei faellt nicht
# unter die Ausnahmen. Ohne Filter immer. Ein Muster mit ! kehrt um, das letzte passende Muster entscheidet (wie GitHub).
function Test-WorkflowTriggered($Filter, [string[]]$Files) {
    $match = {
        param($file, $globs)
        $hit = $false
        foreach ($g in $globs) {
            $neg = $g.StartsWith('!')
            if ($file -match (ConvertTo-PathRegex $g.TrimStart('!'))) { $hit = -not $neg }
        }
        return $hit
    }
    if ($Filter.Paths.Count -gt 0) { return [bool]($Files | Where-Object { & $match $_ $Filter.Paths }) }
    if ($Filter.Ignore.Count -gt 0) { return [bool]($Files | Where-Object { -not (& $match $_ $Filter.Ignore) }) }
    return $true
}

# Workflows, die ein Push von $To auf main ausloesen wuerde (Diff gegen $From, push-Filter aus der Workflow-Datei im Stand $To).
# Ohne $From gilt jeder als verlangt. Wirft bei unlesbarem Diff, fehlender Workflow-Datei oder Inline-Filter: der Aufrufer
# entscheidet dann (Sperre: nicht pruefbar).
function Get-RequiredWorkflows([string]$RepoRoot, [string]$From, [string]$To, [string[]]$Workflows = @('ci', 'free-gates', 'genericity')) {
    if (-not $From) { return $Workflows }
    Push-Location -LiteralPath $RepoRoot
    try { $files = ConvertTo-CiChangedFiles (Get-GitDiffNameBytes @($From, $To)) }
    catch { throw "git diff $From $To fehlgeschlagen" }
    finally { Pop-Location }
    $need = @()
    foreach ($wf in $Workflows) {
        $text = (& git -C $RepoRoot show "${To}:.github/workflows/$wf.yml") -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "Workflow-Datei $wf.yml fehlt im Stand" }
        if (Test-WorkflowTriggered (Get-WorkflowPushFilter $text) $files) { $need += $wf }
    }
    return $need
}

# Je verlangtem Workflow, der auf dem Stand nicht gruen ist, eine Zeile "<workflow>: <urteil>"; leer = frei.
# $FetchJobs (Jobs eines Laufs): nur ein voller Lauf zaehlt (Select-CiFullRun in ci_wait.ps1), ohne zaehlt jeder gruene.
function Get-MainPushProblems([string[]]$Required, [object[]]$Runs, [string]$Sha, [scriptblock]$FetchJobs) {
    $problems = @()
    foreach ($wf in $Required) {
        $v = Get-CiWaitVerdict -Runs $Runs -Workflow $wf -Sha $Sha -FetchJobs $FetchJobs
        if ($v.verdict -ne 'green') {
            $word = switch ($v.verdict) { 'red' { 'rot' } 'pending' { 'laeuft noch' } 'skipped' { 'Pruef-Teil uebersprungen' } default { 'kein Lauf' } }
            $problems += "${wf}: $word"
        }
    }
    return $problems
}
