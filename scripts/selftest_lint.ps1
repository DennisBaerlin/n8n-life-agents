#Requires -Version 7.6
# selftest_lint.ps1 -- Waechter gegen Tests, die nie rot werden koennen (hartes Gate, keine Ausnahmeliste, keine Zeilen-Marker).
# Ein Test, der bei jedem Stand gruen ist, beweist nichts und faellt erst auf, wenn jemand ihn liest. Regeln:
#   (D1) tests/db/**/test_*.sql ohne bedingte Pruefung (RAISE EXCEPTION oder ASSERT ausserhalb von Kommentaren).
#   (D2) tests/db/**/test_*.sql ohne PASS-Notice (RAISE NOTICE '...PASS...'): db_test zaehlt nur ERROR-Zeilen, ohne Notice
#        ist "kein Fehler" nicht von "nichts geprueft" zu unterscheiden.
#   (D3) DO-Block, dessen Pruefungen alle in einer Schleife ueber eine Abfrage stehen (FOR x IN SELECT|EXECUTE|WITH|( ... LOOP):
#        bei leerer Menge laeuft keine Pruefung. Abhilfe: davor eine Pruefung, dass die Menge nicht leer ist.
#        Zahlen-, WHILE- und FOREACH-Schleifen zaehlen nicht als Bestands-Schleife.
#   (D4) DO-Block mit PASS-Notice, aber ohne Pruefung im selben Block (pauschales PASS).
#   (K)  konstante Pruefung in PowerShell-Tests (scripts/dev/*_test.ps1, tests/**/*.ps1): Assert-*/Check-Aufruf mit $true als
#        Argument, if ($true) / if (1).
#   (L)  jedes scripts/*_lint.ps1 hat einen Selbsttest scripts/dev/<name>_test.ps1 mit mindestens einem erwartet roten und einem
#        erwartet gruenen Fall (Test-LintCase direkt oder ueber eine Hilfsfunktion, die es ruft; gezaehlt werden $true/$false
#        im Aufruf), oder eingebaute Selbst-Asserts (Meldungstext "SELBST-ASSERT" wie doc_lint und contract_lint).
#   (A)  eine Ausnahmeliste (Pfad mit "allowlist") wird nur gelesen, wenn sie da ist (if (Test-Path ...)): fehlt die Datei,
#        bleibt die Liste still leer. Abhilfe: scripts/lib/lint_allowlist.ps1 oder Abbruch bei fehlender Datei.
#   (W)  fester Sleep in Tests (tests/**/*.sh, tests/**/*.ps1, scripts/dev/*_test.ps1): ein Sleep ausserhalb einer Schleife
#        wartet auf Zeit statt auf eine Bedingung (Wackler unter Last, Zeitverlust sonst). Abhilfe: in einer Warte-Schleife pruefen.
#   (S)  Skip-Ausgabe ("SKIP" in einem Text) in PowerShell-Tests ausserhalb des Bausteins Skip-TestCase (scripts/lib/test_common.ps1):
#        nur der Baustein wertet einen Skip in der CI als Fehler.
# Aufruf: .\scripts\selftest_lint.ps1 [-Root <Baum>]   (-Root nur fuer scripts/dev/selftest_lint_test.ps1)
# Exit-Code = Anzahl Funde (hoechstens 255). Kein Docker, kein Netz.
param([string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail([string]$Rel, [string]$Msg) { Write-Host "  [FAIL] ${Rel}: $Msg" -ForegroundColor Red; $script:fails++ }

if ($Root) {
    $Root = (Resolve-Path $Root).Path
    $files = @(Get-ChildItem $Root -Recurse -File | ForEach-Object { [System.IO.Path]::GetRelativePath($Root, $_.FullName).Replace('\', '/') })
} else {
    $Root = (git -C $PSScriptRoot rev-parse --show-toplevel)
    if ($LASTEXITCODE -ne 0) { throw 'selftest_lint: git rev-parse fehlgeschlagen' }
    $files = @(git -C $Root ls-files)
    if ($LASTEXITCODE -ne 0) { throw 'selftest_lint: git ls-files fehlgeschlagen' }
}
function Read-Text([string]$Rel) { [System.IO.File]::ReadAllText((Join-Path $Root $Rel), $u8) }
function Get-LineNo([string]$Text, [int]$Index) { ($Text.Substring(0, $Index) -split "`n").Count }

# SQL ohne Kommentare; Keep behaelt Text-Literale, Blank ersetzt ihren Inhalt durch Leerzeichen (Positionen bleiben gleich).
# Dollar-Quotes gelten als Code: in Testdateien sind sie DO-Rumpf.
function Get-SqlCode([string]$Sql) {
    $keep = [System.Text.StringBuilder]::new($Sql.Length); $blank = [System.Text.StringBuilder]::new($Sql.Length)
    $i = 0; $n = $Sql.Length
    while ($i -lt $n) {
        $c = $Sql[$i]
        if ($c -eq '-' -and $i + 1 -lt $n -and $Sql[$i + 1] -eq '-') {
            while ($i -lt $n -and $Sql[$i] -ne "`n") { [void]$keep.Append(' '); [void]$blank.Append(' '); $i++ }
            continue
        }
        if ($c -eq '/' -and $i + 1 -lt $n -and $Sql[$i + 1] -eq '*') {
            while ($i -lt $n -and -not ($Sql[$i] -eq '*' -and $i + 1 -lt $n -and $Sql[$i + 1] -eq '/')) {
                $ch = if ($Sql[$i] -eq "`n") { "`n" } else { ' ' }; [void]$keep.Append($ch); [void]$blank.Append($ch); $i++
            }
            if ($i -lt $n) { [void]$keep.Append('  '); [void]$blank.Append('  '); $i += 2 }
            continue
        }
        if ($c -eq "'") {
            [void]$keep.Append($c); [void]$blank.Append($c); $i++
            while ($i -lt $n) {
                if ($Sql[$i] -eq "'" -and $i + 1 -lt $n -and $Sql[$i + 1] -eq "'") { [void]$keep.Append("''"); [void]$blank.Append('  '); $i += 2; continue }
                if ($Sql[$i] -eq "'") { break }
                $ch = $Sql[$i]; [void]$keep.Append($ch); [void]$blank.Append($(if ($ch -eq "`n") { "`n" } else { ' ' })); $i++
            }
            if ($i -lt $n) { [void]$keep.Append("'"); [void]$blank.Append("'"); $i++ }
            continue
        }
        [void]$keep.Append($c); [void]$blank.Append($c); $i++
    }
    return @{ Keep = $keep.ToString(); Blank = $blank.ToString() }
}
$rxCheck = [regex]'(?i)\bRAISE\s+EXCEPTION\b|\bASSERT\b'
$rxPass = [regex]"(?i)\bRAISE\s+NOTICE\s+'[^']*PASS"
$rxDo = [regex]'(?is)\bDO\s+(\$\w*\$)(.*?)\1'
$rxLoopTok = [regex]'(?i)\bEND\s+LOOP\b|\bLOOP\b|\bRAISE\s+EXCEPTION\b|\bASSERT\b'

# --- D1-D4: DB-Testdateien ---
foreach ($rel in ($files | Where-Object { $_ -match '^tests/db/(.+/)?test_[^/]*\.sql$' })) {
    $code = Get-SqlCode (Read-Text $rel)
    if (-not $rxCheck.IsMatch($code.Blank)) { Fail $rel '(D1) keine Pruefung (RAISE EXCEPTION oder ASSERT) -- der Test ist bei jedem Stand gruen.' }
    if (-not $rxPass.IsMatch($code.Keep)) { Fail $rel "(D2) keine PASS-Notice (RAISE NOTICE '... PASS ...') -- ohne sie ist 'nichts geprueft' nicht von 'gruen' zu unterscheiden." }
    foreach ($m in $rxDo.Matches($code.Blank)) {
        $body = $m.Groups[2].Value; $bodyKeep = $code.Keep.Substring($m.Groups[2].Index, $body.Length)
        $line = Get-LineNo $code.Blank $m.Index
        $stack = [System.Collections.Generic.List[bool]]::new(); $inLoop = 0; $outLoop = 0
        foreach ($t in $rxLoopTok.Matches($body)) {
            $tok = $t.Value
            if ($tok -match '(?i)^END') { if ($stack.Count) { $stack.RemoveAt($stack.Count - 1) }; continue }
            if ($tok -match '(?i)^LOOP$') {
                $pre = $body.Substring(0, $t.Index)
                $f = [regex]::Matches($pre, '(?i)\bFOR\b')
                $isQuery = $false
                if ($f.Count) {
                    $seg = $pre.Substring($f[$f.Count - 1].Index)
                    if ($seg -notmatch ';' -and $seg -notmatch '(?i)\bLOOP\b') { $isQuery = $seg -match '(?is)^FOR\s+.+?\s+IN\s+(SELECT|EXECUTE|WITH|\()' }
                }
                $stack.Add($isQuery); continue
            }
            if ($stack.Contains($true)) { $inLoop++ } else { $outLoop++ }
        }
        if ($inLoop -gt 0 -and $outLoop -eq 0) { Fail "${rel}:$line" '(D3) alle Pruefungen des Blocks stehen in einer Schleife ueber eine Abfrage -- bei leerer Menge prueft er nichts; davor pruefen, dass die Menge nicht leer ist.' }
        if ($inLoop + $outLoop -eq 0 -and $rxPass.IsMatch($bodyKeep)) { Fail "${rel}:$line" '(D4) PASS-Notice in einem Block ohne Pruefung -- PASS nur nach einer Pruefung melden.' }
    }
}

# --- PowerShell-Dateien: K, A, W, S ---
function Get-Ast([string]$Rel) {
    $tk = $null; $er = $null
    return [System.Management.Automation.Language.Parser]::ParseInput((Read-Text $Rel), [ref]$tk, [ref]$er)
}
function Test-IsConst($A) {
    ($A -is [System.Management.Automation.Language.VariableExpressionAst] -and $A.VariablePath.UserPath -eq 'true') -or
    ($A -is [System.Management.Automation.Language.ConstantExpressionAst] -and "$($A.Value)" -eq '1')
}
function Test-InLoop($A) {
    $p = $A.Parent
    while ($p) { if ($p -is [System.Management.Automation.Language.LoopStatementAst]) { return $true }; $p = $p.Parent }
    return $false
}
$isPsTest = { param($r) $r -match '^scripts/dev/[^/]+_test\.ps1$' -or $r -match '^tests/.+\.ps1$' }
# Bedingungs-Parameter: ein Parameter, den die Funktion selbst als Bedingung prueft (if ($p) / if (-not $p)); nur dort ist ein
# festes $true eine konstante Pruefung. Ein $true als erwarteter Wert (Assert-Case 'x' $true) ist kein Fund.
# Ergebnis: Funktionsname -> @{ Pos = <Index unter den Positionsparametern>; Name = <Parametername> }.
function Get-CondParams($Ast) {
    $res = @{}
    foreach ($fd in $Ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        $ps = if ($fd.Body.ParamBlock) { @($fd.Body.ParamBlock.Parameters) } elseif ($fd.Parameters) { @($fd.Parameters) } else { @() }
        for ($k = 0; $k -lt $ps.Count; $k++) {
            $pn = $ps[$k].Name.VariablePath.UserPath
            $rx = '^\s*(-not\s+|!\s*)?\$' + [regex]::Escape($pn) + '\s*$'
            $used = $fd.Body.Find({ param($x) $x -is [System.Management.Automation.Language.IfStatementAst] -and @($x.Clauses | Where-Object { $_.Item1.Extent.Text -match $rx }).Count }.GetNewClosure(), $true)
            if ($used) { $res[$fd.Name] = @{ Pos = $k; Name = $pn } }
        }
    }
    return $res
}
$condCommon = @{}
if ($files -contains 'scripts/lib/test_common.ps1') { $condCommon = Get-CondParams (Get-Ast 'scripts/lib/test_common.ps1') }
foreach ($rel in ($files | Where-Object { $_ -match '\.ps1$' })) {
    $psTest = & $isPsTest $rel
    $inScripts = $rel -match '^scripts/'
    if (-not $psTest -and -not $inScripts) { continue }
    $ast = Get-Ast $rel
    if ($psTest) {
        # K: konstante Pruefung (nur am Bedingungs-Parameter einer pruefenden Hilfsfunktion)
        $cond = @{} + $condCommon; $local = Get-CondParams $ast; foreach ($k in $local.Keys) { $cond[$k] = $local[$k] }
        foreach ($c in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $name = $c.GetCommandName()
            if ($name -and $cond.ContainsKey($name)) {
                $cp = $cond[$name]; $pos = [System.Collections.Generic.List[object]]::new(); $named = $null
                $els = @($c.CommandElements | Select-Object -Skip 1)
                for ($j = 0; $j -lt $els.Count; $j++) {
                    $e = $els[$j]
                    if ($e -is [System.Management.Automation.Language.CommandParameterAst]) {
                        $v = $e.Argument; if (-not $v -and $j + 1 -lt $els.Count) { $j++; $v = $els[$j] }
                        if ($e.ParameterName -eq $cp.Name) { $named = $v }
                        continue
                    }
                    $pos.Add($e)
                }
                $arg = if ($named) { $named } elseif ($pos.Count -gt $cp.Pos) { $pos[$cp.Pos] } else { $null }
                if ($arg -is [System.Management.Automation.Language.ParenExpressionAst] -and $arg.Pipeline.PipelineElements.Count -eq 1 -and
                    $arg.Pipeline.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) { $arg = $arg.Pipeline.PipelineElements[0].Expression }
                if ($arg -and (Test-IsConst $arg)) { Fail "${rel}:$($c.Extent.StartLineNumber)" "(K) konstante Pruefung in '$name' -- der Fall ist immer gruen; die echte Bedingung pruefen." }
            }
            if ($name -and $name -match '^(Start-Sleep|sleep)$' -and -not (Test-InLoop $c)) {
                Fail "${rel}:$($c.Extent.StartLineNumber)" '(W) fester Sleep ausserhalb einer Warte-Schleife -- auf die Bedingung warten statt auf Zeit.'
            }
        }
        foreach ($i in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.IfStatementAst] }, $true)) {
            foreach ($cl in $i.Clauses) {
                $pe = $cl.Item1
                if ($pe -is [System.Management.Automation.Language.PipelineAst] -and $pe.PipelineElements.Count -eq 1 -and
                    $pe.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst] -and (Test-IsConst $pe.PipelineElements[0].Expression)) {
                    Fail "${rel}:$($i.Extent.StartLineNumber)" '(K) konstante Pruefung if ($true)/if (1) -- der Zweig laeuft immer.'
                }
            }
        }
        # S: Skip-Ausgabe ausserhalb des Bausteins
        foreach ($s in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $x -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true)) {
            if ($s.Value -cmatch '\bSKIP\b') {
                $fn = $s.Parent; while ($fn -and $fn -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fn = $fn.Parent }
                if (-not ($fn -and $fn.Name -eq 'Skip-TestCase')) { Fail "${rel}:$($s.Extent.StartLineNumber)" '(S) Skip-Ausgabe von Hand -- Skip-TestCase -Reason <Klasse> verwenden (scripts/lib/test_common.ps1), nur der Baustein macht einen Skip in der CI rot.' }
            }
        }
    }
    if ($inScripts -and -not $psTest) {
        # A: Ausnahmeliste nur gelesen, wenn vorhanden
        $alVars = @{}
        foreach ($as in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
            if ($as.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $as.Right.Extent.Text -match '(?i)allowlist') { $alVars[$as.Left.VariablePath.UserPath] = $true }
        }
        foreach ($i in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.IfStatementAst] }, $true)) {
            foreach ($cl in $i.Clauses) {
                $cmd = $cl.Item1.Find({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -eq 'Test-Path' }, $true)
                if (-not $cmd) { continue }
                if ($cl.Item1.Extent.Text -match '^\s*-not\b|^\s*!') { continue }
                $arg = @($cmd.CommandElements | Select-Object -Skip 1 | Where-Object { $_ -isnot [System.Management.Automation.Language.CommandParameterAst] })
                if (-not $arg.Count) { continue }
                $a = $arg[0]
                $hit = ($a -is [System.Management.Automation.Language.VariableExpressionAst] -and $alVars[$a.VariablePath.UserPath]) -or ($a.Extent.Text -match '(?i)allowlist')
                if ($hit) { Fail "${rel}:$($i.Extent.StartLineNumber)" '(A) Ausnahmeliste nur gelesen, wenn vorhanden -- fehlt sie, bleibt sie still leer; scripts/lib/lint_allowlist.ps1 nutzen oder abbrechen.' }
            }
        }
    }
}

# --- W: fester Sleep in Shell-Tests ---
foreach ($rel in ($files | Where-Object { $_ -match '^tests/.+\.sh$' })) {
    $depth = 0; $no = 0
    foreach ($raw in ((Read-Text $rel) -split "`n")) {
        $no++
        $l = [regex]::Replace($raw, "'[^']*'|`"(?:[^`"\\]|\\.)*`"", '""')
        $l = [regex]::Replace($l, '(^|\s)#.*$', '')
        foreach ($t in [regex]::Matches($l, '(?<![\w-])(do|done|sleep)(?![\w-])')) {
            switch ($t.Value) {
                'do' { $depth++ }
                'done' { if ($depth -gt 0) { $depth-- } }
                'sleep' { if ($depth -eq 0) { Fail "${rel}:$no" '(W) fester Sleep ausserhalb einer Warte-Schleife -- auf die Bedingung warten statt auf Zeit.' } }
            }
        }
    }
}

# --- L: Selbsttest je Lint ---
foreach ($rel in ($files | Where-Object { $_ -match '^scripts/[^/]+_lint\.ps1$' })) {
    $base = [System.IO.Path]::GetFileNameWithoutExtension($rel)
    $testRel = "scripts/dev/${base}_test.ps1"
    if ($files -notcontains $testRel) {
        if ((Read-Text $rel) -cmatch 'SELBST-ASSERT') { continue }
        Fail $rel "(L) kein Selbsttest ($testRel) und keine eingebauten Selbst-Asserts -- ein Pruefer ohne roten Fall kann still kaputt sein."
        continue
    }
    $tast = Get-Ast $testRel
    $wrappers = @('Test-LintCase')
    foreach ($fd in $tast.FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        if ($fd.Body.Find({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -eq 'Test-LintCase' }, $true)) { $wrappers += $fd.Name }
    }
    $red = 0; $green = 0; $calls = 0
    foreach ($c in $tast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $wrappers -contains $x.GetCommandName() }, $true)) {
        $fd = $c.Parent; while ($fd -and $fd -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $fd = $fd.Parent }
        if ($fd -and $wrappers -contains $fd.Name) { continue }
        $calls++
        foreach ($e in $c.CommandElements) {
            if ($e -is [System.Management.Automation.Language.VariableExpressionAst]) {
                if ($e.VariablePath.UserPath -eq 'true') { $red++ } elseif ($e.VariablePath.UserPath -eq 'false') { $green++ }
            }
        }
    }
    if ($calls -eq 0) { continue }
    if ($red -eq 0) { Fail $testRel '(L) Selbsttest ohne erwartet roten Fall -- er beweist nicht, dass der Pruefer anschlaegt.' }
    if ($green -eq 0) { Fail $testRel '(L) Selbsttest ohne erwartet gruenen Fall -- er beweist nicht, dass der Pruefer richtige Stellen durchlaesst.' }
}

if ($fails -eq 0) { Write-Host 'selftest_lint: OK' -ForegroundColor Green }
else { Write-Host "selftest_lint: $fails Fund(e)" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
