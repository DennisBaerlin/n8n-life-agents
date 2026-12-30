#Requires -Version 7.6
# config_reads.ps1 -- die eine Adresse fuer "wer liest welche Einstellung": Scanner fuer Lese-Stellen von core.config.
# Dot-Sourcing: . (Join-Path $PSScriptRoot 'lib\config_reads.ps1'). Verbraucher: scripts/config_fallback_lint.ps1 (Waechter) und
# scripts/gen_config_catalog.ps1 (Spalte Leser in docs/config_catalog.md).
# Scan: packages/*/db/**/*.sql ohne migrations/V*.sql (angewandte Migrationen sind eingefroren), die SQL-/Ausdrucks-Texte der gebauten
# Workflows packages/*/workflows/*.json (Stickies nicht), provisioning/**/*.sh|*.tpl (nur Literal-Aufrufe in SQL-Strings) und
# Prompt-Token {cfg:<pkg>.<kategorie>.<key>} in packages/*/contexts/*.md (das Rendern beim Abruf ist ein Lesen). Ein Paket im Dienst kern
# (Manifest "runtime": "kern") hat statt der Workflows seine Quellen packages/<pkg>/kern/**/*.ts (core dazu den Rahmen): SQL-Texte und die Angaben scheduleKey,
# enableKey, configKey, modelId(<db>, '<pkg>', '<key>').
# Lese-Formen: core.fn_config_get / core.fn_config_require (paket, kategorie, key), SELECT value FROM core.config, Helfer mit
# Config-Lesen ($ConfigReadHelpers) und in Ausdruecken .json.<kategorie>.<key> (Rueckfall: || bzw. ?? <wert>).
# Rueckfall-Formen: COALESCE(..., <wert>) (auch um einen Vergleich = '<x>'), Zuweisung an eine Variable mit spaeterem
# COALESCE(var, <wert>), var := <wert> oder CASE WHEN var ... ELSE <wert> END, zusammengesetzter Key mit CASE-Rueckfall,
# Schluessel-Schleife ueber eine jsonb-Standardkarte.
# Fund: @{pkg ($null = unbekannt); cat; key ($null = dynamisch); fallback ($null = keiner); label; kind (sql|js|shell|token|ts);
#   required (fn_config_require bzw. Helfer ohne Standard-Argument); where (Datei oder "<workflow> / <knoten>")}.

# Helfer, die selbst Config lesen: Name -> Paket ($null = jedes) + Kategorie; fallbackArg = Index eines Standard-Arguments ($null = keins).
# Der Key ist das erste Argument, als Text oder als CASE aus Texten (dann zaehlt jeder).
$ConfigReadHelpers = @{ 'fn_config_eur_in_currency' = @{ pkg = 'finance'; cat = 'finance'; fallbackArg = $null }
                        'fn_reminder_allowed'       = @{ pkg = $null; cat = 'cron_enable'; fallbackArg = $null } }

# --- Text-Werkzeuge -------------------------------------------------------------------------------------------------
# SQL-Kommentare raus (quote-aware), Zeilenumbrueche bleiben.
function Remove-SqlComment([string]$s) {
    $sb = New-Object System.Text.StringBuilder
    $i = 0; $n = $s.Length; $inStr = $false
    while ($i -lt $n) {
        $c = $s[$i]
        if ($inStr) { [void]$sb.Append($c); if ($c -eq "'") { $inStr = $false }; $i++; continue }
        if ($c -eq "'") { $inStr = $true; [void]$sb.Append($c); $i++; continue }
        if ($c -eq '-' -and $i + 1 -lt $n -and $s[$i + 1] -eq '-') { while ($i -lt $n -and $s[$i] -ne "`n") { $i++ }; continue }
        if ($c -eq '/' -and $i + 1 -lt $n -and $s[$i + 1] -eq '*') {
            $e = $s.IndexOf('*/', $i + 2, [System.StringComparison]::Ordinal); if ($e -lt 0) { $e = $n - 2 }
            for ($k = $i; $k -lt $e + 2; $k++) { if ($s[$k] -eq "`n") { [void]$sb.Append("`n") } }
            $i = $e + 2; continue
        }
        [void]$sb.Append($c); $i++
    }
    return $sb.ToString()
}
# Gleiche Laenge wie der Text, Inhalt der '...'-Literale als '_' -> Klammern und Kommas lassen sich sicher zaehlen.
function Get-Mask([string]$s) {
    $a = $s.ToCharArray(); $inStr = $false
    for ($i = 0; $i -lt $a.Length; $i++) {
        if ($a[$i] -eq "'") { $inStr = -not $inStr; continue }
        if ($inStr) { $a[$i] = '_' }
    }
    return [string]::new($a)
}
function Find-Close([string]$Mask, [int]$Open, [string]$Pair = '()') {
    $d = 0
    for ($i = $Open; $i -lt $Mask.Length; $i++) {
        if ($Mask[$i] -eq $Pair[0]) { $d++ } elseif ($Mask[$i] -eq $Pair[1]) { $d--; if ($d -eq 0) { return $i } }
    }
    return $Mask.Length
}
function Find-OpenBefore([string]$Mask, [int]$Pos) {
    $d = 0
    for ($i = $Pos - 1; $i -ge 0; $i--) {
        $c = $Mask[$i]
        if ($c -eq ')') { $d++ } elseif ($c -eq '(') { if ($d -eq 0) { return $i }; $d-- } elseif ($c -eq ';' -and $d -eq 0) { return -1 }
    }
    return -1
}
# Argumente zwischen $Open und der passenden Klammer: Liste @{start; end} (end exklusiv).
function Get-ArgSpans([string]$Mask, [int]$Open) {
    $close = Find-Close $Mask $Open
    $out = New-Object System.Collections.Generic.List[object]
    $d = 0; $from = $Open + 1
    for ($i = $Open + 1; $i -lt $close; $i++) {
        $c = $Mask[$i]
        if ($c -eq '(' -or $c -eq '[') { $d++ } elseif ($c -eq ')' -or $c -eq ']') { $d-- }
        elseif ($c -eq ',' -and $d -eq 0) { $out.Add(@{ start = $from; end = $i }); $from = $i + 1 }
    }
    $out.Add(@{ start = $from; end = $close })
    return , $out.ToArray()
}
function Get-Span([string]$Code, $Span) { return $Code.Substring($Span.start, $Span.end - $Span.start).Trim() }
# Literaler Rueckfall -> Wert, sonst $null ('' zaehlt nicht: es reicht den fehlenden Wert nur weiter).
$litRx = "^(?:'((?:[^']|'')*)'|(-?\d+(?:\.\d+)?)|(true|false|TRUE|FALSE))(?:\s*::\s*[a-z_]+)?$"
function Get-LiteralValue([string]$Text) {
    $m = [regex]::Match($Text.Trim(), $litRx)
    if (-not $m.Success) { return $null }
    if ($m.Groups[1].Success) { if ($m.Groups[1].Value -eq '') { return $null }; return $m.Groups[1].Value }
    if ($m.Groups[2].Success) { return $m.Groups[2].Value }
    return $m.Groups[3].Value.ToLowerInvariant()
}

# --- Rueckfall zu einer Lese-Stelle ------------------------------------------------------------------------------------
# Liefert @{kind='literal'; value} | @{kind='case'; var; map; else} | $null.
function Find-CoalesceFallback([string]$Code, [string]$Mask, [int]$Pos) {
    $p = $Pos
    while ($true) {
        $open = Find-OpenBefore $Mask $p
        if ($open -lt 0) { return $null }
        $name = [regex]::Match($Mask.Substring(0, $open), '([A-Za-z_]\w*)\s*$').Groups[1].Value
        $p = $open
        if ($name -ne 'COALESCE') { continue }
        $spans = Get-ArgSpans $Mask $open
        $at = -1
        for ($i = 0; $i -lt $spans.Count; $i++) { if ($Pos -ge $spans[$i].start -and $Pos -lt $spans[$i].end) { $at = $i } }
        if ($at -lt 0) { continue }
        for ($i = $at + 1; $i -lt $spans.Count; $i++) {
            $t = Get-Span $Code $spans[$i]
            $cm = [regex]::Match($t, "(?s)^CASE\s+(\w+)\s+(WHEN\s.*?)\s+ELSE\s+(\S+)\s+END$")
            if ($cm.Success) {
                $map = @{}
                foreach ($w in [regex]::Matches($cm.Groups[2].Value, "WHEN\s+'([^']*)'\s+THEN\s+(\S+)")) { $map[$w.Groups[1].Value] = Get-LiteralValue $w.Groups[2].Value }
                return @{ kind = 'case'; var = $cm.Groups[1].Value; map = $map; else = (Get-LiteralValue $cm.Groups[3].Value) }
            }
            $v = Get-LiteralValue $t
            if ($null -eq $v) { continue }
            # COALESCE(<lesen> = 'x', true|false): der Rueckfall gilt dem Vergleich -> auf den Config-Wert umrechnen.
            $argMask = $Mask.Substring($spans[$at].start, $spans[$at].end - $spans[$at].start)
            $eq = [regex]::Match($argMask, "(?<![<>!])=\s*'(_*)'\s*$")
            if ($eq.Success -and ($v -eq 'true' -or $v -eq 'false')) {
                $x = $Code.Substring($spans[$at].start + $eq.Groups[1].Index, $eq.Groups[1].Length)
                if ($x -eq 'true') { return @{ kind = 'literal'; value = $v } }
                if ($x -eq 'false') { return @{ kind = 'literal'; value = $(if ($v -eq 'true') { 'false' } else { 'true' }) } }
            }
            return @{ kind = 'literal'; value = $v }
        }
    }
}
function Find-VariableFallback([string]$Code, [string]$Mask, [int]$Pos) {
    # Die Variable gehoert zum Befehl der Lese-Stelle: gesucht wird nur zwischen den ';' um sie herum (maskiert, ein ';' im Literal zaehlt nicht).
    $cut = if ($Pos -gt 0) { $Mask.LastIndexOf(';', $Pos - 1) } else { -1 }
    $end = $Mask.IndexOf(';', $Pos); if ($end -lt 0) { $end = $Mask.Length }
    $m = [regex]::Match($Code.Substring($cut + 1, $Pos - $cut - 1), '(?is)(?:^|[\s(])([a-z]_\w+)(?:\s+(?:constant\s+)?[a-z]+(?:\([\d, ]*\))?(?:\[\])?)?\s*:=')
    if (-not $m.Success) { $m = [regex]::Match($Mask.Substring($cut + 1, $end - $cut - 1), '(?i)(?<!INSERT\s+)\bINTO\s+(?:STRICT\s+)?([a-z]_\w+)\b') }
    if (-not $m.Success) { return $null }
    $var = [regex]::Escape($m.Groups[1].Value)
    $rest = $Code.Substring($end)
    $next = $rest.IndexOf('CREATE OR REPLACE', [System.StringComparison]::OrdinalIgnoreCase)
    if ($next -ge 0) { $rest = $rest.Substring(0, $next) }
    $lit = "('(?:[^']|'')*'|-?\d+(?:\.\d+)?|true|false)"
    $best = $null
    foreach ($rx in @("(?i)COALESCE\(\s*$var(?:\s*::\s*[a-z]+)?\s*,\s*$lit", "(?i)(?<![\w.])$var\s*:=\s*$lit\s*;", "(?i)CASE\s+WHEN\s+$var\s*(?:IS\s+(?:NOT\s+)?NULL|~|(?:=|<>)\s*'')[^;]*?\bELSE\s+$lit\s+END")) {
        # CASE nur mit Pruefung auf fehlend/unlesbar: CASE WHEN v * 100 = trunc(...) THEN 0 ELSE 1 END ist kein Rueckfall.
        $h = [regex]::Match($rest, $rx)
        if ($h.Success -and ($null -eq $best -or $h.Index -lt $best.Index)) { $best = $h }
    }
    if ($null -eq $best) { return $null }
    $v = Get-LiteralValue $best.Groups[1].Value
    if ($null -eq $v) { return $null }
    return @{ kind = 'literal'; value = $v }
}

# Das SELECT derselben Klammer-Ebene vor $Pos; -1, wenn dort keines steht (z. B. DELETE FROM).
function Find-SelectBefore([string]$Mask, [int]$Pos) {
    $tokens = [regex]::Matches($Mask.Substring(0, $Pos), '(?i)\bSELECT\b|\bDELETE\b|[();]')
    $d = 0
    for ($i = $tokens.Count - 1; $i -ge 0; $i--) {
        $t = $tokens[$i].Value
        if ($t -eq ')') { $d++ }
        elseif ($t -eq '(') { if ($d -eq 0) { return -1 }; $d-- }
        elseif ($d -ne 0) { continue }
        elseif ($t -eq 'SELECT') { return $tokens[$i].Index }
        else { return -1 }
    }
    return -1
}


# --- Scan eines SQL-Textes ---------------------------------------------------------------------------------------------
function Get-SqlReads([string]$Sql) {
    $code = Remove-SqlComment $Sql
    $mask = Get-Mask $code
    $out = New-Object System.Collections.Generic.List[object]
    function Add-Read($Pkg, $Cat, $Key, $Fallback, $Label, [bool]$Required = $false) {
        $out.Add(@{ pkg = $Pkg; cat = $Cat; key = $Key; fallback = $Fallback; label = $Label; kind = 'sql'; required = $Required })
    }
    function Add-Resolved($Pkg, $Cat, $KeyExpr, [int]$Pos, [bool]$Required) {
        $fb = Find-CoalesceFallback $code $mask $Pos
        if ($null -eq $fb) { $fb = Find-VariableFallback $code $mask $Pos }
        $key = $null
        $lk = [regex]::Match($KeyExpr, "^'([^']*)'$")
        if ($lk.Success) { $key = $lk.Groups[1].Value }
        $label = "$Cat.$(if ($null -ne $key) { $key } else { $KeyExpr })"
        if ($null -ne $key) {
            Add-Read $Pkg $Cat $key $(if ($null -ne $fb -and $fb.kind -eq 'literal') { $fb.value } else { $null }) $label $Required
            return
        }
        # 'praefix' || var || 'suffix' mit CASE var WHEN ... als Rueckfall
        $cc = [regex]::Match($KeyExpr, "^'([^']*)'\s*\|\|\s*(\w+)\s*\|\|\s*'([^']*)'$")
        if ($cc.Success -and $null -ne $fb -and $fb.kind -eq 'case' -and $fb.var -eq $cc.Groups[2].Value) {
            $pre = $cc.Groups[1].Value; $suf = $cc.Groups[3].Value
            foreach ($w in $fb.map.Keys) { Add-Read $Pkg $Cat "$pre$w$suf" $fb.map[$w] "$Cat.$pre$w$suf" $Required }
            $out.Add(@{ pkg = $Pkg; cat = $Cat; key = $null; prefix = $pre; suffix = $suf; except = @($fb.map.Keys); fallback = $fb.else; label = "$Cat.$pre*$suf"; kind = 'sql'; required = $Required })
            return
        }
        # for <var> in select jsonb_object_keys(<karte>) mit <karte> constant jsonb := '{...}'
        if ($KeyExpr -match '^\w+$') {
            $loop = [regex]::Match($code, "(?i)\bFOR\s+$KeyExpr\s+IN\s+SELECT\s+jsonb_object_keys\((\w+)\)")
            if ($loop.Success) {
                $map = [regex]::Match($code, "(?s)\b$($loop.Groups[1].Value)\s+(?:constant\s+)?jsonb\s*:=\s*'(\{[^']*\})'")
                if ($map.Success) {
                    foreach ($pr in (ConvertFrom-Json -InputObject $map.Groups[1].Value).PSObject.Properties) { Add-Read $Pkg $Cat $pr.Name ([string]$pr.Value) "$Cat.$($pr.Name)" $Required }
                    return
                }
            }
        }
        Add-Read $Pkg $Cat $null $null $label $Required
    }
    foreach ($m in [regex]::Matches($mask, '(?<![\w])(?:core\.)?(fn_config_get|fn_config_require)\s*\(')) {
        $before = $mask.Substring(0, $m.Index)
        if ($before -match '(?i)(FUNCTION\s+(IF\s+EXISTS\s+)?|to_regprocedure\(\s*''_*)$') { continue }
        $spans = Get-ArgSpans $mask ($m.Index + $m.Length - 1)
        if ($spans.Count -ne 3) { continue }
        $a = @($spans | ForEach-Object { Get-Span $code $_ })
        if ($a[0] -match '^p_\w+\s+text$') { continue }
        $required = $m.Groups[1].Value -eq 'fn_config_require'
        $pm = [regex]::Match($a[0], "^'([^']*)'$")
        $cm = [regex]::Match($a[1], "^'([^']*)'$")
        if (-not $cm.Success) { $out.Add(@{ pkg = $null; cat = $a[1]; key = $null; fallback = $null; label = "$($a[1]).$($a[2])"; kind = 'sql'; required = $required }); continue }
        # Aufruf im Helfer selbst: Key und Standard stehen bei dessen Aufrufern.
        $fnAt = [regex]::Matches($code.Substring(0, $m.Index), '(?i)CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(?:\w+\.)?(\w+)')
        if ($fnAt.Count -and $ConfigReadHelpers.ContainsKey($fnAt[$fnAt.Count - 1].Groups[1].Value) -and $a[2] -notmatch "^'") { continue }
        Add-Resolved $(if ($pm.Success) { $pm.Groups[1].Value } else { $null }) $cm.Groups[1].Value $a[2] $m.Index $required
    }
    # Jedes SELECT, das aus core.config die Spalte value liest; was sich nicht aufloesen laesst, wird gemeldet statt uebergangen.
    foreach ($m in [regex]::Matches($mask, '(?i)\b(?:FROM|JOIN)\s+core\.config\b(?![\w.])')) {
        $sel = Find-SelectBefore $mask $m.Index
        if ($sel -lt 0) { continue }
        if ($mask.Substring($sel, $m.Index - $sel) -notmatch '(?i)(?<![\w])(?:[a-z_]\w*\.)?value\b') { continue }
        $fnAt = [regex]::Matches($code.Substring(0, $sel), '(?i)CREATE\s+OR\s+REPLACE\s+FUNCTION\s+(?:\w+\.)?(\w+)')
        if ($fnAt.Count -and $fnAt[$fnAt.Count - 1].Groups[1].Value -in @('fn_config_get', 'fn_config_require')) { continue }   # die Lesefenster selbst
        $end = $m.Index + $m.Length; $d = 0
        while ($end -lt $mask.Length) {
            $c = $mask[$end]
            if ($c -eq '(') { $d++ } elseif ($c -eq ')') { if ($d -eq 0) { break }; $d-- } elseif ($c -eq ';' -and $d -eq 0) { break }
            $end++
        }
        $where = $code.Substring($sel, $end - $sel)
        $cm = [regex]::Match($where, "(?<![\w])(?:\w+\.)?category\s*=\s*'([^']*)'")
        $km = [regex]::Match($where, "(?<![\w.])(?:\w+\.)?key\s*=\s*('[^']*'|[\w.]+)")
        if ($cm.Success -and $km.Success) { Add-Resolved $null $cm.Groups[1].Value $km.Groups[1].Value $sel $false; continue }
        $cat = if ($cm.Success) { $cm.Groups[1].Value } else { '*' }
        Add-Read $null $cat $null $null "core.config.$cat.*"
    }
    foreach ($h in $ConfigReadHelpers.Keys) {
        $hd = $ConfigReadHelpers[$h]
        foreach ($m in [regex]::Matches($mask, "(?<![\w])(?:\w+\.)?$h\s*\(")) {
            if ($mask.Substring(0, $m.Index) -match '(?i)FUNCTION\s+(IF\s+EXISTS\s+)?(\w+\.)?$') { continue }
            $spans = Get-ArgSpans $mask ($m.Index + $m.Length - 1)
            $arg = Get-Span $code $spans[0]
            if ($arg -notmatch "^('[^']*'|(?s)CASE\b.*\bEND)$") { continue }
            $fb = $null
            if ($null -ne $hd.fallbackArg -and $spans.Count -gt $hd.fallbackArg) { $fb = Get-LiteralValue (Get-Span $code $spans[$hd.fallbackArg]) }
            foreach ($k in [regex]::Matches($arg, "(?:^|\b(?:THEN|ELSE)\s+)'([^']*)'")) {
                Add-Read $hd.pkg $hd.cat $k.Groups[1].Value $fb "$($hd.cat).$($k.Groups[1].Value)" ($null -eq $fb)
            }
        }
    }
    return $out.ToArray()
}
# JS in n8n-Ausdruecken und Code-Knoten: .json.<kategorie>.<key> [|| <wert>]; nur Keys aus dem Manifest ("kategorie.key" -> ...).
function Get-JsReads([string]$Text, $Manifest) {
    $out = New-Object System.Collections.Generic.List[object]
    $lit = "('(?:[^'\\]|\\.)*'|""(?:[^""\\]|\\.)*""|-?\d+(?:\.\d+)?|true|false)"
    foreach ($m in [regex]::Matches($Text, "\.json\.([a-z_]+)\.([a-z0-9_]+)(?![\w])(?:\s*(?:\|\||\?\?)\s*$lit)?")) {
        $cat = $m.Groups[1].Value; $key = $m.Groups[2].Value
        if (-not $Manifest.ContainsKey("$cat.$key")) { continue }
        $v = $null
        if ($m.Groups[3].Success) { $v = $m.Groups[3].Value.Trim("'", '"'); if ($v -eq '') { $v = $null } }
        $out.Add(@{ pkg = $null; cat = $cat; key = $key; fallback = $v; label = "$cat.$key"; kind = 'js'; required = $false })
    }
    return $out.ToArray()
}
# Shell/Vorlagen: nur Literal-Aufrufe der Lesefenster (fuer "jeder Key hat einen Leser", keine Rueckfall-Pruefung).
function Get-ShellReads([string]$Text) {
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($m in [regex]::Matches($Text, "fn_config_(?:get|require)\(\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*\)")) {
        $out.Add(@{ pkg = $m.Groups[1].Value; cat = $m.Groups[2].Value; key = $m.Groups[3].Value; fallback = $null; label = "$($m.Groups[2].Value).$($m.Groups[3].Value)"; kind = 'shell'; required = $false })
    }
    return $out.ToArray()
}
function Get-TokenReads([string]$Text) {
    $out = New-Object System.Collections.Generic.List[object]
    foreach ($m in [regex]::Matches($Text, '\{cfg:([a-z_]+)\.([a-z_]+)\.([a-z0-9_]+)\}')) {
        $out.Add(@{ pkg = $m.Groups[1].Value; cat = $m.Groups[2].Value; key = $m.Groups[3].Value; fallback = $null; label = "$($m.Groups[2].Value).$($m.Groups[3].Value)"; kind = 'token'; required = $true })
    }
    return $out.ToArray()
}

# --- Manifeste ---------------------------------------------------------------------------------------------------------
# "kategorie.key" -> @{pkg; cat; key; value; def (das Manifest-Objekt der Zeile)}; core.config ist je (category,key) eindeutig.
function Get-ConfigManifest([string]$Root) {
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $manifest = @{}
    foreach ($pkgDir in (Get-ChildItem -LiteralPath (Join-Path $Root 'packages') -Directory)) {
        $mfPath = Join-Path $pkgDir.FullName 'manifest.json'
        if (-not (Test-Path $mfPath)) { continue }
        $mf = [System.IO.File]::ReadAllText($mfPath, $u8) | ConvertFrom-Json
        if ($null -eq $mf.config) { continue }
        foreach ($cat in $mf.config.PSObject.Properties) {
            if ($cat.Name -eq '_comment') { continue }
            foreach ($k in $cat.Value.PSObject.Properties) {
                if ($k.Name -eq '_comment') { continue }
                $manifest["$($cat.Name).$($k.Name)"] = @{ pkg = [string]$mf.name; cat = $cat.Name; key = $k.Name; value = [string]$k.Value.value; def = $k.Value }
            }
        }
    }
    return $manifest
}

# --- Pakete im Dienst kern ---------------------------------------------------------------------------------------------
# Ein Stueck TypeScript, in dem // /* und Anfuehrungszeichen nichts bedeuten: Text, Vorlage (auch mit einer Vorlage in ${...}) oder Muster /.../.
$kernTsStr = '''(?:\\.|[^''\\\n])*''|"(?:\\.|[^"\\\n])*"'
$kernTsIn = $kernTsStr + '|`(?:\\[\s\S]|[^`\\])*`|[^{}`''"]'
$kernTsTpl = '`(?>(?:\\[\s\S]|\$\{(?:' + $kernTsIn + '|\{(?:' + $kernTsIn + ')*\})*\}|[^`\\])*)`'
$kernTsRegex = '(?<=(?:[(=,:;!&|?\[{>]|\breturn)\s*)/(?![/*])(?:\\.|\[(?:\\.|[^\]\\\n])*\]|[^/\\\n\[])+/'
$kernTsRx = [regex]::new("(?<lit>$kernTsStr|$kernTsTpl)|(?<rx>$kernTsRegex)|//[^\n]*|/\*[\s\S]*?\*/")
# TypeScript ohne Kommentare, Texte bleiben ('https://...'). Die Zeilenzahl bleibt.
function Remove-TsComment([string]$s) {
    return $kernTsRx.Replace($s, { param($m) if ($m.Groups['lit'].Success -or $m.Groups['rx'].Success) { $m.Value } else { "`n" * ($m.Value.Split("`n").Length - 1) } })
}
# Texte und Vorlagen aus Get-KernSources.Text: @{Start; End (exklusiv); Text (ohne Anfuehrungszeichen, \n und \' aufgeloest)}.
function Get-TsLiterals([string]$Code) {
    foreach ($m in $kernTsRx.Matches($Code)) {
        if (-not $m.Groups['lit'].Success) { continue }
        $t = $m.Value.Substring(1, $m.Length - 2)
        if ($t.Contains('\')) { $t = [regex]::Replace($t, '\\([\s\S])', { param($x) if ($x.Groups[1].Value -ceq 'n') { "`n" } else { $x.Groups[1].Value } }) }
        @{ Start = $m.Index; End = $m.Index + $m.Length; Text = $t }
    }
}
# Gleiche Laenge, Inhalt der Texte und Muster als '_' -> Klammern lassen sich sicher zaehlen (Find-Close, Get-ArgSpans).
function Get-TsMask([string]$Code) {
    return $kernTsRx.Replace($Code, { param($m) $m.Value.Substring(0, 1) + ('_' * [Math]::Max(0, $m.Length - 2)) + $m.Value.Substring($m.Length - 1) })
}
# Lese-Stellen einer Quelle des Dienstes; $Pkg = Paket der Datei. Ein Modell-Key, der kein Text ist, hat key = $null.
function Get-TsReads([string]$Code, [string]$Pkg) {
    foreach ($l in (Get-TsLiterals $Code)) { if ($l.Text -match 'fn_config_|fn_reminder_allowed|core\.config\b') { Get-SqlReads $l.Text } }
    $cats = @{ scheduleKey = 'schedule'; enableKey = 'cron_enable'; configKey = 'model' }
    $found = @(foreach ($m in [regex]::Matches($Code, "\b(scheduleKey|enableKey|configKey):\s*'([a-z0-9_]+)'")) { @{ pkg = $Pkg; cat = $cats[$m.Groups[1].Value]; key = $m.Groups[2].Value } })
    $mask = Get-TsMask $Code
    foreach ($m in [regex]::Matches($mask, '(?<!\bfunction\s+)\bmodelId\(')) {
        $spans = Get-ArgSpans $mask ($m.Index + $m.Length - 1)
        if ($spans.Count -lt 3) { continue }   # eine andere Funktion gleichen Namens (agent.ts)
        $lit = @($spans | Select-Object -Skip 1 | ForEach-Object { [regex]::Match((Get-Span $Code $_), "^'([a-z0-9_]+)'$").Groups[1].Value })
        $found += @{ pkg = $(if ($lit[0]) { $lit[0] } else { $null }); cat = 'model'; key = $(if ($lit[1]) { $lit[1] } else { $null }) }
    }
    foreach ($f in $found) { @{ pkg = $f.pkg; cat = $f.cat; key = $f.key; fallback = $null; label = "$($f.cat).$(if ($f.key) { $f.key } else { '?' })"; kind = 'ts'; required = $true } }
}
# Die Quellen eines umgezogenen Pakets (Manifest "runtime": "kern"): packages/<pkg>/kern/<Part>/**/*.ts, Part leer = alles, bei core
# dazu der Rahmen provisioning/kern/src/**/*.ts (Eingang, Verteiler, Menues).
# -> @{Rel (ab Repo, '/'); Path; Name (Datei ohne .ts); Text (ohne Kommentare)}. Leer, solange das Paket in n8n laeuft: Dann sind die Dateien
# Zwillinge und zaehlten doppelt. Jede Regel, die gebaute n8n-Ablaeufe liest, nimmt fuer ein umgezogenes Paket diese Quellen.
function Get-KernSources([string]$PkgDir, [string]$Part = '') {
    $mf = Join-Path $PkgDir 'manifest.json'
    if (-not (Test-Path -LiteralPath $mf)) { return }
    if (([System.IO.File]::ReadAllText($mf) | ConvertFrom-Json).runtime -cne 'kern') { return }
    $base = (Get-Item -LiteralPath $PkgDir).FullName.TrimEnd('\', '/')
    $leaf = Split-Path $base -Leaf
    $trees = @(@{ at = Join-Path $base 'kern' $Part; cut = $base; rel = "packages/$leaf" })   # lint-ignore: zusammengesetzter Pfad
    if ($leaf -ceq 'core' -and -not $Part) { $repo = Split-Path (Split-Path $base); $trees += @{ at = Join-Path $repo 'provisioning' 'kern' 'src'; cut = $repo; rel = '' } }
    foreach ($t in @($trees | Where-Object { Test-Path -LiteralPath $_.at })) {
        foreach ($f in (Get-ChildItem -LiteralPath $t.at -Recurse -File -Filter '*.ts' | Sort-Object FullName)) {
            @{ Rel = "$($t.rel)$($f.FullName.Substring($t.cut.Length).Replace('\', '/'))".TrimStart('/'); Path = $f.FullName; Name = $f.BaseName
               Text = Remove-TsComment ([System.IO.File]::ReadAllText($f.FullName)) }
        }
    }
}

# Feste Knopf-Arme des Rahmens (FIXED in provisioning/kern/src/ingress/callbacks/fixed.ts), Selbst-Asserts bei den zwei Lesern. Leer = Erkennung defekt.
function Get-KernFixedArms([string]$Code) {
    $list = [regex]::Match($Code, '(?s)\bFIXED\b[^=]*=\s*new Map[^(]*\(\[(.*?)\]\);').Groups[1].Value
    foreach ($m in [regex]::Matches($list, "\[\s*'([a-z_]+)'\s*,\s*(\w+)")) { @{ Prefix = $m.Groups[1].Value; Fn = $m.Groups[2].Value } }
}

# --- Gesamt-Scan -------------------------------------------------------------------------------------------------------
# -> @{reads (Liste); sqlCount; wfCount; kernCount}
function Get-ConfigReads([string]$Root, $Manifest) {
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $rootLen = $Root.Length + 1
    $reads = New-Object System.Collections.Generic.List[object]
    $sqlCount = 0
    foreach ($f in (Get-ChildItem (Join-Path $Root 'packages') -Recurse -File -Filter '*.sql')) {
        $rel = $f.FullName.Substring($rootLen).Replace('\', '/')
        if ($rel -notmatch '^packages/[^/]+/db/' -or $rel -match '/migrations/V\d+__') { continue }
        $sqlCount++
        $text = [System.IO.File]::ReadAllText($f.FullName, $u8)
        if ($text -notmatch 'fn_config_|fn_reminder_allowed|core\.config') { continue }
        foreach ($r in (Get-SqlReads $text)) { $r.where = $rel; $reads.Add($r) }
    }
    $wfCount = 0; $kernCount = 0
    foreach ($pkgDir in (Get-ChildItem -LiteralPath (Join-Path $Root 'packages') -Directory)) {
        $wfDir = Join-Path $pkgDir.FullName 'workflows'
        if (Test-Path $wfDir) {
            foreach ($file in (Get-ChildItem $wfDir -Filter '*.json' -File)) {
                $raw = [System.IO.File]::ReadAllText($file.FullName, $u8)
                $wfCount++
                if ($raw -notmatch 'fn_config_|fn_reminder_allowed|core\.config|\.json\.[a-z_]+\.[a-z0-9_]+') { continue }
                $wf = $raw | ConvertFrom-Json
                foreach ($n in @($wf.nodes)) {
                    if ($null -eq $n -or $n.type -eq 'n8n-nodes-base.stickyNote') { continue }
                    $where = "$($wf.name) / $($n.name)"
                    $q = [string]$n.parameters.query
                    if ($q -match 'fn_config_|fn_reminder_allowed|core\.config') { foreach ($r in (Get-SqlReads $q)) { $r.where = $where; $reads.Add($r) } }
                    $params = ConvertTo-Json -InputObject $n.parameters -Depth 40 -Compress
                    # ConvertTo-Json maskiert nur \" : die Ausdrucks-Muster lesen die Quotes im Klartext.
                    $params = $params.Replace('\"', '"')
                    foreach ($r in (Get-JsReads $params $Manifest)) { $r.where = $where; $reads.Add($r) }
                }
            }
        }
        foreach ($src in (Get-KernSources $pkgDir.FullName)) {
            $kernCount++
            foreach ($r in (Get-TsReads $src.Text $pkgDir.Name)) { $r.where = $src.Rel; $reads.Add($r) }
        }
        $ctxDir = Join-Path $pkgDir.FullName 'contexts'
        if (Test-Path $ctxDir) {
            foreach ($file in (Get-ChildItem $ctxDir -Filter '*.md' -File)) {
                foreach ($r in (Get-TokenReads ([System.IO.File]::ReadAllText($file.FullName, $u8)))) { $r.where = $file.FullName.Substring($rootLen).Replace('\', '/'); $reads.Add($r) }
            }
        }
    }
    $prov = Join-Path $Root 'provisioning'
    if (Test-Path $prov) {
        foreach ($f in (Get-ChildItem $prov -Recurse -File | Where-Object { $_.Extension -in @('.sh', '.tpl') })) {
            foreach ($r in (Get-ShellReads ([System.IO.File]::ReadAllText($f.FullName, $u8)))) { $r.where = $f.FullName.Substring($rootLen).Replace('\', '/'); $reads.Add($r) }
        }
    }
    return @{ reads = $reads; sqlCount = $sqlCount; wfCount = $wfCount; kernCount = $kernCount }
}

# Schalter der Morgen-Nachricht: core.fn_reminder_allowed('<key>') in den R__-fns, die den Merker der Nachricht reservieren, und in der
# Empfaenger-Regel einer fn, die eine Notiz fuer sie ablegt (core.fn_morning_note). Ein Lesen anderswo, etwa in einer Liste, zaehlt nicht.
# Verbraucher: scripts/contract_lint.ps1 (7).
function Get-ReminderSwitchKeys([string]$PkgDir) {
    $sqls = @(foreach ($f in (Get-ChildItem (Join-Path $PkgDir '*\db\migrations\R__*.sql'))) {
        @{ Fn = $f.BaseName.Substring(3); Text = Remove-SqlComment ([System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)) }
    })
    $notes = @($sqls | Where-Object { $_.Text -match '\bfn_morning_note\(' -and $_.Fn -cne 'fn_morning_note' } | ForEach-Object { $_.Text }) -join "`n"
    $keys = foreach ($s in $sqls) {
        if ($s.Text -notmatch 'fn_reminder_allowed') { continue }
        if ($s.Text -notmatch 'fn_morning_reserve|fn_nudge_stage|fn_advisor_hint_due' -and $notes -notmatch "\b$($s.Fn)\(") { continue }
        foreach ($r in (Get-SqlReads $s.Text)) { if ($r.cat -eq 'cron_enable' -and $r.key) { $r.key } }
    }
    return @($keys | Sort-Object -Unique)
}

# --- Selbst-Asserts ----------------------------------------------------------------------------------------------------
# -> Liste von Fehlertexten (leer = Erkennung intakt).
function Test-ConfigReadScanner {
    $self = @(
        @{ sql = "v := COALESCE(NULLIF(core.fn_config_get('core','a','k'), '')::int, 30);";                       want = 'a.k=30' }
        @{ sql = "v := COALESCE(NULLIF(substring(COALESCE(core.fn_config_get('core','a','k'), '') FROM '^\s*(\d+)'), '')::int, 2);"; want = 'a.k=2' }
        @{ sql = "SELECT COALESCE(core.fn_config_get('core','a','k') = 'true', false);";                          want = 'a.k=false' }
        @{ sql = "v_max := core.fn_config_get('core','a','k')::int;`nIF x > COALESCE(v_max, 7) THEN";             want = 'a.k=7' }
        @{ sql = "SELECT COALESCE((SELECT value FROM core.config WHERE category='a' AND key='k'),'false') AS g;"; want = 'a.k=false' }
        @{ sql = "IF core.fn_config_get('core','a','k') IS DISTINCT FROM 'true' THEN";                            want = 'a.k=-' }
        @{ sql = "v := core.fn_config_require('core','a','k')::int;";                                             want = 'a.k=-!' }
        @{ sql = "-- core.fn_config_get('core','a','k')`nSELECT finance.fn_config_eur_in_currency('k', 'EUR', d);"; want = 'finance.k=-!' }
        @{ sql = "IF core.fn_reminder_allowed('k', v_pid) THEN";                                                 want = 'cron_enable.k=-!' }
        @{ sql = "IF core.fn_reminder_allowed(CASE WHEN o THEN 'k' ELSE 'm' END, v_pid) THEN";                    want = 'cron_enable.k=-!;cron_enable.m=-!' }
        @{ sql = "SELECT finance.fn_config_eur_in_currency('k', v_c, d);";                                        want = 'finance.k=-!' }
        @{ sql = "r := COALESCE(core.fn_config_get('f','a','r_' || b || '_x')::numeric, CASE b WHEN 'u' THEN 1.5 ELSE 2 END);"; want = 'a.r_*_x=2;a.r_u_x=1.5' }
        @{ sql = "v_def constant jsonb := '{`"s`":900}';`nFOR v_k IN SELECT jsonb_object_keys(v_def) LOOP v_t := core.fn_config_get('core','w', v_k);"; want = 'w.s=900' }
        @{ sql = "IF core.fn_config_get('core','a','k')::int > 5 THEN x := 1; END IF;`nSELECT count(*) INTO v_cnt FROM t;`nRETURN COALESCE(v_cnt, 60);"; want = 'a.k=-' }
        @{ sql = "v_w := core.fn_config_get('core','a','k')::int;`nx := coalesce(v_w, 99);";                      want = 'a.k=99' }
        @{ sql = "v_c := core.fn_config_get('core','a','k');`nx := CASE WHEN v_c ~ '^\d+$' THEN v_c::int ELSE 2 END;"; want = 'a.k=2' }
        @{ sql = "v_b := core.fn_config_require('core','a','k')::numeric;`nx := CASE WHEN v_b * 100 = 1 THEN 0 ELSE 1 END;"; want = 'a.k=-!' }
        @{ sql = "SELECT value AS w FROM core.config WHERE category='a' AND key='k';";                             want = 'a.k=-' }
        @{ sql = "x := COALESCE((SELECT NULLIF(c.value,'')::int FROM core.config c WHERE c.category='a' AND c.key='k'), 99);"; want = 'a.k=99' }
        @{ sql = "SELECT value FROM core.config WHERE category = v_cat; DELETE FROM core.config WHERE value = 'x';"; want = 'core.config.*.*=-' }
    )
    $errs = New-Object System.Collections.Generic.List[string]
    foreach ($s in $self) {
        $got = (@(Get-SqlReads $s.sql | ForEach-Object { "$($_.label)=$(if ($null -ne $_.fallback) { $_.fallback } else { '-' })$(if ($_.required) { '!' })" }) | Sort-Object) -join ';'
        if ($got -ne $s.want) { $errs.Add("Selbst-Assert: '$($s.sql)' -> erwartet '$($s.want)', gefunden '$got' -- Erkennung defekt") }
    }
    $js = @(Get-JsReads "={{ `$(`'L`').item.json.a.k || 5 }} {{ `$json.x.json.a.k }} {{ `$json.x.json.a.kx }}" @{ 'a.k' = 1 } | ForEach-Object { "$($_.label)=$(if ($null -ne $_.fallback) { $_.fallback } else { '-' })" }) -join ';'
    if ($js -ne 'a.k=5;a.k=-') { $errs.Add("Selbst-Assert JS: erwartet 'a.k=5;a.k=-', gefunden '$js' -- Erkennung defekt") }
    # Get-KernSources: gelesen wird nur, was das Manifest dem Dienst gibt.
    $ts = @(
        "// core.fn_config_get('x','a','k1') 'offen"
        "const u = 'https://a.b/*c*/'; /* scheduleKey: 'weg'"
        "*/ const web = /^https?:\/\//.test(u) && /['``]/.test(u); // enableKey: 'weg'"
        'const p = `in ${o ? `http://${u}` : ''''} // bleibt`;'
        "export default defineCron({ scheduleKey: 'plan', enableKey: null, model: { configKey: 'big' },"
        "  sql: ``SELECT core.fn_config_require('x','a','k2') -- it's`n, core.fn_config_get('x','a','k3')``,"
        "  one: 'SELECT COALESCE(core.fn_config_get(\'x\',\'a\',\'k4\'), \'7\')',"
        "  m: [modelId(ctx.db.as('host'), 'x', 'small'), modelId(db, 'x', key), modelId(def, pkg)] });"
        "async function modelId(db: Queryable, pkg: string, k: string) {}") -join "`n"
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('crs_' + [guid]::NewGuid().ToString('N'))
    try {
        foreach ($p in 'moved', 'stays') {
            New-Item -ItemType Directory -Force (Join-Path $dir $p 'kern' 'crons') | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $dir $p 'manifest.json'), $(if ($p -eq 'moved') { '{"runtime":"kern"}' } else { '{}' }))
            [System.IO.File]::WriteAllText((Join-Path $dir $p 'kern' 'crons' 'c.ts'), $ts)
        }
        $src = @(Get-KernSources (Join-Path $dir 'moved') 'crons')
        $got = "$(@(Get-KernSources (Join-Path $dir 'stays')).Count) $(@(Get-KernSources (Join-Path $dir 'moved') 'tools').Count) $($src.Rel) $($src.Name)"
        if ($got -cne '0 0 packages/moved/kern/crons/c.ts c') { $errs.Add("Selbst-Assert Get-KernSources: gefunden '$got' -- Erkennung defekt") }
        $code = [string]$src.Text
        # Zu core gehoert der Rahmen, aber nur im Dienst und nur ohne Part.
        foreach ($c in @(@{ mf = '{"runtime":"kern"}'; part = ''; want = 'packages/core/kern/lib/a.ts provisioning/kern/src/ingress/b.ts' }, @{ mf = '{"runtime":"kern"}'; part = 'lib'; want = 'packages/core/kern/lib/a.ts' }, @{ mf = '{}'; part = ''; want = '' })) {
            foreach ($f in @{ 'packages/core/manifest.json' = $c.mf; 'packages/core/kern/lib/a.ts' = 'a'; 'provisioning/kern/src/ingress/b.ts' = 'b' }.GetEnumerator()) {   # lint-ignore: erfundener Pfad
                New-Item -ItemType Directory -Force (Split-Path (Join-Path $dir $f.Key)) | Out-Null; [System.IO.File]::WriteAllText((Join-Path $dir $f.Key), $f.Value)
            }
            $got = @(Get-KernSources (Split-Path (Join-Path $dir 'packages/core/manifest.json')) $c.part | ForEach-Object { $_.Rel }) -join ' '
            if ($got -cne $c.want) { $errs.Add("Selbst-Assert Get-KernSources (core, Part '$($c.part)', $($c.mf)): erwartet '$($c.want)', gefunden '$got' -- Erkennung defekt") }
        }
        # Schalter der Morgen-Nachricht: Merker oder Notiz zaehlt, auch ueber die Empfaenger-Regel; eine blosse Liste nicht.
        $mig = Join-Path $dir 'moved' 'db' 'migrations'; New-Item -ItemType Directory -Force $mig | Out-Null
        foreach ($f in @{ fn_a = "core.fn_reminder_allowed('k_merker', p) AND core.fn_morning_reserve(p)"; fn_b = "FROM core.fn_who(d) LOOP PERFORM core.fn_morning_note(r)"
                          fn_who = "core.fn_reminder_allowed('k_wer', p)"; fn_list = "core.fn_reminder_allowed('k_liste', p) FROM core.fn_who(d)" }.GetEnumerator()) {
            [System.IO.File]::WriteAllText((Join-Path $mig "R__$($f.Key).sql"), "CREATE FUNCTION core.$($f.Key)() AS `$`$ SELECT $($f.Value); `$`$; -- core.fn_list()")
        }
        $got = @(Get-ReminderSwitchKeys $dir) -join ' '
        if ($got -cne 'k_merker k_wer') { $errs.Add("Selbst-Assert Get-ReminderSwitchKeys: erwartet 'k_merker k_wer', gefunden '$got' -- Erkennung defekt") }
    } finally { Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue }
    if ($code.Split("`n").Count -ne $ts.Split("`n").Count -or $code -match 'weg|k1|offen' -or -not $code.Contains('https://a.b/*c*/') -or -not $code.Contains('// bleibt`;')) { $errs.Add("Selbst-Assert Remove-TsComment: gefunden '$code' -- Erkennung defekt") }
    $got = (@(Get-TsReads $code 'x' | ForEach-Object { "$($_.pkg)/$($_.label)=$(if ($null -ne $_.fallback) { $_.fallback } else { '-' })$(if ($_.required) { '!' })" }) | Sort-Object) -join ';'
    $want = 'x/a.k2=-!;x/a.k3=-;x/a.k4=7;x/model.?=-!;x/model.big=-!;x/model.small=-!;x/schedule.plan=-!'
    if ($got -cne $want) { $errs.Add("Selbst-Assert TS: erwartet '$want', gefunden '$got' -- Erkennung defekt") }
    return , $errs.ToArray()
}
