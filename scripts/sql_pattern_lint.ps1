#Requires -Version 7.6
# sql_pattern_lint.ps1 -- SQL-Muster, die still falsch rechnen oder ablehnen (Regeln W6a..W6j, W6l, W6m).
# Scan: packages/*/db/migrations/R__*.sql und packages/*/db/*_init.sql (V__ sind eingefroren), ohne Kommentare; Text-Literale
# nur, wo die Regel sie prueft. W6e liest zusaetzlich die tool_-Workflows, W6f die Aufrufer in packages/, provisioning/,
# scripts/ und die Tests. Keine Ausnahmeliste, keine Zeilen-Marker: wo eine Form erlaubt ist, beschreibt die Regel sie messbar.
#
# Aufruf: .\scripts\sql_pattern_lint.ps1 [-Only W6a,W6d] [-Root <Baum>]   (-Root nur fuer den Test)
# Test: scripts/dev/sql_pattern_lint_test.ps1. Exit-Code = Anzahl Funde, hoechstens 255. Kein Docker, kein Netz.
param([string]$Root, [string[]]$Only = @())
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path.TrimEnd('\', '/')
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$u8 = New-Object System.Text.UTF8Encoding($false)
$counts = [ordered]@{}
function Get-Rel([string]$Full) { return $Full.Substring($Root.Length + 1).Replace('\', '/') }
function Test-Rule([string]$Id) { return (-not $Only.Count) -or ($Only -contains $Id) }

# Kommentar-/Text-Maskierung: dieselbe Funktion wie im Schwellen-Lint, aus dessen Quelltext geladen (eine Adresse).
$scannerFile = Join-Path $PSScriptRoot 'threshold_literal_lint.ps1'
$scannerAst = [System.Management.Automation.Language.Parser]::ParseFile($scannerFile, [ref]$null, [ref]$null)
$splitSql = $scannerAst.Find({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Split-Sql' }, $true)
if (-not $splitSql) { Write-Host "sql_pattern_lint: Split-Sql fehlt in $scannerFile" -ForegroundColor Red; exit 1 }
. ([scriptblock]::Create($splitSql.Extent.Text))

function Find-Close([string]$Mask, [int]$Open) {
    $d = 0
    for ($i = $Open; $i -lt $Mask.Length; $i++) {
        if ($Mask[$i] -eq '(') { $d++ } elseif ($Mask[$i] -eq ')') { $d--; if ($d -eq 0) { return $i } }
    }
    return $Mask.Length - 1
}
# Teile zwischen $From und $To (exklusiv) an Kommas der Klammer-Ebene 0 -> @{start; end}.
function Split-Top([string]$Mask, [int]$From, [int]$To) {
    $out = New-Object System.Collections.Generic.List[object]
    $d = 0; $s = $From
    for ($i = $From; $i -lt $To; $i++) {
        $c = $Mask[$i]
        if ($c -eq '(' -or $c -eq '[') { $d++ } elseif ($c -eq ')' -or $c -eq ']') { $d-- }
        elseif ($c -eq ',' -and $d -eq 0) { $out.Add(@{ start = $s; end = $i }); $s = $i + 1 }
    }
    $out.Add(@{ start = $s; end = $To })
    return , $out
}

$fnRx = [regex]'(?i)\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE)\s+(?:([a-z_]\w*)\.)?([a-z_]\w*)\s*\('
# Funktionen einer Datei: Segment vom CREATE bis zum Semikolon nach dem Rumpf, head = Maske ohne Rumpf (Attribute).
function Get-SqlFunctions($File) {
    $mask = $File.mask; $code = $File.code
    foreach ($m in $fnRx.Matches($mask)) {
        $open = $m.Index + $m.Length - 1
        $close = Find-Close $mask $open
        $tag = [regex]::Match($code.Substring($close), '\$([A-Za-z_]\w*)?\$')
        $semi = $mask.IndexOf(';', $close)
        $bodyStart = -1; $bodyEnd = -1
        if ($tag.Success -and ($semi -lt 0 -or $close + $tag.Index -lt $semi)) {
            $bodyStart = $close + $tag.Index + $tag.Length
            $bodyEnd = $code.IndexOf($tag.Value, $bodyStart, [System.StringComparison]::Ordinal)
            if ($bodyEnd -lt 0) { $bodyEnd = $code.Length }
            $semi = $mask.IndexOf(';', [Math]::Min($bodyEnd + $tag.Length, $mask.Length))
        }
        $end = if ($semi -lt 0) { $mask.Length } else { $semi + 1 }
        $head = if ($bodyStart -lt 0) { $mask.Substring($m.Index, $end - $m.Index) } else {
            $mask.Substring($m.Index, $bodyStart - $m.Index) + ' ' + $mask.Substring($bodyEnd, [Math]::Max(0, $end - $bodyEnd))
        }
        $params = @{}
        foreach ($sp in (Split-Top $mask ($open + 1) $close)) {
            $pm = [regex]::Match($mask.Substring($sp.start, $sp.end - $sp.start).Trim(), '(?is)^(?:(?:IN|OUT|INOUT|VARIADIC)\s+)?([a-z_]\w*)\s+([a-z_][\w ]*(?:\[\])?)')
            if ($pm.Success) { $params[$pm.Groups[1].Value.ToLowerInvariant()] = ($pm.Groups[2].Value -replace '(?i)\s+DEFAULT\b.*$', '').Trim().ToLowerInvariant() }
        }
        [pscustomobject]@{
            file = $File; schema = $m.Groups[1].Value.ToLowerInvariant(); name = $m.Groups[2].Value.ToLowerInvariant()
            start = $m.Index; end = $end; head = $head; params = $params
        }
    }
}

# --- Einlesen --------------------------------------------------------------------------------------------------------
$sqlFiles = New-Object System.Collections.Generic.List[object]
$pkgRoot = Join-Path $Root 'packages'
if (Test-Path $pkgRoot) {
    foreach ($pkg in Get-ChildItem $pkgRoot -Directory) {
        $db = Join-Path $pkg.FullName 'db'
        if (-not (Test-Path $db)) { continue }
        $list = @(Get-ChildItem $db -File -Filter '*_init.sql')
        $mig = Join-Path $db 'migrations'
        if (Test-Path $mig) { $list += @(Get-ChildItem $mig -File -Filter 'R__*.sql') }
        foreach ($f in $list) {
            $sp = Split-Sql ([System.IO.File]::ReadAllText($f.FullName, $u8))
            $file = [pscustomobject]@{ rel = (Get-Rel $f.FullName); name = $f.Name; package = $pkg.Name; code = $sp.code; mask = $sp.mask; functions = @() }
            $file.functions = @(Get-SqlFunctions $file)
            $sqlFiles.Add($file)
        }
    }
}

function Add-Finding([string]$Rule, $File, [int]$Pos, [string]$Message) {
    $line = if ($Pos -ge 0) { ':' + (([regex]::Matches($File.code.Substring(0, $Pos), "`n")).Count + 1) } else { '' }
    Write-Host "  [FAIL] [$Rule] $($File.rel)$line  $Message" -ForegroundColor Red
    if ($counts.Contains($Rule)) { $counts[$Rule]++ } else { $counts[$Rule] = 1 }
}
function Get-FunctionAt($File, [int]$Pos) {
    foreach ($fn in $File.functions) { if ($Pos -ge $fn.start -and $Pos -lt $fn.end) { return $fn } }
    return $null
}

# Linker Operand vor Position $Pos: zurueck bis AND/OR/NOT/IF/ELSIF/WHEN der eigenen Klammer-Ebene oder zur oeffnenden Klammer.
function Get-LeftOperand($File, [int]$From, [int]$Pos) {
    $mask = $File.mask; $d = 0
    for ($i = $Pos - 1; $i -ge $From; $i--) {
        $c = $mask[$i]
        if ($c -eq ')') { $d++ }
        elseif ($c -eq '(') { if ($d -eq 0) { break }; $d-- }
        elseif ($d -eq 0 -and $c -match '\s') {
            if ($mask.Substring($From, $i - $From) -match '(?i)\b(AND|OR|NOT|IF|ELSIF|WHEN)$') { break }
        }
    }
    return $File.code.Substring($i + 1, $Pos - $i - 1).Trim()
}
# Ausdruck als Regex, Leerraum um Operatoren frei.
function Get-LooseRx([string]$Expr) { return ([regex]::Escape(($Expr -replace '\s+', '')) -replace '(->>|->)', '\s*$1\s*') }

# --- W6a: NOT IN ist bei NULL weder wahr noch falsch, die Ablehnung faellt aus ----------------------------------------
if (Test-Rule 'W6a') {
    foreach ($file in $sqlFiles) {
        foreach ($m in [regex]::Matches($file.mask, '(?i)\bNOT\s+IN\s*\((?!\s*(SELECT|WITH)\b)')) {
            $before = $file.mask.Substring(0, $m.Index)
            $kw = [regex]::Match($before, '(?i)(;|\b(IF|ELSIF|WHEN|WHERE|ON|SELECT|BEGIN|THEN|HAVING)\b)', 'RightToLeft')
            if (-not $kw.Success -or $kw.Value -notmatch '(?i)^(IF|ELSIF|WHEN)$') { continue }
            $operand = Get-LeftOperand $file $kw.Index $m.Index
            $var = [regex]::Match($operand, "(?i)\b([pv]_\w+|p(?=\s*->))(\s*->>?\s*('[^']*'|[pv]_\w+))*")
            if (-not $var.Success -or $operand -match '(?i)\bCOALESCE\s*\(') { continue }
            $fn = Get-FunctionAt $file $m.Index
            $from = if ($fn) { $fn.start } else { 0 }
            $then = [regex]::Match($file.mask.Substring($m.Index), '(?i)\bTHEN\b')
            $to = if ($then.Success) { $m.Index + $then.Index } else { $file.mask.Length }
            $scope = $file.code.Substring($from, $to - $from)
            $x = '(?<![\w.])' + (Get-LooseRx $var.Value)
            $protected = $scope -match "(?i)$x\s*IS\s+(NOT\s+)?NULL\b" -or
                $scope -match "(?i)\bNULLIF\s*\(\s*$x\s*,[^()]*\)\s*IS\s+(NOT\s+)?NULL\b" -or
                $scope -match "(?i)$x(\s+[a-z]+(\s+NOT\s+NULL)?)?\s*:=[^;]*\bCOALESCE\s*\("
            $key = [regex]::Match($var.Value, "^([\w]+)\s*->>?\s*'([^']*)'$")
            if ($key.Success -and $scope -match "(?i)(?<![\w.])$($key.Groups[1].Value)\s*\?\s*'$([regex]::Escape($key.Groups[2].Value))'") { $protected = $true }
            if (-not $protected) { Add-Finding 'W6a' $file $m.Index "'$($var.Value) NOT IN (...)' laesst NULL durch -> '$($var.Value) IS NULL OR ...' oder COALESCE" }
        }
    }
}

# --- W6b: eine Adresse fuer die Chat-ID-Pruefung (Laengen und Vorzeichen driften sonst, ::bigint wirft) ----------------
if (Test-Rule 'W6b') {
    foreach ($file in $sqlFiles) {
        foreach ($m in [regex]::Matches($file.mask, '!?~\*?(?=\s*'')')) {
            if ($m.Value -notmatch '^!?~') { continue }
            $lit = [regex]::Match($file.code.Substring($m.Index + $m.Length), "^\s*'((?:[^']|'')*)'")
            if ($lit.Groups[1].Value -notmatch '\[0-9\]|\\d') { continue }
            $fn = Get-FunctionAt $file $m.Index
            if ($fn -and $fn.name -in 'fn_chat_id_numeric', 'fn_chat_id_ok') { continue }
            $operand = Get-LeftOperand $file ([Math]::Max(0, $m.Index - 200)) $m.Index
            if ($operand -notmatch '(?i)chat') { continue }
            Add-Finding 'W6b' $file $m.Index "Chat-ID von Hand geprueft ($operand) -> core.fn_chat_id_numeric"
        }
    }
}

# --- W6c: eine unlesbare Eingabe wirft am rohen Cast, statt abgelehnt zu werden ----------------------------------------
if (Test-Rule 'W6c') {
    $numTypes = 'numeric|decimal|int|integer|bigint|smallint|int2|int4|int8|real|double\s+precision|float\d?'
    foreach ($file in $sqlFiles) {
        foreach ($fn in $file.functions) {
            if (-not $fn.params.Count) { continue }
            $body = $file.mask.Substring($fn.start, $fn.end - $fn.start)
            $casts = @([regex]::Matches($body, "(?i)::\s*($numTypes)\b") | ForEach-Object { @{ pos = $fn.start + $_.Index; cast = $false } })
            $casts += @([regex]::Matches($body, "(?i)\bCAST\s*\(") | ForEach-Object { @{ pos = $fn.start + $_.Index + $_.Length - 1; cast = $true } })
            foreach ($c in $casts) {
                if ($c.cast) {
                    $close = Find-Close $file.mask $c.pos
                    $as = [regex]::Match($file.code.Substring($c.pos + 1, $close - $c.pos - 1), "(?is)^(.*)\bAS\s+($numTypes)\b")
                    if (-not $as.Success) { continue }
                    $operand = $as.Groups[1].Value
                } else {
                    # Operand: Bezeichner oder Klammergruppe, davor hoechstens eine durchreichende Funktion.
                    $i = $c.pos - 1
                    if ($file.mask[$i] -eq ')') {
                        $d = 0
                        for (; $i -gt $fn.start; $i--) { if ($file.mask[$i] -eq ')') { $d++ } elseif ($file.mask[$i] -eq '(') { $d--; if ($d -eq 0) { break } } }
                        $call = [regex]::Match($file.mask.Substring($fn.start, $i - $fn.start), '([\w.]+)\s*$').Groups[1].Value
                        if ($call -and $call -notmatch '(?i)^(NULLIF|COALESCE|btrim|trim|replace|lower|SELECT|THEN|ELSE|WHEN|AND|OR|IF|RETURN|IN|BY)$') { continue }
                        $operand = $file.code.Substring($i, $c.pos - $i)
                    } else {
                        $operand = [regex]::Match($file.code.Substring($fn.start, $c.pos - $fn.start), "([\w.]+(\s*->>\s*'[^']*')?)$").Value
                    }
                }
                # (fn(...))::int castet das Ergebnis der fn, nicht die Eingabe.
                $inner = [regex]::Match($operand, '^[\s(]*([\w.]+)\s*\(').Groups[1].Value
                if ($inner -and $inner -notmatch '(?i)^(NULLIF|COALESCE|btrim|trim|replace|lower)$') { continue }
                foreach ($e in [regex]::Matches($operand,"(?i)(?<![\w.'>])([a-z_]\w*)(\s*->>\s*'([^']*)')?(?![\w(.])")) {
                    $name = $e.Groups[1].Value.ToLowerInvariant()
                    if (-not $fn.params.ContainsKey($name)) { continue }
                    $type = $fn.params[$name]
                    if ($e.Groups[2].Success) { if ($type -notmatch '^jsonb?\b') { continue } } elseif ($type -notmatch '^(text|varchar|character)') { continue }
                    $x = '(?<![\w.])' + (Get-LooseRx $e.Value)
                    $before = $file.code.Substring($fn.start, $c.pos - $fn.start)
                    $guarded = $before -match "(?i)$x(\s*,\s*'[^']*'\s*\))?\s*!?~" -or $before -match "(?i)\b(pg_input_is_valid|fn_chat_id_numeric|fn_chat_id_ok)\s*\(\s*$x\s*[,)]"
                    if ($e.Groups[2].Success -and $before -match "(?i)\bjsonb_typeof\s*\(\s*$name\s*->\s*'$([regex]::Escape($e.Groups[3].Value))'") { $guarded = $true }
                    if (-not $guarded) { Add-Finding 'W6c' $file $c.pos "roher Zahl-Cast auf Eingabe '$($e.Value)' -> vorher pg_input_is_valid pruefen und mit {ok:false} ablehnen (finance: fn_parse_numeric_or_null, fn_parse_small_int)" }
                    break
                }
            }
        }
    }
}

# --- W6d: Geld rundet finance.fn_round_money (Nachkommastellen je Waehrung); Zahltexte haengen nicht an lc_numeric -----
if (Test-Rule 'W6d') {
    foreach ($file in $sqlFiles) {
        if ($file.package -eq 'finance') {
            foreach ($m in [regex]::Matches($file.mask, '(?i)(?<![\w.])round\s*\(')) {
                $open = $m.Index + $m.Length - 1
                $parts = Split-Top $file.mask ($open + 1) (Find-Close $file.mask $open)
                if ($parts.Count -ne 2 -or $file.mask.Substring($parts[1].start, $parts[1].end - $parts[1].start).Trim() -ne '2') { continue }
                # Faktor 100 = Prozent, kein Betrag.
                if ($file.mask.Substring($parts[0].start, $parts[0].end - $parts[0].start) -match '(?<![\w.])100(\.0+)?\s*\*|\*\s*100(\.0+)?(?![\w.])') { continue }
                Add-Finding 'W6d' $file $m.Index 'round(..., 2) rundet an der Waehrung vorbei -> finance.fn_round_money(betrag, waehrung)'
            }
        }
        foreach ($m in [regex]::Matches($file.mask, '(?i)\bto_char\s*\(')) {
            $open = $m.Index + $m.Length - 1
            $parts = Split-Top $file.mask ($open + 1) (Find-Close $file.mask $open)
            if ($parts.Count -ne 2) { continue }
            $format = $file.code.Substring($parts[1].start, $parts[1].end - $parts[1].start)
            if ($format -match "'[^']*[09][^']*'" -and $format -match "(?i)'[^']*[DG][^']*'") {
                Add-Finding 'W6d' $file $m.Index "to_char-Zahlformat mit D/G haengt an lc_numeric -> '.' bzw. ',' schreiben oder core.fn_ui_num"
            }
        }
    }
}

# --- W6e: eine Ablehnung kommt als {ok:false} beim Aufrufer an: nicht verwerfen, nicht werfen ---------------------------
if (Test-Rule 'W6e') {
    $jsonbFns = @{}
    foreach ($file in $sqlFiles) {
        foreach ($fn in $file.functions) { if ($fn.head -match '(?i)\bRETURNS\s+jsonb?\b') { $jsonbFns["$($fn.schema).$($fn.name)"] = $true } }
    }
    # Werkzeug-fns: von einem tool_-Workflow aufgerufen.
    $toolFns = @{}
    foreach ($wf in @(Get-ChildItem (Join-Path $Root 'packages\*\workflows\*.json') -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\.tool_' })) {
        foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($wf.FullName, $u8), '\b([a-z][a-z0-9_]*\.fn_\w+)\s*\(')) { $toolFns[$m.Groups[1].Value] = $true }
    }
    foreach ($file in $sqlFiles) {
        foreach ($m in [regex]::Matches($file.mask, '(?i)\bPERFORM\s+([a-z_]\w*\.\w+)\s*\(')) {
            $callee = $m.Groups[1].Value.ToLowerInvariant()
            if ($jsonbFns.ContainsKey($callee)) { Add-Finding 'W6e' $file $m.Index "PERFORM verwirft das Ergebnis von $callee -> zuweisen und {ok:false} weiterreichen" }
        }
        foreach ($fn in $file.functions) {
            if (-not $toolFns.ContainsKey("$($fn.schema).$($fn.name)")) { continue }
            foreach ($m in [regex]::Matches($file.mask.Substring($fn.start, $fn.end - $fn.start), '(?i)\bRAISE\s+EXCEPTION\b[^;]*;')) {
                $stmt = $file.code.Substring($fn.start + $m.Index, $m.Length)
                # Eigene Codes faengt die fn selbst; config_-Fehler sollen abbrechen (kein Ersatzwert im Code).
                if ($stmt -match "(?i)ERRCODE\s*=\s*'LA\d" -or $stmt -match "(?i)^RAISE\s+EXCEPTION\s+'config_") { continue }
                Add-Finding 'W6e' $file ($fn.start + $m.Index) "RAISE in der Werkzeug-fn $($fn.name) -> jsonb {ok:false, code, reason} zurueckgeben"
            }
        }
    }
}

# --- W6f: toter Code (fn nur noch von Tests gehalten) und ungetestete R__fn_ ----------------------------------------------
if (Test-Rule 'W6f') {
    $used = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    # UnionWith statt einer Schleife je Wort: Millionen Woerter.
    function Add-Words([string]$Text) { $used.UnionWith([string[]][regex]::Split($Text, '\W+')) }
    # Anlegen, Loeschen, Rechte: nennen die fn, rufen sie aber nicht.
    function Remove-SqlDdl([string]$Sql) {
        $s = $Sql -replace '(?i)\b(CREATE(\s+OR\s+REPLACE)?|DROP|ALTER|COMMENT\s+ON)\s+(FUNCTION|PROCEDURE)\s+(IF\s+EXISTS\s+)?[\w.]+', ' '
        return $s -replace '(?i)\b(GRANT|REVOKE)\b[^;]*;', ' '
    }
    foreach ($file in $sqlFiles) {
        $a = $file.code.ToCharArray()
        # Ein Selbstaufruf haelt die fn nicht am Leben.
        foreach ($fn in $file.functions) {
            foreach ($m in [regex]::Matches($file.code.Substring($fn.start, $fn.end - $fn.start), "(?i)\b$($fn.name)\b")) {
                for ($i = 0; $i -lt $m.Length; $i++) { $a[$fn.start + $m.Index + $i] = ' ' }
            }
        }
        Add-Words (Remove-SqlDdl ([string]::new($a)))
    }
    $scanned = @{}; foreach ($file in $sqlFiles) { $scanned[$file.rel] = $true }
    foreach ($top in 'packages', 'provisioning', 'scripts') {
        $dir = Join-Path $Root $top
        if (-not (Test-Path $dir)) { continue }
        foreach ($f in Get-ChildItem $dir -Recurse -File) {
            $rel = Get-Rel $f.FullName
            # Aufrufer sind weder Tests noch Lints (die nennen fn-Namen nur in Regeln und Meldungen).
            if ($scanned[$rel] -or $rel -match '^scripts/(dev/|[^/]*_lint\.ps1$)|/node_modules/') { continue }
            $ext = $f.Extension.ToLowerInvariant()
            if ($ext -notin '.sql', '.json', '.ps1', '.sh', '.js', '.py', '.tpl' -and -not ($ext -eq '.md' -and $rel -match '/contexts/')) { continue }
            $text = [System.IO.File]::ReadAllText($f.FullName, $u8)
            if ($rel -match '^packages/[^/]+/workflows/[^/]+\.json$') {
                $nodes = @(($text | ConvertFrom-Json).nodes | Where-Object { $_.type -ne 'n8n-nodes-base.stickyNote' })
                $text = ($nodes | ForEach-Object { $_.parameters } | ConvertTo-Json -Depth 30 -Compress) -replace '\\[nrt]', ' '
            } elseif ($ext -eq '.sql') { $text = Remove-SqlDdl (($text -replace '(?s)/\*.*?\*/', ' ') -replace '--[^\r\n]*', '') }
            elseif ($ext -in '.ps1', '.sh', '.py', '.tpl') { $text = $text -replace '(?m)^\s*#.*$', '' }
            elseif ($ext -eq '.js') { $text = $text -replace '(?m)^\s*//.*$', '' }
            Add-Words $text
        }
    }
    $tested = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    $testDir = Join-Path $Root 'tests'
    if (Test-Path $testDir) {
        foreach ($f in Get-ChildItem $testDir -Recurse -File | Where-Object { $_.Extension -in '.sql', '.json' }) {
            $text = [System.IO.File]::ReadAllText($f.FullName, $u8)
            if ($f.Extension -eq '.sql') { $text = ($text -replace '(?s)/\*.*?\*/', ' ') -replace '--[^\r\n]*', '' }
            foreach ($m in [regex]::Matches($text, '\b([A-Za-z_]\w*)\s*\(')) { [void]$tested.Add($m.Groups[1].Value) }
        }
    }
    foreach ($file in $sqlFiles) {
        foreach ($fn in $file.functions) {
            if (-not $used.Contains($fn.name)) { Add-Finding 'W6f' $file $fn.start "$($fn.schema).$($fn.name) ist ohne Aufrufer ausserhalb von tests/ -> fn samt Test loeschen oder anschliessen" }
        }
        if ($file.name -like 'R__fn_*' -and $file.functions.Count -and -not @($file.functions | Where-Object { $tested.Contains($_.name) }).Count) {
            Add-Finding 'W6f' $file -1 "wird in keinem Test aufgerufen -> tests/db/$($file.package)/test_$($file.name -replace '^R__', '')"
        }
    }
}

# --- W6g: '_' ist in LIKE ein Joker fuer jedes Zeichen -------------------------------------------------------------------
if (Test-Rule 'W6g') {
    foreach ($file in $sqlFiles) {
        foreach ($m in [regex]::Matches($file.mask, "(?i)\bI?LIKE\b(\s+(ANY|ALL)\s*\(|(?=\s*E?'))")) {
            $from = $m.Index + $m.Length
            $span = if ($m.Groups[2].Success) { $file.code.Substring($from, (Find-Close $file.mask ($from - 1)) - $from) }
            else { [regex]::Match($file.code.Substring($from), "(?i)^\s*E?'(?:[^']|'')*'").Value }
            foreach ($lit in [regex]::Matches($span, "'((?:[^']|'')*)'")) {
                if (($lit.Groups[1].Value -replace '\\.', '').Contains('_')) {
                    Add-Finding 'W6g' $file $m.Index "'_' im LIKE-Muster $($lit.Value) passt auf jedes Zeichen -> '\_' oder starts_with()"
                }
            }
        }
    }
}

# --- W6h: Inits laufen bei jedem Apply, DROP + ADD sperrt die Tabelle und prueft jede Zeile neu ---------------------------
if (Test-Rule 'W6h') {
    foreach ($file in $sqlFiles | Where-Object { $_.name -like '*_init.sql' }) {
        foreach ($m in [regex]::Matches($file.mask, '(?i)\bDROP\s+CONSTRAINT\s+(?:IF\s+EXISTS\s+)?(\w+)')) {
            if ($file.mask -notmatch "(?i)\bADD\s+CONSTRAINT\s+$($m.Groups[1].Value)\b") { continue }
            $before = $file.mask.Substring(0, $m.Index)
            # Block-IF ohne die DDL-Form "IF [NOT] EXISTS <name>".
            $open = [regex]::Matches($before, '(?i)(?<!\bEND\s+)\bIF\b(?!\s+(NOT\s+)?EXISTS\s+[A-Za-z_"])').Count
            if ($open -gt [regex]::Matches($before, '(?i)\bEND\s+IF\b').Count) { continue }
            Add-Finding 'W6h' $file $m.Index "Constraint $($m.Groups[1].Value) wird bei jedem Apply neu gebaut -> nur bei abweichender Definition (IF ... pg_get_constraintdef) oder einmalig per V__"
        }
    }
}

# --- W6i: eine DEFINER-fn ist ohne REVOKE fuer jede Rolle ausfuehrbar ----------------------------------------------------
if (Test-Rule 'W6i') {
    foreach ($file in $sqlFiles) {
        foreach ($fn in $file.functions) {
            if ($fn.head -notmatch '(?i)\bSECURITY\s+DEFINER\b') { continue }
            $full = if ($fn.schema) { "$($fn.schema)\.$($fn.name)" } else { $fn.name }
            if ($file.mask -notmatch "(?i)\bREVOKE\s+(ALL|EXECUTE)(\s+PRIVILEGES)?\s+ON\s+FUNCTION\s+$full\b[^;]*\bFROM\b[^;]*\bPUBLIC\b") {
                Add-Finding 'W6i' $file $fn.start "SECURITY DEFINER ohne 'REVOKE ALL ON FUNCTION $($fn.schema).$($fn.name)(...) FROM PUBLIC' in derselben Datei"
            }
        }
    }
}

# --- W6j: gleiche Sortierwerte ordnet Postgres beliebig, die Zeilen der App springen ---------------------------------------
if (Test-Rule 'W6j') {
    foreach ($file in $sqlFiles | Where-Object { $_.name -like 'R__fn_app_screen_*' }) {
        foreach ($m in [regex]::Matches($file.mask, '(?i)\bORDER\s+BY\b')) {
            $d = 0
            for ($i = $m.Index + $m.Length; $i -lt $file.mask.Length; $i++) {
                $c = $file.mask[$i]
                if ($c -eq '(') { $d++ } elseif ($c -eq ')') { if ($d -eq 0) { break }; $d-- }
                elseif ($d -eq 0 -and ($c -eq ';' -or $file.mask.Substring($i) -match '^(?i)\s(LIMIT|OFFSET|ROWS|RANGE|FOR|UNION|INTO|LOOP)\b')) { break }
            }
            $last = (Split-Top $file.mask ($m.Index + $m.Length) $i)[-1]
            $key = ($file.code.Substring($last.start, $last.end - $last.start) -replace '(?i)\s+(ASC|DESC|NULLS\s+(FIRST|LAST))\b', '').Trim()
            if ($key -match '(?i)^([\w]+\.)?(\w+_)?id$') { continue }
            # Positions-Spalten: WITH ORDINALITY und row_number() sind je Menge eindeutig; bei einer VALUES-Liste zaehlt die
            # erste Alias-Spalte, ob ihre Werte eindeutig sind, prueft der Lint nicht.
            $fn = Get-FunctionAt $file $m.Index
            $body = if ($fn) { $file.mask.Substring($fn.start, $fn.end - $fn.start) } else { $file.mask }
            $name = [regex]::Escape(($key -replace '^\w+\.', ''))
            if ($key -match '^([\w]+\.)?\w+$' -and ($body -match "(?i)WITH\s+ORDINALITY\s+(AS\s+)?\w+\s*\([^)]*\b$name\s*\)" -or
                    $body -match "(?i)\brow_number\s*\(\s*\)\s*OVER\s*\((?:[^()]|\([^()]*\))*\)\s+AS\s+$name\b" -or
                    $body -match "(?i)\)\s*\)\s*(AS\s+)?\w+\s*\(\s*$name\s*,")) { continue }
            $rowNumbers = @([regex]::Matches($body, '(?i)\brow_number\s*\(\s*\)\s*OVER\s*\((?:[^()]|\([^()]*\))*\)\s+AS\s+(\w+)') | ForEach-Object { $_.Groups[1].Value })
            if ($rowNumbers.Count -and $body -match "(?i)\b\w+\.($($rowNumbers -join '|'))\s+AS\s+$name\b") { continue }
            # Feste Liste: "SELECT <Zahl> AS name ... UNION ALL ..." ohne FROM je Zweig liefert hoechstens eine Zeile je Zweig.
            # Die Zahlen der weiteren Zweige (auch doppelte) prueft der Lint nicht.
            $qual = [regex]::Match($key, '^(\w+)\.\w+$').Groups[1].Value
            $source = [regex]::Match($file.mask.Substring($i), '(?i)\bFROM\s*\(')
            if ($qual -and $source.Success) {
                $open = $i + $source.Index + $source.Length - 1
                $close = Find-Close $file.mask $open
                $list = $file.mask.Substring($open + 1, $close - $open - 1)
                $top = $list
                while ($top -match '\([^()]*\)') { $top = $top -replace '\([^()]*\)', ' ' }
                if ($file.mask.Substring($close + 1) -match "(?i)^\s*(AS\s+)?$qual\b" -and $list -match "(?i)^\s*SELECT\s+-?\d+\s+AS\s+$name\b" -and
                    $top -match '(?i)\bUNION\s+ALL\b' -and ($top -replace '(?i)\bDISTINCT\s+FROM\b', ' ') -notmatch '(?i)\bFROM\b') { continue }
            }
            Add-Finding 'W6j' $file $m.Index "ORDER BY endet auf '$key' -> als letzten Schluessel die id (oder die Positions-Spalte) anhaengen"
        }
    }
}

# --- W6l: Aufrufer verzweigen auf code, Menschen lesen reason --------------------------------------------------------------
if (Test-Rule 'W6l') {
    $hint = "Ablehnung ohne 'code' und 'reason' -> jsonb_build_object('ok', false, 'code', '<slug>', 'reason', <Text>)"
    foreach ($file in $sqlFiles) {
        foreach ($m in [regex]::Matches($file.mask, '(?i)\bjsonb?_build_object\s*\(')) {
            $open = $m.Index + $m.Length - 1
            $close = Find-Close $file.mask $open
            $parts = Split-Top $file.mask ($open + 1) $close
            $keys = @{}
            for ($i = 0; $i + 1 -lt $parts.Count; $i += 2) {
                $keys[$file.code.Substring($parts[$i].start, $parts[$i].end - $parts[$i].start).Trim().Trim("'")] =
                    $file.code.Substring($parts[$i + 1].start, $parts[$i + 1].end - $parts[$i + 1].start).Trim()
            }
            if ($keys['ok'] -ne 'false' -or ($keys.ContainsKey('code') -and $keys.ContainsKey('reason'))) { continue }
            # An eine fremde Ablehnung angehaengt: code und reason kommen von dort.
            if (-not $keys.ContainsKey('code') -and -not $keys.ContainsKey('reason') -and
                ($file.mask.Substring(0, $m.Index) -match '\|\|\s*$' -or $file.mask.Substring($close + 1) -match '^\s*\|\|')) { continue }
            Add-Finding 'W6l' $file $m.Index $hint
        }
        foreach ($m in [regex]::Matches($file.code, "'\{(?:[^']|'')*""ok""\s*:\s*false(?:[^']|'')*\}'")) {
            if ($m.Value -notmatch '"code"\s*:' -or $m.Value -notmatch '"reason"\s*:') { Add-Finding 'W6l' $file $m.Index $hint }
        }
    }
}

# --- W6m: rechnet der Bildschirm selbst, nennt er eine andere Zahl als der Chat --------------------------------------------
if (Test-Rule 'W6m') {
    foreach ($file in $sqlFiles | Where-Object { $_.name -like 'R__fn_app_screen_*' }) {
        foreach ($m in [regex]::Matches($file.mask, '(?i)(?<![\w.])(sum|round)\s*\(')) {
            Add-Finding 'W6m' $file $m.Index "$($m.Groups[1].Value.ToLowerInvariant())() im App-Bildschirm -> die zustaendige fn oder View rechnen lassen"
        }
    }
}

# --- Abschluss -------------------------------------------------------------------------------------------------------
$total = 0; foreach ($k in $counts.Keys) { $total += $counts[$k] }
if ($total -eq 0) { Write-Host "sql_pattern_lint: OK ($($sqlFiles.Count) SQL-Dateien)" -ForegroundColor Green }
else { Write-Host "sql_pattern_lint: $total Funde ($(($counts.Keys | Sort-Object | ForEach-Object { "$_=$($counts[$_])" }) -join ', '))" -ForegroundColor Red }
exit ([Math]::Min($total, 255))
