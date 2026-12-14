#Requires -Version 7.6
# process.ps1 -- Leser der Ablauf-Datei config/process.json (Schritte eines Sprints, Rollen, Hoechstzahl, Skill-Namen, geschuetzte
# Zone, Grenz-Dateien). Dot-sourcen. Test: scripts/dev/process_test.ps1.
#   $def = Get-ProcessDef                        # ganze Datei; Weg: ($def.phases | Where-Object id -EQ 'work').steps
#   Get-ProcessRole 'sprint_lead'                # @{ model; effort }
#   Test-ProtectedPath 'scripts/CLAUDE.md'       # repo-relativer Pfad -> $true/$false
# Fehlen Zone oder limit_files, wird geworfen: Ein leeres Ergebnis hiesse "nichts ist geschuetzt".

. (Join-Path $PSScriptRoot 'glob.ps1')   # dieselben Muster wie config/ci_suite_paths.json

function Get-ProcessDef([string]$Path = (Join-Path $PSScriptRoot '../../config/process.json')) {
    $def = [System.IO.File]::ReadAllText((Convert-Path -LiteralPath $Path), [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
    if (-not $def) { throw "Ablauf-Datei leer: $Path" }
    return $def
}

function Get-ProcessRole([string]$Role, $Def = (Get-ProcessDef)) {
    $p = $Def.roles.PSObject.Properties[$Role]
    if (-not $p) { throw "Rolle '$Role' steht nicht in der Ablauf-Datei" }
    return $p.Value
}

function Get-ProtectedZone($Def = (Get-ProcessDef)) {
    # Where-Object: ein fehlendes Feld waere als @($null) sonst ein Eintrag.
    if (-not @($Def.protected_zone.include.path | Where-Object { $_ }).Count) { throw 'Ablauf-Datei ohne geschuetzte Zone (protected_zone.include)' }
    return $Def.protected_zone
}

# Die Zone als zwei Muster, fuer viele Pfade auf einmal: @($pfade -match $z.Include) -notmatch $z.Exclude.
# Eine einzeln genannte Datei (include ohne *) gilt gegen exclude: So kommt ein einzelner Waechter-Test in die Zone, ohne dass
# alle Tests es tun. Darum steht die Ausnahme im Exclude-Muster selbst, nicht in jedem Aufrufer.
function Get-ProtectedRegex($Def = (Get-ProcessDef)) {
    $zone = Get-ProtectedZone $Def
    $exclude = @($zone.exclude | Where-Object { $_ } | ForEach-Object { ConvertTo-CiGlobRegex $_ }) -join '|'
    $named = @($zone.include.path | Where-Object { $_ -and $_ -notmatch '[*?]' } | ForEach-Object { ConvertTo-CiGlobRegex $_ }) -join '|'
    if ($exclude -and $named) { $exclude = "^(?!(?:$named))(?:$exclude)" }
    return @{
        Include = @($zone.include | ForEach-Object { ConvertTo-CiGlobRegex $_.path }) -join '|'
        Exclude = if ($exclude) { $exclude } else { '(?!)' }
    }
}

# Ohne Gross-/Kleinschreibung (-match): Unter Windows traefe "claude.md" dieselbe Datei.
function Test-ProtectedPath([string]$Path, $Def = (Get-ProcessDef)) {
    $raw = $Path -replace '\\', '/'
    $parts = @($raw -split '/' | Where-Object { $_ -ne '' -and $_ -ne '.' })
    # Ein Name auf Punkt oder Leerzeichen am Ende (auch '..') oder mit ':' (Datenstrom) meint unter Windows eine andere Datei,
    # als er zeigt: werfen.
    if (-not $parts.Count -or [System.IO.Path]::IsPathRooted($raw) -or @($parts -match '[. ]$|:').Count) { throw "repo-relativer Pfad erwartet, nicht '$Path'" }
    $p = $parts -join '/'
    $z = Get-ProtectedRegex $Def
    return ($p -match $z.Include -and $p -notmatch $z.Exclude)
}

# Muster der Grenz-Dateien (Decken und Ausnahmelisten), nicht die Dateien selbst.
function Get-LimitFiles($Def = (Get-ProcessDef)) {
    $globs = @($Def.limit_files | Where-Object { $_ })
    if (-not $globs.Count) { throw 'Ablauf-Datei ohne limit_files' }
    return $globs
}
