#Requires -Version 7.6
# sprint_way.ps1 -- Weg eines Arbeitspakets aus config/process.json (surfaces, way): kleiner oder normaler Weg, riskant ja/nein,
# Pruefungen mit Beleg-Pflicht, Plan-Karte. Eingabe: Dateien mit git-Status (A = neu angelegt, sonst geaendert oder geloescht).
# Dot-sourcen. Aufrufer: scripts/lib/sprint_evidence.ps1, scripts/dev/sprint_weg.ps1. Test: scripts/dev/sprint_way_test.ps1.
#
# Bedeutung der Felder: _doc in config/process.json. Muster ohne Gross-/Kleinschreibung (-match) wie die Zone: Unter Windows meint
# "Foo" dieselbe Datei, und eine Art zu viel kostet nur eine Pruefung, eine zu wenig liesse eine Aenderung ungeprueft durch.

. (Join-Path $PSScriptRoot 'process.ps1')

# Die Pruefung am Plan; alle anderen in way.evidence pruefen Code und gelten fuer einen Commit-Bereich.
$SprintPlanCheck = 'plan'

function Get-SprintWayDef($Def) {
    if (-not @($Def.way.kinds | Where-Object { $_ }).Count -or -not @($Def.way.evidence | Where-Object { $_ }).Count -or -not $Def.way.plan_card) {
        throw 'Ablauf-Datei ohne way (kinds, evidence, plan_card): Weg nicht berechenbar.'
    }
    if (-not @($Def.surfaces | Where-Object { $_ }).Count) { throw 'Ablauf-Datei ohne surfaces: Weg nicht berechenbar.' }
    return $Def.way
}

function ConvertTo-SprintGlobRegex([object[]]$Globs) {
    $g = @($Globs | Where-Object { $_ } | ForEach-Object { ConvertTo-CiGlobRegex "$_" })
    if (-not $g.Count) { return '(?!)' }
    return ($g -join '|')
}

# Trifft $Path die Art? -AnyStatus: Muster aus added auch fuer schon vorhandene Dateien (Umfang einer Pruefung, nicht Weg).
function Test-SprintKind($Kind, [string]$Path, [bool]$Added, $Def, [switch]$AnyStatus) {
    if ($Kind.PSObject.Properties['paths']) { return ($Path -match (ConvertTo-SprintGlobRegex $Kind.paths)) }
    if ($Kind.PSObject.Properties['added']) { return (($Added -or $AnyStatus) -and $Path -match (ConvertTo-SprintGlobRegex $Kind.added)) }
    switch ("$($Kind.from)") {
        'surfaces' { return ($Path -match (ConvertTo-SprintGlobRegex @($Def.surfaces | ForEach-Object { $_.paths }))) }
        'protected_zone' { return (Test-ProtectedPath $Path $Def) }
    }
    throw "Art $($Kind.name): unbekannte Quelle '$($Kind.from)'."
}

function Test-SprintStateTable([string]$Path, $Def) {
    $rx = ConvertTo-SprintGlobRegex @($Def.surfaces | Where-Object { $_.PSObject.Properties['state_table'] -and $_.state_table } | ForEach-Object { $_.paths })
    return ($Path -match $rx)
}

# $Files: Objekte mit Path und Status. Ergebnis: Kinds (Name, Risky, Files), Normal, Risky, RiskyKinds, StateTable, Checks
# (Pruefungen mit Beleg-Pflicht), PlanCard (Ja des Owners wegen der Arten), CardLines (Plan-Zeilen, die das Ja ebenfalls verlangen).
function Get-SprintWay($Def, [object[]]$Files) {
    $w = Get-SprintWayDef $Def
    $files = @($Files | Where-Object { $_ })
    $kinds = @(foreach ($k in $w.kinds) {
            $hit = @($files | Where-Object { Test-SprintKind $k $_.Path ($_.Status -eq 'A') $Def } | ForEach-Object { $_.Path })
            if ($hit.Count) { [pscustomobject]@{ Name = "$($k.name)"; Risky = [bool]($k.PSObject.Properties['risky'] -and $k.risky); Files = $hit } }
        })
    $riskyKinds = @($kinds | Where-Object Risky | ForEach-Object Name)
    $flags = @{ always = $true; risky = [bool]$riskyKinds.Count; state_table = [bool]@($files | Where-Object { Test-SprintStateTable $_.Path $Def }).Count }
    $names = @($kinds | ForEach-Object Name)
    $when = { param($List) foreach ($x in @($List)) { if ($(if ($flags.ContainsKey("$x")) { $flags["$x"] } else { $names -ccontains "$x" })) { return $true } }; return $false }
    return [pscustomobject]@{
        Kinds = $kinds; Normal = [bool]$kinds.Count; Risky = $flags.risky; RiskyKinds = $riskyKinds; StateTable = $flags.state_table
        Checks = @($w.evidence | Where-Object { & $when $_.when } | ForEach-Object { "$($_.check)" })
        PlanCard = [bool](& $when $w.plan_card.when)
        CardLines = @($w.plan_card.lines | ForEach-Object { "$_" })
    }
}

# Umfang einer Code-Pruefung: Welche Dateien machen ihren Beleg ungueltig, wenn sie sich danach aendern? always = jede Datei, sonst
# die Dateien der Arten aus when; ohne Art in when jede Datei (vorsichtig).
function Test-SprintCheckFile($Def, [string]$Check, [string]$Path) {
    $e = @((Get-SprintWayDef $Def).evidence | Where-Object { "$($_.check)" -ceq $Check })[0]
    if (-not $e) { throw "Pruefung '$Check' steht nicht in way.evidence." }
    $when = @($e.when | ForEach-Object { "$_" })
    if ($when -ccontains 'always') { return $true }
    $kinds = @($Def.way.kinds | Where-Object { $when -ccontains "$($_.name)" })
    if (-not $kinds.Count) { return $true }
    foreach ($k in $kinds) { if (Test-SprintKind $k $Path $true $Def -AnyStatus) { return $true } }
    return $false
}

# Dateien des Briefs gegen einen Commit: Jede Datei, die ein Muster trifft, gilt als geaendert; ein Muster ohne Treffer als neu
# angelegt (Status A), damit added (neuer Agent, neues Werkzeug, neues Paket) schon beim Start greift.
function Resolve-SprintBriefFiles([string]$RepoDir, [string]$Commit, [string[]]$Patterns) {
    $tree = @(& git -C $RepoDir -c core.quotepath=false ls-tree -r --name-only $Commit)
    if ($LASTEXITCODE -ne 0) { throw "git ls-tree $Commit fehlgeschlagen (Exit $LASTEXITCODE)." }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $out = foreach ($p in @($Patterns | Where-Object { $_ })) {
        $rx = ConvertTo-CiGlobRegex $p
        $hits = @($tree -cmatch $rx)
        if ($hits.Count) { foreach ($h in $hits) { if ($seen.Add($h)) { [pscustomobject]@{ Path = $h; Status = 'M' } } } }
        elseif ($seen.Add($p)) { [pscustomobject]@{ Path = $p; Status = 'A' } }
    }
    return @($out)
}

# Zeilen "Kosten:" usw. eines Plans (Namen aus way.plan_card.lines) -> geordnete Tabelle Name -> Wert; fehlende Zeile = $null.
function Get-SprintPlanLines([string]$Text, $Def) {
    $res = [ordered]@{}
    foreach ($n in @((Get-SprintWayDef $Def).plan_card.lines)) {
        $m = [regex]::Match($Text, "(?m)^$([regex]::Escape("$n")):[ \t]*(\S[^\r\n]*)")
        $res["$n"] = if ($m.Success) { $m.Groups[1].Value.Trim() } else { $null }
    }
    return $res
}

# "keine" am Anfang (auch "keine (keine bezahlte Suite)") = nichts, was das Ja des Owners verlangt.
function Test-SprintPlanLineNone([string]$Value) { return ($Value -match '^(?i)keine\b') }

# Weg als Textzeilen fuer Menschen (Weg-Skript und Bericht).
function Format-SprintWay($Way) {
    $L = [System.Collections.Generic.List[string]]::new()
    if ($Way.Normal) {
        $L.Add('Normaler Weg (Plan ablegen mit scripts/dev/sprint_weg.ps1 -Plan), ausgelöst durch:')
        foreach ($k in $Way.Kinds) { $L.Add("- $($k.Name)$(if ($k.Risky) { ' (riskant)' }): $(@($k.Files | Select-Object -First 5) -join ', ')$(if ($k.Files.Count -gt 5) { " und $($k.Files.Count - 5) weitere" })") }
    } else { $L.Add('Kleiner Weg: keine Datei einer Art aus way.kinds.') }
    $L.Add("Riskant: $(if ($Way.Risky) { "ja ($($Way.RiskyKinds -join ', '))" } else { 'nein' })")
    $L.Add("Prüfungen mit Beleg: $($Way.Checks -join ', ')")
    $none = 'nur wenn eine der Zeilen {0} nicht "keine" sagt' -f ($Way.CardLines -join ', ')
    $L.Add("Ja des Owners zum Plan: $(if ($Way.PlanCard) { 'ja (riskant)' } else { $none })")
    return , $L.ToArray()
}
