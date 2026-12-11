#Requires -Version 7.6
# glob.ps1 -- Pfad-Muster fuer repo-relative Pfade ('/' getrennt): config/ci_suite_paths.json (scripts/lib/ci_suite_paths.ps1)
# und config/process.json (scripts/lib/process.ps1). Test-CiGlob unterscheidet Gross-/Kleinschreibung, beim Regex entscheidet
# der Aufrufer. Dot-sourcen; laedt selbst nichts, weil alles hier Geladene zur geschuetzten Zone gehoert
# (scripts/dev/process_test.ps1).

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
