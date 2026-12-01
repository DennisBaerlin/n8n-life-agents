#Requires -Version 7.6
# ci_suite_paths.ps1 -- Zuordnung Datei -> free-gates-Suite (Daten: config/ci_suite_paths.json). Genutzt von
# scripts/ci_affected_suites.ps1 (Plan-Job von free-gates.yml) und dem Waechter scripts/ci_suite_paths_lint.ps1.
# Suite-Name = Grundname ohne Teil-Endung _<n> (backup_2 -> backup); das Treiber-Skript einer Suite gehoert immer zu ihr.

$script:CiSuiteUtf8 = New-Object System.Text.UTF8Encoding($false)

# ConvertTo-CiGlobRegex <muster> -- ** = beliebig viele Ordner (auch keiner), * = Zeichen ohne '/', sonst woertlich.
function ConvertTo-CiGlobRegex([string]$Glob) {
    $sb = New-Object System.Text.StringBuilder '^'
    for ($i = 0; $i -lt $Glob.Length; $i++) {
        $ch = $Glob[$i]
        if ($ch -eq '*' -and $i + 1 -lt $Glob.Length -and $Glob[$i + 1] -eq '*') {
            # "**/" am Anfang oder nach "/" darf auch null Ordner treffen.
            if ($i + 2 -lt $Glob.Length -and $Glob[$i + 2] -eq '/') { [void]$sb.Append('(?:.*/)?'); $i += 2 } else { [void]$sb.Append('.*'); $i++ }
        } elseif ($ch -eq '*') { [void]$sb.Append('[^/]*') }
        else { [void]$sb.Append([regex]::Escape([string]$ch)) }
    }
    return $sb.Append('$').ToString()
}
function Test-CiGlob([string]$Path, [string[]]$Globs) {
    foreach ($g in $Globs) { if ($Path -cmatch (ConvertTo-CiGlobRegex $g)) { return $true } }
    return $false
}

function Read-CiSuitePaths([string]$Root) {
    return [System.IO.File]::ReadAllText((Join-Path $Root 'config/ci_suite_paths.json'), $script:CiSuiteUtf8) | ConvertFrom-Json
}
function Get-CiSuiteBase([string]$Suite) { return ($Suite -replace '_[0-9]+$', '') }

# Get-CiSuiteScripts <root> -> @{ <grundname> = @(<treiber-pfade, '/' getrennt>) } aus run_free_gates.ps1 -ListScripts.
function Get-CiSuiteScripts([string]$Root) {
    $plan = & pwsh -NoProfile -File (Join-Path $Root 'scripts/dev/run_free_gates.ps1') -ListScripts | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or -not $plan) { throw 'run_free_gates.ps1 -ListScripts lieferte keine Suiten.' }
    $map = @{}
    foreach ($s in $plan) {
        $b = Get-CiSuiteBase $s.Suite
        if (-not $map.ContainsKey($b)) { $map[$b] = @() }
        $p = ($s.Script -replace '\\', '/')
        if ($map[$b] -notcontains $p) { $map[$b] += $p }
    }
    return $map
}

# Get-CiSuiteGlobs <map> <grundname> <treiber> -> Muster, die diese Suite betreffen (all + eigene + Treiber).
function Get-CiSuiteGlobs($Map, [string]$Base, [string[]]$Scripts) {
    $own = @()
    if ($Map.suites -and $Map.suites.PSObject.Properties[$Base]) { $own = @($Map.suites.$Base) }
    return @($Map.all) + $own + @($Scripts)
}

# Get-CiAffectedSuites -Map -Scripts -Changed -> 'ALL' (eine Datei betrifft alle oder ist keiner Regel zugeordnet: lieber zu viel)
# oder die betroffenen Grundnamen (leer = keine).
function Get-CiAffectedSuites($Map, [hashtable]$Scripts, [string[]]$Changed) {
    $hit = New-Object System.Collections.Generic.List[string]
    foreach ($f in @($Changed | Where-Object { $_ })) {
        $f = $f -replace '\\', '/'
        if (Test-CiGlob $f @($Map.all)) { return 'ALL' }
        $mine = @($Scripts.Keys | Where-Object { Test-CiGlob $f (Get-CiSuiteGlobs $Map $_ $Scripts[$_]) })
        if (-not $mine.Count -and -not (Test-CiGlob $f @($Map.none))) { return 'ALL' }
        foreach ($b in $mine) { if (-not $hit.Contains($b)) { $hit.Add($b) } }
    }
    return @($hit | Sort-Object)
}

# Get-CiScriptRefs <root> <pfad> <getrackt> [<stopp-muster>] -> getrackte Repo-Dateien, die ein Skript in Code-Zeilen nennt
# (repo-relativ oder ueber $PSScriptRoot), transitiv ueber .ps1/.sh/.js (-LoadsOnly: nur ueber Ladezeilen). Dateien unter den Stopp-Mustern (all) werden genannt, aber
# nicht weiter verfolgt: was all laedt, betrifft ohnehin jede Suite. Kommentarzeilen zaehlen nicht (dort stehen Verweise auf andere
# Skripte). Nur ein Netz fuer vergessene Zuordnungen, kein Parser: was hier nicht erkannt wird, deckt das Muster der Suite.
function Get-CiScriptRefs([string]$Root, [string]$Path, [string[]]$Tracked, [string[]]$Stop = @(), [switch]$LoadsOnly) {
    $rootFull = ([System.IO.Path]::GetFullPath($Root)).TrimEnd('\', '/')
    $trackedSet = New-Object System.Collections.Generic.HashSet[string] (, [string[]]$Tracked)
    $seen = New-Object System.Collections.Generic.HashSet[string]
    $todo = New-Object System.Collections.Generic.Queue[string]
    $todo.Enqueue($Path)
    while ($todo.Count) {
        $cur = $todo.Dequeue()
        if (-not $seen.Add($cur)) { continue }
        if ($cur -notmatch '\.(ps1|sh|js)$' -or ($cur -ne $Path -and (Test-CiGlob $cur $Stop))) { continue }
        $full = Join-Path $Root $cur
        if (-not (Test-Path $full)) { continue }
        $lines = [System.IO.File]::ReadAllLines($full, $script:CiSuiteUtf8) | Where-Object { $_ -notmatch '^\s*(#|//)' }
        # -LoadsOnly: nur Ladezeilen (PowerShell '. <datei>', bash 'source'/'. '), nicht Pfade in Meldungen oder Aufruf-Listen.
        if ($LoadsOnly) { $lines = $lines | Where-Object { $_ -match '^\s*(\.|source)\s+\S' } }
        $code = $lines -join "`n"
        $dir = Split-Path $cur -Parent
        $cands = @()
        foreach ($m in [regex]::Matches($code, '\$PSScriptRoot[\\/]+((?:\.\.[\\/]+)*[\w.\\/-]+\.(?:ps1|sh|js|json|sql))')) {
            $cands += ([System.IO.Path]::GetFullPath((Join-Path (Join-Path $Root $dir) $m.Groups[1].Value))).Substring($rootFull.Length + 1)
        }
        foreach ($m in [regex]::Matches($code, '(?<![\w.-])((?:scripts|tests|provisioning|packages|config)[\\/][\w.\\/-]+\.(?:ps1|sh|js|json|sql))')) { $cands += $m.Groups[1].Value }
        foreach ($c in $cands) {
            $c = $c -replace '\\', '/'
            if ($trackedSet.Contains($c) -and -not $seen.Contains($c)) { $todo.Enqueue($c) }
        }
    }
    return @($seen | Where-Object { $_ -ne $Path })
}