#Requires -Version 7.6
# ui_literal_sinks.ps1 -- Scan (e) von scripts/ui_literal_lint.ps1: Zeilen-Senken (Namen und Buchungstexte).
# Dot-sourcen nach Get-SqlMask, Get-SqlItems, Get-SqlTuples, Get-Depth und $jsLitRx des Lints; liefert New-SinkFile und
# Invoke-SinkScan. Test: scripts/dev/ui_literal_lint_test.ps1 (Senken-Faelle).
# Ein Name oder Buchungstext, den eine Funktion schreibt, ist Art + Bezug, nie ein fester Text: die Anzeige baut ihn in der
# Sprache des Lesers. Senken sind die Spalten in $labelSinks und, per Fixpunkt, was in sie fliesst:
# Variablen (:= und SELECT ... INTO), fn-Parameter (positional, => und :=, ueber beliebig viele fns), jsonb-Schluessel
# (p->>'k' in einer Senke macht den Wert zu 'k' in jsonb_build_object eines Aufrufs zur Senke), Karten-Vorschlaege
# ('tool', 'tool_<x>', 'params', {...} = Aufruf von fn_<x>) und Postgres-Knoten gebauter Workflows, die so eine fn mit einem
# JSON-Objekt aufrufen. Treffer = Literal mit Buchstaben (nach Entfernen von %s/%I/%L) in Ergebnis-Position, ohne
# Sprach-Signatur; Vergleiche, WHEN-Bedingungen, Schluessel und Steuer-Argumente (to_char, Regex) zaehlen nicht. Ebenso Treffer:
# ein Katalog-Text ($frozenTextFns) in Ergebnis-Position, denn gespeichert bliebe er in der Sprache beim Schreiben.
# Nicht erkannt: dynamisches SQL (EXECUTE) und Texte, die ueber gespeicherte Daten wandern (Bank-Profil-Texte).
$labelSinks = [ordered]@{ recurring_payments = 'name'; transactions = 'description'; accounts = 'name'; savings_goals = 'name' }
$sinkTableRx = '(?i)\bfinance\.(' + (@($labelSinks.Keys) -join '|') + ')\b'
$sinkWriteRx = $sinkTableRx.Replace('\bfinance', '\b(?:INSERT\s+INTO|UPDATE)\s+(?:ONLY\s+)?finance')
$fnHeadRx = [regex]'(?i)\bCREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:"?\w+"?\.)?"?(\w+)"?\s*\('
$spanBreakRx = [regex]'(?im)\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE|VIEW|TABLE|TRIGGER|INDEX|TYPE)\b|^\s*DO\s'
$exprTokRx = [regex]'\x01(\d+)\x01|"[^"]*"|\$\d+|[A-Za-z_][\w$]*|\d+(?:\.\d+)?|->>|->|#>>|#>|\|\||::|=>|:=|<>|!=|<=|>=|!~\*?|~\*?|[=<>?(),\[\].;+\-*/%]'
$cmpOps = @('=', '<>', '!=', '<', '>', '<=', '>=', '~', '~*', '!~', '!~*', 'like', 'ilike', 'similar', 'is', 'in', 'any', 'all')
$keyOps = @('->>', '->', '#>>', '#>', '?')
$textTypes = @('text', 'varchar', 'character', 'char', 'bpchar', 'name')
$passAllFns = @('coalesce', 'format', 'concat', 'concat_ws', 'greatest', 'least')
$passFirstFns = @('left', 'right', 'substr', 'substring', 'trim', 'btrim', 'ltrim', 'rtrim', 'upper', 'lower', 'initcap', 'nullif', 'lpad', 'rpad')
$frozenTextFns = @('fn_ui_text', 'fn_owner_ui_text')
$groupWords = @('in', 'values', 'and', 'or', 'not', 'then', 'else', 'when', 'select', 'exists', 'any', 'all', 'case', 'return', 'returning', 'over', 'filter', 'as', 'from', 'where', 'on', 'using', 'set', 'with', 'into', 'is', 'like', 'ilike', 'between')

function Test-SinkText([string]$S) { return ($S -replace '%%|%-?\d*[sIL]', '') -match '[A-Za-zÄÖÜäöüß]' }
function Test-ResultArg([string]$Fn, [int]$Arg) {
    if ($passAllFns -contains $Fn) { return $true }
    if ($passFirstFns -contains $Fn) { return ($Arg -eq 0 -or (($Fn -eq 'lpad' -or $Fn -eq 'rpad') -and $Arg -eq 2)) }
    if ($Fn -eq 'replace' -or $Fn -eq 'regexp_replace') { return $Arg -eq 2 }
    return $false
}
# Tokens eines Ausdrucks [From, To) der Maske, je Literal/Bezeichner mit Ergebnis-Position (res) und Schluessel-Zugriff (key).
function Get-ExprTokens([string]$Mask, [int]$From, [int]$To) {
    $toks = New-Object System.Collections.Generic.List[object]
    foreach ($m in $exprTokRx.Matches($Mask.Substring($From, $To - $From))) {
        $t = @{ v = $m.Value; lv = $m.Value.ToLowerInvariant(); pos = $From + $m.Index; lit = -1 }
        if ($m.Groups[1].Success) { $t.lit = [int]$m.Groups[1].Value }
        $toks.Add($t)
    }
    $stack = New-Object System.Collections.Generic.List[object]
    :tok for ($k = 0; $k -lt $toks.Count; $k++) {
        $t = $toks[$k]; $prev = if ($k -gt 0) { $toks[$k - 1] } else { $null }; $next = if ($k + 1 -lt $toks.Count) { $toks[$k + 1] } else { $null }
        $res = $true; foreach ($f in $stack) { if (-not $f.res) { $res = $false; break } }
        $top = if ($stack.Count) { $stack[$stack.Count - 1] } else { $null }
        switch -CaseSensitive ($t.lv) {
            '(' {
                if ($prev -and $prev.lv -match '^[a-z_][\w$]*$' -and $groupWords -notcontains $prev.lv) { $stack.Add(@{ t = 'call'; fn = $prev.lv; arg = 0; res = (Test-ResultArg $prev.lv 0) }) }
                else { $stack.Add(@{ t = 'group'; res = -not ($prev -and $cmpOps -contains $prev.lv) }) }
                continue tok
            }
            ')' { while ($stack.Count -and $stack[$stack.Count - 1].t -eq 'case') { $stack.RemoveAt($stack.Count - 1) }; if ($stack.Count) { $stack.RemoveAt($stack.Count - 1) }; continue tok }
            ',' { if ($top -and $top.t -eq 'call') { $top.arg++; $top.res = Test-ResultArg $top.fn $top.arg }; continue tok }
            'case' { $stack.Add(@{ t = 'case'; res = $false }); continue tok }
            'when' { if ($top -and $top.t -eq 'case') { $top.res = $false }; continue tok }
            'then' { if ($top -and $top.t -eq 'case') { $top.res = $true }; continue tok }
            'else' { if ($top -and $top.t -eq 'case') { $top.res = $true }; continue tok }
            'end' { if ($top -and $top.t -eq 'case') { $stack.RemoveAt($stack.Count - 1) }; continue tok }
        }
        $cmpNear = ($prev -and $cmpOps -contains $prev.lv) -or ($next -and $cmpOps -contains $next.lv)
        if ($t.lit -ge 0) {
            $isKey = $prev -and $keyOps -contains $prev.lv
            $cast = $next -and $next.v -eq '::' -and $k + 2 -lt $toks.Count -and $textTypes -notcontains $toks[$k + 2].lv
            $t.res = $res -and -not $isKey -and -not $cmpNear -and -not $cast
            $t.isKey = $isKey
        } elseif ($t.lv -match '^([a-z_][\w$]*|\$\d+)$') {
            $t.res = $res -and -not $cmpNear -and -not ($next -and $next.v -eq '(') -and -not ($prev -and ($prev.v -eq '.' -or $prev.v -eq '::'))
            $t.frozen = $res -and -not $cmpNear -and $next -and $next.v -eq '(' -and $frozenTextFns -contains $t.lv
            if ($next -and ($next.v -eq '->>' -or $next.v -eq '->') -and $k + 2 -lt $toks.Count -and $toks[$k + 2].lit -ge 0) { $t.key = $toks[$k + 2].lit }
        }
    }
    return $toks
}

# Dateien fuer Scan (e): Rohtext; Maske, Literale und Spannen (fn-Ruempfe/DO-Bloecke mit Parametern und Variablen) erst bei
# Bedarf (Open-SinkFile), denn nur wenige Dateien beruehren eine Senke und das Maskieren aller kostet Minuten.
function New-SinkFile([string]$Rel, [string]$Sql) { return @{ rel = $Rel; raw = $Sql; mask = $null; lits = $null; spans = $null } }
function Open-SinkFile($F) {
    if ($null -ne $F.mask) { return $false }
    $m = Get-SqlMask $F.raw
    $spans = New-Object System.Collections.Generic.List[object]
    foreach ($h in $fnHeadRx.Matches($m.mask)) {
        $pl = Get-SqlItems $m.mask ($h.Index + $h.Length)
        $params = New-Object System.Collections.Generic.List[string]
        $k = 0
        foreach ($it in $pl.items) {
            $k++
            $w = ($it.text.Trim() -replace '(?i)^(IN|OUT|INOUT|VARIADIC)\s+', '')
            if ($w -match '^"?([a-z_]\w*)"?\s+\S') { $params.Add($Matches[1].ToLowerInvariant()) } elseif ($w) { $params.Add("`$$k") }
        }
        $spans.Add(@{ start = $h.Index; body = $pl.end + 1; name = $h.Groups[1].Value.ToLowerInvariant(); params = $params; vars = $null })
    }
    foreach ($d in [regex]::Matches($m.mask, '(?im)^\s*DO\s')) { $spans.Add(@{ start = $d.Index; body = $d.Index; name = ''; params = (New-Object System.Collections.Generic.List[string]); vars = $null }) }
    $sorted = @($spans | Sort-Object { $_.start })
    foreach ($sp in $sorted) {
        $b = $spanBreakRx.Match($m.mask, $sp.body + 1)
        $sp.end = if ($b.Success) { $b.Index } else { $m.mask.Length }
    }
    $F.mask = $m.mask; $F.lits = $m.lits; $F.spans = $sorted
    return $true
}
function Get-SinkSpan($F, [int]$Pos) {
    foreach ($sp in $F.spans) { if ($Pos -ge $sp.body -and $Pos -lt $sp.end) { return $sp } }
    return $null
}
# Zuweisungen einer Spanne: name -> Liste (from, to) der rechten Seiten (:= auf Anweisungs-Ebene, SELECT ... INTO).
function Get-SpanVars($F, $Sp) {
    if ($null -ne $Sp.vars) { return $Sp.vars }
    $vars = @{}
    $mask = $F.mask
    foreach ($a in [regex]::Matches($mask.Substring($Sp.body, $Sp.end - $Sp.body), '(?i)(?<![\w.$])(?!(?:begin|then|else|loop|declare)\b)([a-z_]\w*)(?:[ \t]+(?:constant[ \t]+)?[a-z_][\w.]*(?:\s*\(\s*\d+(?:\s*,\s*\d+)?\s*\))?(?:\s*\[\])?)?[ \t]*:=')) {
        $at = $Sp.body + $a.Index
        if ((Get-Depth $mask $Sp.body $at) -ne 0) { continue }
        $from = $at + $a.Length; $d = 0; $i = $from
        for (; $i -lt $Sp.end; $i++) { $c = $mask[$i]; if ($c -eq '(') { $d++ } elseif ($c -eq ')') { $d-- } elseif ($c -eq ';' -and $d -le 0) { break } }
        $n = $a.Groups[1].Value.ToLowerInvariant()
        if (-not $vars.ContainsKey($n)) { $vars[$n] = New-Object System.Collections.Generic.List[object] }
        $vars[$n].Add(@{ from = $from; to = $i })
    }
    foreach ($s in [regex]::Matches($mask.Substring($Sp.body, $Sp.end - $Sp.body), '(?is)\bSELECT\b((?:(?!\bSELECT\b|;).)*?)\bINTO\s+(?:STRICT\s+)?((?:[a-z_]\w*\s*,\s*)*[a-z_]\w*)\b')) {
        $base = $Sp.body + $s.Groups[1].Index
        $its = (Get-SqlItems ($mask.Substring(0, $base + $s.Groups[1].Length) + ';') $base).items
        $names = @($s.Groups[2].Value -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() })
        for ($k = 0; $k -lt $names.Count; $k++) {
            $sel = if ($names.Count -eq 1) { $its } else { @($its[[Math]::Min($k, $its.Count - 1)]) }
            if (-not $vars.ContainsKey($names[$k])) { $vars[$names[$k]] = New-Object System.Collections.Generic.List[object] }
            foreach ($it in $sel) { $vars[$names[$k]].Add(@{ from = $it.from; to = $it.to }) }
        }
    }
    $Sp.vars = $vars
    return $vars
}

# Fixpunkt ueber alle Dateien; Rueckgabe: Funde (where|literal -> Anzahl je Literal-Stelle) und die Senken-fns.
function Invoke-SinkScan($Files, $Workflows) {
    $fnInfo = @{}   # fn-Name -> @{ params; sp = @{ idx -> label }; sk = @{ idx -> @{ key -> label } } }
    $open = { param($F) if (Open-SinkFile $F) { foreach ($sp in $F.spans) { if ($sp.name -and -not $fnInfo.ContainsKey($sp.name)) { $fnInfo[$sp.name] = @{ params = $sp.params; sp = @{}; sk = @{} } } } } }
    $queue = New-Object System.Collections.Generic.Queue[object]
    $seen = @{}; $hits = [ordered]@{}; $script:sinkChanged = $false
    $enq = { param($fi, $from, $to, $keys, $label)
        $sig = "$fi|$from|$to|" + $(if ($keys) { (@($keys.Keys) | Sort-Object) -join ',' } else { '' })
        if (-not $seen.ContainsKey($sig)) { $seen[$sig] = $true; $queue.Enqueue(@{ fi = $fi; from = $from; to = $to; keys = $keys; label = $label }) }
    }
    $addParam = { param($fn, $idx, $label) if ($fnInfo.ContainsKey($fn) -and -not $fnInfo[$fn].sp.ContainsKey($idx)) { $fnInfo[$fn].sp[$idx] = $label; $script:sinkChanged = $true } }
    $addKey = { param($fn, $idx, $key, $label)
        if (-not $fnInfo.ContainsKey($fn)) { return }
        if (-not $fnInfo[$fn].sk.ContainsKey($idx)) { $fnInfo[$fn].sk[$idx] = @{} }
        if (-not $fnInfo[$fn].sk[$idx].ContainsKey($key)) { $fnInfo[$fn].sk[$idx][$key] = $label; $script:sinkChanged = $true }
    }
    # Spalten-Senken: INSERT (VALUES | SELECT), ON CONFLICT DO UPDATE SET, UPDATE SET.
    for ($fi = 0; $fi -lt $Files.Count; $fi++) {
        if ($Files[$fi].raw -notmatch $sinkWriteRx) { continue }
        & $open $Files[$fi]
        $mask = $Files[$fi].mask
        foreach ($ins in [regex]::Matches($mask, $sinkTableRx.Replace('\bfinance', '\bINSERT\s+INTO\s+finance') + '(?:\s+AS\s+\w+)?\s*\(([^()]*)\)\s*')) {
            $tbl = $ins.Groups[1].Value.ToLowerInvariant(); $col = $labelSinks[$tbl]; $label = "$tbl.$col"
            $cols = @($ins.Groups[2].Value -split ',' | ForEach-Object { $_.Trim().Trim('"').ToLowerInvariant() })
            $ci = [array]::IndexOf($cols, $col); if ($ci -lt 0) { continue }
            $at = $ins.Index + $ins.Length
            if ([regex]::new('\G(?i)VALUES\s*').Match($mask, $at).Success) {
                foreach ($tuple in (Get-SqlTuples $mask ($mask.IndexOf('(', $at))).tuples) { if ($ci -lt $tuple.Count) { & $enq $fi $tuple[$ci].from $tuple[$ci].to $null $label } }
            } else {
                $s = [regex]::new('\G(?i)\s*SELECT\b(?:\s+DISTINCT\b)?').Match($mask, $at)
                if ($s.Success) { $r = Get-SqlItems $mask ($s.Index + $s.Length) -SelectList; if ($ci -lt $r.items.Count) { & $enq $fi $r.items[$ci].from $r.items[$ci].to $null $label } }
            }
            $semi = $mask.IndexOf(';', $at); if ($semi -lt 0) { $semi = $mask.Length }
            $oc = [regex]::new('(?i)\bON\s+CONFLICT\b[^;]*?\bDO\s+UPDATE\s+SET\s+').Match($mask.Substring(0, $semi), $at)
            if ($oc.Success) { foreach ($it in (Get-SqlItems $mask ($oc.Index + $oc.Length) -SelectList).items) { if ($it.text -match "(?is)^\s*""?$col""?\s*=(?!=)") { & $enq $fi ($it.from + $Matches[0].Length) $it.to $null $label } } }
        }
        foreach ($up in [regex]::Matches($mask, $sinkTableRx.Replace('\bfinance', '\bUPDATE\s+(?:ONLY\s+)?finance') + '(?:\s+(?:AS\s+)?(?!SET\b)\w+)?\s+SET\s+')) {
            $tbl = $up.Groups[1].Value.ToLowerInvariant(); $col = $labelSinks[$tbl]
            foreach ($it in (Get-SqlItems $mask ($up.Index + $up.Length) -SelectList).items) {
                if ($it.text -match "(?is)^\s*(?:\w+\.)?""?$col""?\s*=(?!=)") { & $enq $fi ($it.from + $Matches[0].Length) $it.to $null "$tbl.$col" }
            }
        }
    }
    # Karten-Vorschlaege jsonb_build_object(..., 'tool', 'tool_<x>', ..., 'params', <ausdruck>) = Aufruf von fn_<x>.
    $cardCalls = New-Object System.Collections.Generic.List[object]
    for ($fi = 0; $fi -lt $Files.Count; $fi++) {
        $F = $Files[$fi]
        if ($F.raw -notmatch "'tool_\w+'") { continue }
        & $open $F
        foreach ($jb in [regex]::Matches($F.mask, '(?i)\bjsonb_build_object\s*\(')) {
            $r = Get-SqlItems $F.mask ($jb.Index + $jb.Length)
            $tool = $null; $params = $null
            for ($k = 0; $k + 1 -lt $r.items.Count; $k += 2) {
                if ($r.items[$k].text -notmatch '^\s*\x01(\d+)\x01\s*$') { continue }
                $key = $F.lits[[int]$Matches[1]]
                if ($key -eq 'tool' -and $r.items[$k + 1].text -match '^\s*\x01(\d+)\x01\s*$') { $tool = $F.lits[[int]$Matches[1]] }
                elseif ($key -eq 'params') { $params = $r.items[$k + 1] }
            }
            if ($tool -match '^tool_(\w+)$' -and $params) { $cardCalls.Add(@{ fi = $fi; fn = "fn_$($Matches[1])"; from = $params.from; to = $params.to }) }
        }
    }
    do {
        while ($queue.Count) {
            $q = $queue.Dequeue(); $F = $Files[$q.fi]; $sp = Get-SinkSpan $F $q.from
            $vars = if ($sp) { Get-SpanVars $F $sp } else { @{} }
            $toks = Get-ExprTokens $F.mask $q.from $q.to
            if (-not $q.keys) {
                foreach ($t in $toks) {
                    if ($t.lit -ge 0) {
                        if ($t.res -and (Test-SinkText $F.lits[$t.lit])) { $hits["$($q.fi)|$($t.lit)"] = @{ where = "$($F.rel) [$($q.label)]"; lit = $F.lits[$t.lit] } }
                        continue
                    }
                    if ($t.frozen) { $hits["$($q.fi)|@$($t.pos)"] = @{ where = "$($F.rel) [$($q.label)]"; lit = "$($t.v)(...)" } }
                    if (-not $t.res) { continue }
                    $n = $t.lv
                    if ($null -ne $t.key) {
                        $key = $F.lits[$t.key]
                        if ($sp -and $sp.params.Contains($n)) { & $addKey $sp.name $sp.params.IndexOf($n) $key $q.label }
                        elseif ($vars.ContainsKey($n)) { foreach ($r in $vars[$n]) { & $enq $q.fi $r.from $r.to @{ $key = $q.label } $q.label } }
                        continue
                    }
                    if ($vars.ContainsKey($n)) { foreach ($r in $vars[$n]) { & $enq $q.fi $r.from $r.to $null $q.label } }
                    elseif ($sp -and $sp.params.Contains($n)) { & $addParam $sp.name $sp.params.IndexOf($n) $q.label }
                }
            } else {
                $inside = New-Object System.Collections.Generic.List[object]
                foreach ($jb in [regex]::Matches($F.mask.Substring($q.from, $q.to - $q.from), '(?i)\bjsonb_build_object\s*\(')) {
                    $at = $q.from + $jb.Index + $jb.Length
                    $r = Get-SqlItems $F.mask $at
                    $inside.Add(@($at, $r.end))
                    for ($k = 0; $k + 1 -lt $r.items.Count; $k += 2) {
                        if ($r.items[$k].text -match '^\s*\x01(\d+)\x01\s*$') {
                            $key = $F.lits[[int]$Matches[1]]
                            if ($q.keys.ContainsKey($key)) { & $enq $q.fi $r.items[$k + 1].from $r.items[$k + 1].to $null $q.keys[$key] }
                        }
                    }
                }
                foreach ($t in $toks) {
                    if ($t.lit -ge 0 -or $t.lv -notmatch '^([a-z_][\w$]*|\$\d+)$' -or $t.lv -eq 'jsonb_build_object') { continue }
                    if (@($inside | Where-Object { $t.pos -ge $_[0] -and $t.pos -lt $_[1] }).Count) { continue }
                    $n = $t.lv
                    if ($vars.ContainsKey($n)) { foreach ($r in $vars[$n]) { & $enq $q.fi $r.from $r.to $q.keys $q.label } }
                    elseif ($sp -and $sp.params.Contains($n)) { foreach ($key in $q.keys.Keys) { & $addKey $sp.name $sp.params.IndexOf($n) $key $q.keys[$key] } }
                }
            }
        }
        # Aufrufe der Senken-fns und Karten-Vorschlaege: neue Senken-Ausdruecke, bis nichts mehr dazukommt.
        $script:sinkChanged = $false
        $before = $seen.Count
        $sinkFns = @($fnInfo.Keys | Where-Object { $fnInfo[$_].sp.Count -or $fnInfo[$_].sk.Count })
        for ($fi = 0; $fi -lt $Files.Count; $fi++) {
            foreach ($fn in $sinkFns) {
                if ($Files[$fi].raw.IndexOf($fn, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
                & $open $Files[$fi]
                $mask = $Files[$fi].mask
                foreach ($c in [regex]::Matches($mask, "(?i)(?<![\w.$])(?:\w+\.)?$fn\s*\(")) {
                    if ($mask.Substring([Math]::Max(0, $c.Index - 40), [Math]::Min(40, $c.Index)) -match '(?i)\bFUNCTION\s+(IF\s+EXISTS\s+)?$') { continue }
                    $info = $fnInfo[$fn]; $k = -1
                    foreach ($it in (Get-SqlItems $mask ($c.Index + $c.Length)).items) {
                        $k++; $idx = $k; $from = $it.from
                        if ($it.text -match '^(\s*([a-z_]\w*)\s*(?:=>|:=)\s*)') { $idx = $info.params.IndexOf($Matches[2].ToLowerInvariant()); $from = $it.from + $Matches[1].Length }
                        if ($idx -lt 0) { continue }
                        if ($info.sp.ContainsKey($idx)) { & $enq $fi $from $it.to $null $info.sp[$idx] }
                        if ($info.sk.ContainsKey($idx)) { & $enq $fi $from $it.to $info.sk[$idx] $null }
                    }
                }
            }
        }
        foreach ($cc in $cardCalls) {
            if (-not $fnInfo.ContainsKey($cc.fn)) { continue }
            $keys = @{}; foreach ($idx in $fnInfo[$cc.fn].sk.Keys) { foreach ($key in $fnInfo[$cc.fn].sk[$idx].Keys) { $keys[$key] = $fnInfo[$cc.fn].sk[$idx][$key] } }
            if ($keys.Count) { & $enq $cc.fi $cc.from $cc.to $keys $null }
        }
    } while ($queue.Count -or $script:sinkChanged -or $seen.Count -ne $before)
    # Workflows: Postgres-Knoten, die eine fn mit Schluessel-Senken aufrufen, mit festem JS-Text im Wert dieses Schluessels.
    foreach ($wf in $Workflows) {
        foreach ($n in @($wf.json.nodes)) {
            if ([string]$n.type -ne 'n8n-nodes-base.postgres') { continue }
            $keys = @{}
            foreach ($fm in [regex]::Matches([string]$n.parameters.query, '(?i)\b(fn_\w+)\b')) {
                $fn = $fm.Groups[1].Value.ToLowerInvariant()
                if ($fnInfo.ContainsKey($fn)) { foreach ($idx in $fnInfo[$fn].sk.Keys) { foreach ($key in $fnInfo[$fn].sk[$idx].Keys) { $keys[$key] = $fnInfo[$fn].sk[$idx][$key] } } }
            }
            if (-not $keys.Count) { continue }
            foreach ($pair in (Get-JsObjectPairs ([string]$n.parameters.options.queryReplacement))) {
                if (-not $keys.ContainsKey($pair.key)) { continue }
                $val = [regex]::Replace($pair.value, '\$\(\s*(?:''[^'']*''|"[^"]*")\s*\)', '$()')
                foreach ($m in $jsLitRx.Matches($val)) {
                    $pre = $val.Substring(0, $m.Index).TrimEnd(); $post = $val.Substring($m.Index + $m.Length).TrimStart()
                    if ($pre -match '(===|!==|==|!=)$' -or $post -match '^(===|!==|==|!=)') { continue }
                    $v = @(1, 2, 3 | ForEach-Object { if ($m.Groups[$_].Success) { $m.Groups[$_].Value } })[0]
                    if (Test-SinkText $v) { $hits["$($wf.rel)|$($n.name)|$($m.Index)|$($pair.key)"] = @{ where = "$($wf.json.name) / $($n.name) [$($keys[$pair.key])]"; lit = $v } }
                }
            }
        }
    }
    return @{ hits = $hits; fnInfo = $fnInfo }
}
# Schluessel/Wert-Paare des obersten Objekt-Literals in JSON.stringify({ ... }) eines n8n-Ausdrucks.
function Get-JsObjectPairs([string]$Expr) {
    $start = $Expr.IndexOf('JSON.stringify(')
    if ($start -lt 0) { return }
    $o = $Expr.IndexOf('{', $start); if ($o -lt 0) { return }
    $d = 0; $q = $null; $seg = $o + 1
    for ($i = $o; $i -lt $Expr.Length; $i++) {
        $c = $Expr[$i]
        if ($q) { if ($c -eq '\') { $i++; continue }; if ($c -eq $q) { $q = $null }; continue }
        if ($c -eq "'" -or $c -eq '"' -or $c -eq '`') { $q = $c; continue }
        if ($c -eq '{' -or $c -eq '(' -or $c -eq '[') { $d++; continue }
        if (($c -eq '}' -or $c -eq ')' -or $c -eq ']') -and $d -gt 1) { $d--; continue }
        if (($c -eq ',' -or $c -eq '}') -and $d -eq 1) {
            $part = $Expr.Substring($seg, $i - $seg)
            if ($part -match '^\s*["'']?([A-Za-z_]\w*)["'']?\s*:([\s\S]*)$') { @{ key = $Matches[1]; value = $Matches[2] } }
            $seg = $i + 1
            if ($c -eq '}') { return }
        }
    }
}
