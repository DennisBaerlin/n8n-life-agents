#Requires -Version 7.6
# script_loads.ps1 -- erkennt, welche getrackten Skripte ein Skript laedt oder startet (Get-LoadedScripts). Dot-sourcen.
# Nutzer: scripts/dev/process_test.ps1 (Ladekette der geschuetzten Zone), scripts/dev/local_runs_test.ps1 (wer Test-DB oder
# Test-Verbund startet).

# Skripte, die ein Skript laedt oder ausfuehrt. Erkannt: Ziel von . und &, ein Skript als Befehl, Wert hinter -File, Argumente von
# pwsh/bash/Start-Process (auch Pfade in einem -Command-Text), -FilePath von Start-Job/Invoke-Command. Variablen darin loesen sich
# ueber Zuweisungen, Parameter-Vorgaben, foreach und die Aufrufe dateilokaler Funktionen auf, im Zweifel zu weit. Nicht erkennbar:
# ein erst zur Laufzeit zusammengesetzter Dateiname ("$name.ps1"), ein Pfad aus der Pipeline ($_), Befehlstexte an einen Shell,
# der in einer Variablen steht, oder an ProcessStartInfo, und in Shell-Skripten ein Pfad, der nur in einer Variablen steht.
function Get-LoadedScripts([string]$File, [string]$Text, [string[]]$Scripts) {
    $pathToken = '[\w$./\\{}:-]+\.(ps1|sh)\b'
    # Pfad-Literal -> getrackte Skripte: zuerst relativ zum Ordner des Aufrufers, dann ab der Wurzel, sonst jede Datei, deren Pfad so endet.
    # Haengt das Literal direkt an $PSScriptRoot, gilt genau der Ordner des Aufrufers. Sonst meint ein nackter Dateiname jede
    # gleichnamige Datei: aus welchem Ordner geladen wird, zeigt er nicht.
    $resolve = {
        param([string]$literal, [bool]$anchored)
        $l = $literal -replace '\\', '/' -replace '^.*\$(\(.*\)|\{[^}]*\}|[\w:]+)/', '' -replace '^/+', ''
        if ($l -notmatch '\.(ps1|sh)$' -or $l -match '\s') { return }
        # Ohne Gross-/Kleinschreibung: Windows laedt die Datei auch bei abweichender Schreibweise.
        if (-not $anchored -and $l -notmatch '/') { return $Scripts | Where-Object { $_ -eq $l -or $_.EndsWith("/$l", [StringComparison]::OrdinalIgnoreCase) } }
        $segs = [System.Collections.Generic.List[string]]::new()
        foreach ($s in "$((Split-Path $File -Parent) -replace '\\', '/')/$l" -split '/') {
            if ($s -eq '..') { if ($segs.Count) { $segs.RemoveAt($segs.Count - 1) } } elseif ($s -and $s -ne '.') { $segs.Add($s) }
        }
        $near = $segs -join '/'
        if ($near -in $Scripts) { return $Scripts -eq $near }
        if ($anchored) { return }
        $plain = $l -replace '^(\.\./|\./)+', ''
        if ($plain -in $Scripts) { return $Scripts -eq $plain }
        $Scripts | Where-Object { $_.EndsWith("/$plain", [StringComparison]::OrdinalIgnoreCase) }
    }
    $found = @()
    if ($File -like '*.sh') {
        foreach ($line in $Text -split "`r?`n") {
            # Interpreter als eigenes Wort (die Endung .sh zaehlt nicht), '.'-Laden oder ein Pfad dort, wo ein Befehl steht.
            $start = '(^|&&|\|\||;|\bthen\b|\bdo\b|\bif\b|!)\s*'
            if ($line -match '^\s*(#|(echo|printf)\b[^|&;]*$)' -or $line -notmatch "(?<![.\w-])(pwsh|powershell|bash|sh|source)(\.exe)?(?![\w.-])|$start\.\s|$start(exec\s+)?`"?(\.{1,2}/|\`$\{?\w+\}?/)[^\s`"]*\.(ps1|sh)\b") { continue }
            foreach ($m in [regex]::Matches($line, $pathToken)) { $found += & $resolve $m.Value }
        }
    } else {
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
        # Ohne Bereichs-Vorsatz: $script:lib und $lib sind dieselbe Variable.
        $varName = { param($v) $v.VariablePath.UserPath -replace '^(script|global|local|private):', '' }
        # Ein Gang ueber den Baum sortiert alle Knoten nach Art; jeder weitere FindAll mit Skriptblock kostet je Knoten einen Aufruf
        # (bei grossen Skripten Sekunden). Texte und Variablen eines Teilbaums findet $inside danach ueber die Zeichen-Spanne.
        $bin = @{}
        foreach ($k in 'AssignmentStatementAst', 'ForEachStatementAst', 'ParameterAst', 'CommandAst', 'FunctionDefinitionAst', 'VariableExpressionAst', 'String') { $bin[$k] = [System.Collections.Generic.List[object]]::new() }
        $null = $ast.FindAll({ param($n)
                $k = $n.GetType().Name
                if ($k -in 'StringConstantExpressionAst', 'ExpandableStringExpressionAst') { $bin['String'].Add($n) } elseif ($bin.ContainsKey($k)) { $bin[$k].Add($n) }
                $false }, $true)
        foreach ($k in 'VariableExpressionAst', 'String') { $bin[$k].Sort([Comparison[object]] { param($x, $y) $x.Extent.StartOffset.CompareTo($y.Extent.StartOffset) }) }
        # Knoten im Teilbaum von $Node: Start und Ende liegen in seiner Spanne (ein Baum hat keine ueberlappenden Geschwister).
        # $List ist nach Start sortiert; die Suche beginnt per Halbierung beim ersten Start in der Spanne.
        $inside = {
            param($List, $Node)
            $s = $Node.Extent.StartOffset; $e = $Node.Extent.EndOffset; $lo = 0; $hi = $List.Count
            while ($lo -lt $hi) { $mid = [int][Math]::Floor(($lo + $hi) / 2); if ($List[$mid].Extent.StartOffset -lt $s) { $lo = $mid + 1 } else { $hi = $mid } }
            for ($i = $lo; $i -lt $List.Count -and $List[$i].Extent.StartOffset -le $e; $i++) { if ($List[$i].Extent.EndOffset -le $e) { $List[$i] } }
        }
        $values = @{}
        foreach ($a in $bin['AssignmentStatementAst']) {
            foreach ($v in @(& $inside $bin['VariableExpressionAst'] $a.Left)) { $values[(& $varName $v)] += @($a.Right) }
        }
        foreach ($f in $bin['ForEachStatementAst']) { $values[(& $varName $f.Variable)] += @($f.Condition) }
        foreach ($p in $bin['ParameterAst']) { if ($p.DefaultValue) { $values[(& $varName $p.Name)] += @($p.DefaultValue) } }
        $commands = @($bin['CommandAst'])
        # Wie -eq ohne Gross-/Kleinschreibung: Die Hashtable vergleicht Schluessel ebenso.
        $byName = @{}
        foreach ($c in $commands) { $byName[$c.CommandElements[0].Extent.Text] += @($c) }
        foreach ($fn in $bin['FunctionDefinitionAst']) {
            $params = @($fn.Parameters) + @($fn.Body.ParamBlock.Parameters) | Where-Object { $_ }
            foreach ($call in @($byName[$fn.Name] | Where-Object { $_ })) {
                foreach ($p in $params) { $values[(& $varName $p.Name)] += @($call.CommandElements | Select-Object -Skip 1) }
            }
        }
        $todo = [System.Collections.Generic.Queue[object]]::new()
        foreach ($c in $commands) {
            $els = @($c.CommandElements)
            if ($c.InvocationOperator -ne 'Unknown') { $todo.Enqueue($els[0]) }
            $name = $els[0].Extent.Text
            if ($name -match '\.(ps1|sh)[''"]?$') { $todo.Enqueue($els[0]) }
            $shell = $name -match '^(pwsh|powershell|bash|sh)(\.exe)?$'
            # Mit -File ist alles andere ein Argument des Ziels, also nur genannt.
            if (($shell -and -not @($els | Where-Object { $_.Extent.Text -match '^[''"]?-File[''"]?$' }).Count) -or $name -eq 'Start-Process') { $els | Select-Object -Skip 1 | ForEach-Object { $todo.Enqueue($_) } }
            for ($i = 0; $i -lt $els.Count - 1; $i++) {
                $flag = $els[$i].Extent.Text
                if ($flag -match '^[''"]?-File[''"]?$' -or ($flag -eq '-FilePath' -and $name -in 'Start-Job', 'Invoke-Command')) { $todo.Enqueue($els[$i + 1]) }
                if ($shell -and $flag -match '^-(Command|c)$') {
                    $texts = @($els[$i + 1].Extent.Text) + @(& $inside $bin['VariableExpressionAst'] $els[$i + 1] | ForEach-Object { $values[(& $varName $_)] } | Where-Object { $_ } | ForEach-Object { $_.Extent.Text })
                    foreach ($m in [regex]::Matches($texts -join ' ', $pathToken)) { $found += & $resolve $m.Value }
                }
            }
        }
        foreach ($list in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ArrayLiteralAst] }, $true)) {
            $els = @($list.Elements)
            for ($i = 0; $i -lt $els.Count - 1; $i++) { if ($els[$i].Extent.Text -match '^[''"]-File[''"]$') { $todo.Enqueue($els[$i + 1]) } }
        }
        $seen = @{}
        # Ein Knoten liefert bei jedem Besuch dasselbe; ein zweiter Besuch kostet nur Zeit.
        $done = [System.Collections.Generic.HashSet[object]]::new([System.Collections.Generic.ReferenceEqualityComparer]::Instance)
        while ($todo.Count) {
            $node = $todo.Dequeue()
            if (-not $done.Add($node)) { continue }
            foreach ($s in @(& $inside $bin['String'] $node)) {
                $join = $s.Parent -as [System.Management.Automation.Language.CommandAst]
                # Nur verankert, wenn nach $PSScriptRoot keine weitere Variable folgt.
                $rest = $s.Value -replace '^\$(PSScriptRoot|\(\$PSScriptRoot\))[\\/]', ''
                $anchored = $rest -notmatch '\$' -and ($rest -cne $s.Value -or ($join -and $join.CommandElements.Count -ge 3 -and
                        $join.CommandElements[0].Extent.Text -eq 'Join-Path' -and $join.CommandElements[1].Extent.Text -eq '$PSScriptRoot' -and $join.CommandElements[2] -eq $s))
                $found += & $resolve $s.Value $anchored
            }
            foreach ($v in @(& $inside $bin['VariableExpressionAst'] $node)) {
                $name = & $varName $v
                # Ein Skriptblock in einer Variablen traegt seine Befehle selbst in $commands; seine Texte sind nur genannt.
                if (-not $seen[$name]) { $seen[$name] = $true; foreach ($value in $values[$name]) { if ($value -and $value.Extent.Text -notmatch '^\{') { $todo.Enqueue($value) } } }
            }
        }
    }
    return @($found | Where-Object { $_ -and $_ -ne $File } | Sort-Object -Unique)
}
