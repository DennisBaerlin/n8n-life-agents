#Requires -Version 7.6
# sprint_way.ps1 -- Weg eines Arbeitspakets aus config/process.json (surfaces, way): getroffene Arten, riskant ja/nein, Form der
# Pruefung Plan (kurz/voll), Pruefungen mit Beleg-Pflicht, Pflicht-Zeilen des Plans, Plan-Karte. Eingabe: Dateien mit git-Status (A = neu angelegt, sonst geaendert oder geloescht); beim
# Start dazu Muster des Briefs fuer erst entstehende Dateien (Glob, aus Resolve-SprintBriefFiles).
# Dot-sourcen. Aufrufer: scripts/lib/sprint_evidence.ps1, scripts/dev/sprint_way.ps1. Test: scripts/dev/sprint_way_test.ps1.
#
# Bedeutung der Felder: _doc in config/process.json. Arten und Oberflaechen ohne Gross-/Kleinschreibung (-match) wie die Zone:
# Unter Windows meint "Foo" dieselbe Datei, und eine Art zu viel kostet nur eine Pruefung, eine zu wenig liesse eine Aenderung
# ungeprueft durch. Muster des Briefs dagegen exakt (-cmatch): Fuer git ist "Foo" eine andere Datei, und "im Brief" soll eng sein.

. (Join-Path $PSScriptRoot 'process.ps1')

# Die Pruefung am Plan; alle anderen in way.evidence pruefen Code und gelten fuer einen Commit-Bereich.
$SprintPlanCheck = 'plan'

function Get-SprintWayDef($Def) {
    if (-not @($Def.way.kinds | Where-Object { $_ }).Count -or -not @($Def.way.evidence | Where-Object { $_ }).Count -or -not $Def.way.plan_card) {
        throw 'Ablauf-Datei ohne way (kinds, evidence, plan_card): Weg nicht berechenbar.'
    }
    if (-not $Def.way.PSObject.Properties['plan_lines'] -or -not @($Def.way.plan_lines | Where-Object { $_ }).Count) { throw 'Ablauf-Datei ohne way.plan_lines: Pflicht-Zeilen des Plans unbekannt.' }
    if (-not @($Def.surfaces | Where-Object { $_ }).Count) { throw 'Ablauf-Datei ohne surfaces: Weg nicht berechenbar.' }
    # process_test prueft fremde Felder einer Art nicht; ein leeres except liesse die Art unbemerkt wie ohne except wirken.
    foreach ($k in @($Def.way.kinds | Where-Object { $_ -and $_.PSObject.Properties['except'] })) {
        if (-not @($k.except | Where-Object { "$_".Trim() }).Count) { throw "Art $($k.name): except ist leer (Muster fehlen oder Feld weg)." }
    }
    return $Def.way
}

# Art, deren Dateien je einen Beleg "Fall gelaufen" brauchen (Test-SprintMerge, Punkt testrun).
$SprintTestCaseKind = 'test-case'

function ConvertTo-SprintGlobRegex([object[]]$Globs) {
    $g = @($Globs | Where-Object { $_ } | ForEach-Object { ConvertTo-CiGlobRegex "$_" })
    if (-not $g.Count) { return '(?!)' }
    return ($g -join '|')
}

# Muster als Automat: L = ein Zeichen, S = '*' (ohne '/'), D = '**'. '**/' wird O, D, L '/': O verzweigt einmal, bevor ein Zeichen
# gelesen ist, in 'alles samt /' oder 'ganz ueberspringen', wie (?:.*/)? in ConvertTo-CiGlobRegex; ein Sprung aus D heraus fehlt, sonst
# passte 'a/**/b' auf 'a/xb'. Klein geschrieben, weil Arten ohne Gross-/Kleinschreibung gelten.
function ConvertTo-SprintGlobNfa([string]$Glob) {
    $g = $Glob.ToLowerInvariant(); $t = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $g.Length; $i++) {
        if ($g[$i] -ceq '*' -and $i + 1 -lt $g.Length -and $g[$i + 1] -ceq '*') {
            if ($i + 2 -lt $g.Length -and $g[$i + 2] -ceq '/') { $t.Add(@{ k = 'O' }); $t.Add(@{ k = 'D' }); $t.Add(@{ k = 'L'; c = [char]'/' }); $i += 2 } else { $t.Add(@{ k = 'D' }); $i++ }
        } elseif ($g[$i] -ceq '*') { $t.Add(@{ k = 'S' }) } else { $t.Add(@{ k = 'L'; c = $g[$i] }) }
    }
    return , $t.ToArray()
}

function Get-SprintNfaClosure([object[]]$T, [int]$I) {
    $set = [System.Collections.Generic.HashSet[int]]::new(); $stack = [System.Collections.Generic.Stack[int]]::new(); $stack.Push($I)
    while ($stack.Count) {
        $x = $stack.Pop()
        if (-not $set.Add($x) -or $x -ge $T.Count) { continue }
        switch -CaseSensitive ($T[$x].k) { 'S' { $stack.Push($x + 1) } 'D' { $stack.Push($x + 1) } 'O' { $stack.Push($x + 1); $stack.Push($x + 3) } }
    }
    return , @($set)
}

function Get-SprintNfaStep([object[]]$T, [int]$I, [char]$C) {
    if ($I -ge $T.Count) { return , @() }
    switch -CaseSensitive ($T[$I].k) {
        'L' { if ($T[$I].c -ceq $C) { return , @($I + 1) }; return , @() }
        'S' { if ($C -cne '/') { return , @($I) }; return , @() }
        'O' { return , @() }
    }
    return , @($I)
}

# Koennen zwei Muster dieselbe Datei treffen? Schnitt zweier Automaten ueber die Zeichen beider Muster, '/' und ein sonstiges Zeichen.
function Test-SprintGlobOverlap([string]$A, [string]$B) {
    $ta = ConvertTo-SprintGlobNfa $A; $tb = ConvertTo-SprintGlobNfa $B
    $alpha = @(@($ta + $tb | Where-Object { $_.k -ceq 'L' } | ForEach-Object { [string]$_.c }) + @('/', [string][char]1) | Select-Object -Unique)
    $seen = [System.Collections.Generic.HashSet[string]]::new(); $queue = [System.Collections.Generic.Queue[int[]]]::new()
    foreach ($i in (Get-SprintNfaClosure $ta 0)) { foreach ($j in (Get-SprintNfaClosure $tb 0)) { $queue.Enqueue([int[]]@($i, $j)) } }
    while ($queue.Count) {
        $s = $queue.Dequeue()
        if (-not $seen.Add("$($s[0]),$($s[1])")) { continue }
        if ($s[0] -eq $ta.Count -and $s[1] -eq $tb.Count) { return $true }
        foreach ($c in $alpha) {
            foreach ($x in (Get-SprintNfaStep $ta $s[0] ([char]$c))) { foreach ($y in (Get-SprintNfaStep $tb $s[1] ([char]$c))) {
                    foreach ($cx in (Get-SprintNfaClosure $ta $x)) { foreach ($cy in (Get-SprintNfaClosure $tb $y)) { $queue.Enqueue([int[]]@($cx, $cy)) } }
                } }
        }
    }
    return $false
}

# -Glob: $Path ist ein Muster des Briefs fuer erst entstehende Dateien. Es trifft ein Muster mit '*', wenn beide ueberlappen, und einen
# einzelnen Pfad, wenn es ihn trifft und $Known (alle Dateien des Ausgangs-Commits) ihn nicht kennt: Vorhandene Dateien hat
# Resolve-SprintBriefFiles schon als geaendert aufgeloest, als neu angelegt zaehlten sie sonst doppelt.
function Test-SprintMatch([string]$Path, [object[]]$Globs, [bool]$Glob, $Known) {
    if (-not $Glob) { return ($Path -match (ConvertTo-SprintGlobRegex $Globs)) }
    $rx = ConvertTo-CiGlobRegex $Path
    foreach ($g in @($Globs | Where-Object { $_ } | ForEach-Object { "$_" })) {
        if ($g.Contains('*')) { if (Test-SprintGlobOverlap $Path $g) { return $true } }
        elseif ($g -match $rx -and -not ($Known -and $Known.Contains($g))) { return $true }
    }
    return $false
}

# Trifft $Path die Art? -AnyStatus: Muster aus added auch fuer schon vorhandene Dateien (Umfang einer Pruefung, nicht Weg).
# except nimmt nur einzelne Dateien heraus: Ein Brief-Muster mit * kann auch Ausfuehrbares anlegen, und eine Art zu viel kostet nur eine Pruefung.
function Test-SprintKind($Kind, [string]$Path, [bool]$Added, $Def, [switch]$AnyStatus, [switch]$Glob, $Known) {
    if (-not $Glob -and $Kind.PSObject.Properties['except'] -and ($Path -match (ConvertTo-SprintGlobRegex $Kind.except))) { return $false }
    if ($Kind.PSObject.Properties['paths']) { return (Test-SprintMatch $Path $Kind.paths $Glob $Known) }
    if ($Kind.PSObject.Properties['added']) { return (($Added -or $AnyStatus) -and (Test-SprintMatch $Path $Kind.added $Glob $Known)) }
    switch ("$($Kind.from)") {
        'surfaces' { return (Test-SprintMatch $Path @($Def.surfaces | ForEach-Object { $_.paths }) $Glob $Known) }
        'protected_zone' { if ($Glob) { return (Test-SprintMatch $Path @((Get-ProtectedZone $Def).include.path) $true $Known) }; return (Test-ProtectedPath $Path $Def) }
    }
    throw "Art $($Kind.name): unbekannte Quelle '$($Kind.from)'."
}

function Test-SprintStateTable([string]$Path, $Def, [bool]$Glob, $Known) {
    return (Test-SprintMatch $Path @($Def.surfaces | Where-Object { $_.PSObject.Properties['state_table'] -and $_.state_table } | ForEach-Object { $_.paths }) $Glob $Known)
}

# $Files: Objekte mit Path und Status, beim Start auch Glob und Known (Resolve-SprintBriefFiles). Ergebnis: Kinds (Name, Risky, Files), Normal
# (eine Art getroffen; Spalte way der Messreihe), Risky, RiskyKinds, StateTable, Checks (Pruefungen mit Beleg-Pflicht), PlanForm (short/full
# aus full_when der Pruefung Plan), PlanCard (Ja des Owners wegen der Arten), CardLines (Plan-Zeilen, die das Ja ebenfalls verlangen).
function Get-SprintWay($Def, [object[]]$Files) {
    $w = Get-SprintWayDef $Def
    $files = @($Files | Where-Object { $_ })
    $kinds = @(foreach ($k in $w.kinds) {
            $hit = @($files | Where-Object { Test-SprintKind $k $_.Path ($_.Status -eq 'A') $Def -Glob:([bool]$_.Glob) -Known $_.Known } | ForEach-Object { $_.Path })
            if ($hit.Count) { [pscustomobject]@{ Name = "$($k.name)"; Risky = [bool]($k.PSObject.Properties['risky'] -and $k.risky); Files = $hit } }
        })
    $riskyKinds = @($kinds | Where-Object Risky | ForEach-Object Name)
    $flags = @{ always = $true; risky = [bool]$riskyKinds.Count; state_table = [bool]@($files | Where-Object { Test-SprintStateTable $_.Path $Def ([bool]$_.Glob) $_.Known }).Count }
    $names = @($kinds | ForEach-Object Name)
    $when = { param($List) foreach ($x in @($List)) { if ($(if ($flags.ContainsKey("$x")) { $flags["$x"] } else { $names -ccontains "$x" })) { return $true } }; return $false }
    return [pscustomobject]@{
        Kinds = $kinds; Normal = [bool]$kinds.Count; Risky = $flags.risky; RiskyKinds = $riskyKinds; StateTable = $flags.state_table
        Checks = @($w.evidence | Where-Object { & $when $_.when } | ForEach-Object { "$($_.check)" })
        PlanForm = $(if (& $when @($w.evidence | Where-Object { "$($_.check)" -ceq $SprintPlanCheck } | ForEach-Object { $_.full_when })) { 'full' } else { 'short' })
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

# Dateien des Briefs gegen einen Commit: Jede Datei, die ein Muster trifft, gilt als geaendert; eine einzeln genannte Datei ohne
# Treffer als neu angelegt (Status A). Ein Muster mit '*' kann dazu neue Dateien anlegen: Es kommt selbst als Eintrag mit Status A
# und Glob dazu, damit added (neuer Agent, neues Werkzeug, neues Paket) schon beim Start greift. Known: Dateien des Commits, ohne
# Gross-/Kleinschreibung wie die Arten.
function Resolve-SprintBriefFiles([string]$RepoDir, [string]$Commit, [string[]]$Patterns) {
    $tree = @(& git -C $RepoDir -c core.quotepath=false ls-tree -r --name-only $Commit)
    if ($LASTEXITCODE -ne 0) { throw "git ls-tree $Commit fehlgeschlagen (Exit $LASTEXITCODE)." }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $known = [System.Collections.Generic.HashSet[string]]::new([string[]]$tree, [System.StringComparer]::OrdinalIgnoreCase)
    $out = foreach ($p in @($Patterns | Where-Object { $_ })) {
        $rx = ConvertTo-CiGlobRegex $p
        $hits = @($tree -cmatch $rx)
        foreach ($h in $hits) { if ($seen.Add($h)) { [pscustomobject]@{ Path = $h; Status = 'M'; Glob = $false } } }
        $glob = $p.Contains('*')
        if (($glob -or -not $hits.Count) -and $seen.Add($p)) { [pscustomobject]@{ Path = $p; Status = 'A'; Glob = $glob; Known = $(if ($glob) { $known }) } }
    }
    return @($out)
}

# Plan-Zeile <Name>: in jeder Form, in der ein Plan sie schreibt (nackt, fett, Aufzaehlung, Ueberschrift, Tabelle,
# gross oder klein geschrieben);
# sonst zaehlte eine fette Zeile Kosten als fehlend.
function Get-SprintPlanLineValue([string]$Text, [string]$Name) {
    $m = [regex]::Match($Text, "(?im)^[ \t\-\*>#|]*$([regex]::Escape($Name))\**[ \t]*[:|]\**[ \t]*(\S[^\r\n]*)")
    if (-not $m.Success) { return $null }
    $v = $m.Groups[1].Value.Trim().TrimEnd('|', ' ', "`t").Trim()
    return $(if ($v) { $v } else { $null })
}

# Zeilen "Kosten:" usw. eines Plans (Namen aus way.plan_card.lines) -> geordnete Tabelle Name -> Wert; fehlende Zeile = $null.
function Get-SprintPlanLines([string]$Text, $Def) {
    $res = [ordered]@{}
    foreach ($n in @((Get-SprintWayDef $Def).plan_card.lines)) { $res["$n"] = Get-SprintPlanLineValue $Text "$n" }
    return $res
}

# Pflicht-Zeilen beim Ablegen (way.plan_card.lines und way.plan_lines), die im Plan fehlen; Get-SprintPlanLines bleibt bei
# plan_card.lines, sonst verlangte jeder Plan das Ja des Owners ("Vorhandenes:" sagt nie "keine").
function Get-SprintPlanMissing([string]$Text, $Def) {
    $w = Get-SprintWayDef $Def
    foreach ($n in @(@($w.plan_card.lines) + @($w.plan_lines) | ForEach-Object { "$_" })) {
        if (-not (Get-SprintPlanLineValue $Text $n)) { $n }
    }
}

# "keine" am Anfang (auch "keine (keine bezahlte Suite)") = nichts, was das Ja des Owners verlangt.
function Test-SprintPlanLineNone([string]$Value) { return ($Value -match '^(?i)keine\b') }

# Weg als Textzeilen fuer Menschen (Weg-Skript und Bericht).
function Format-SprintWay($Way) {
    $L = [System.Collections.Generic.List[string]]::new()
    $L.Add('Plan ablegen vor dem Bau (scripts/dev/sprint_way.ps1 -Plan), bei kleinen in wenigen Sätzen.')
    $form = if ($Way.PlanForm -ceq 'full') { 'voll (Prüfliste und vierte Frage, höchstens zwei Runden)' } else { 'kurz (vier Fragen, eine Runde)' }
    $L.Add("Prüfung Plan: $form$(if ($Way.StateTable) { ', dazu die Zustands-Tabelle' })")
    if ($Way.Normal) {
        $L.Add('Arten:')
        foreach ($k in $Way.Kinds) { $L.Add("- $($k.Name)$(if ($k.Risky) { ' (riskant)' }): $(@($k.Files | Select-Object -First 5) -join ', ')$(if ($k.Files.Count -gt 5) { " und $($k.Files.Count - 5) weitere" })") }
    } else { $L.Add('Arten: keine') }
    $L.Add("Riskant: $(if ($Way.Risky) { "ja ($($Way.RiskyKinds -join ', '))" } else { 'nein' })")
    $L.Add("Prüfungen mit Beleg: $($Way.Checks -join ', ')")
    if (@($Way.Kinds | Where-Object { $_.Name -ceq $SprintTestCaseKind }).Count) { $L.Add('Fall-Beleg: ja (je neue oder geänderte Fall-Datei, scripts/dev/sprint_evidence.ps1 -TestFile)') }
    $none = 'nur wenn eine der Zeilen {0} nicht "keine" sagt' -f ($Way.CardLines -join ', ')
    $L.Add("Ja des Owners zum Plan: $(if ($Way.PlanCard) { 'ja (riskant)' } else { $none })")
    return , $L.ToArray()
}
