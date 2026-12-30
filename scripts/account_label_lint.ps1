#Requires -Version 7.6
# account_label_lint.ps1 -- Waechter fuer "ein Konto wird nie ohne sein Zeichen genannt".
# Anzeige eines Kontos = finance.fn_account_label(emoji, account_type, name); Bild-Daten tragen symbol + name.
# Muster-Lint mit einer Datenfluss-Stufe innerhalb einer fn (kein Taint ueber mehrere Variablen, kein dynamisches SQL:
# das deckt tests/db/finance/test_account_label_canary.sql zur Laufzeit).
#
# S (SQL: packages/*/db/**/*.sql und die SQL-Strings in packages/*/build/**/*.ps1 und packages/*/kern/**/*.ts):
#   Quelle  = <alias>.name mit Alias an finance.accounts gebunden (FROM/JOIN ... finance.accounts x), <var>.name einer
#             Variable aus finance.accounts (%ROWTYPE, SELECT * INTO v FROM finance.accounts), eine Spalte/ein Schluessel
#             mit Kontonamen (account_name, depot_name, <rolle>_account_name, settlement_name), und eine Variable, der eine
#             Quelle zugewiesen wird (v := a.name; SELECT a.name INTO v).
#   Rot     = Quelle in Ausgabe-Position: jsonb-Wert, SELECT-Liste, format()/||, string_agg/array_agg.
#   Riegel  = fn, die Konten liest und EXECUTE nutzt oder einen Namen ueber mehr als eine Variable weiterreicht: Das Muster
#             sieht den Weg nicht sicher, darum muss tests/db/finance/test_account_label_canary.sql sie aufrufen (sonst rot).
#   Erlaubt = Argument von fn_account_label/fn_account_name_without_emoji/fn_app_account_value/fn_name_matches;
#             Vergleich, WHERE/ON/ORDER BY/GROUP BY/PARTITION BY; Zuweisung (wird selbst zur Quelle);
#             Regel R: Schluessel/Spalte X, wenn dasselbe Objekt bzw. Statement X_label, label oder symbol ausgibt.
# W (Workflow-Defs packages/*/build/workflows/**/*.ps1): Eine Karten-Zeile (New-HitlLine/New-HitlNote/-Params/-TitleParams,
#   Get-UiTextExpr, Aufruf einer Zeilen-Closure "& $x") liest ein Konto-Namensfeld (*account_name, depot_name,
#   settlement_name, ...) -> rot; ein Label-Key aus der Konto-Vokabel muss einen Ausdruck mit "label" lesen.
#   Bedingungen (-If "...") zaehlen nicht. Im Dienst kern (packages/*/kern/**/*.ts) ebenso fuer jeden Aufruf mit Text-Key vorn, jede Funktion
#   mit Rueckgabe CardLine, { label: ... } und (title_)params: { ... }; ein Konto-Key darf dort auch keine Modell-Eingabe
#   (p.x, i.x, entry.x, chosen.x) und kein x.name zeigen. Ein roher Name unter anderem Feldnamen faellt nur in der Abfrage auf (S).
# Ausnahmen: scripts/build/account_label_allowlist.json (scripts/lib/lint_allowlist.ps1, Form {name, reason}; neue Eintraege
#   zeigt rule-changes in der Anfrage bei GitHub, das Ja des Owners gibt sie frei). Listen: "sql" und "workflow" (dauerhaft, mit Grund),
#   "followup" (Stelle mit beschlossenem Folgeplan: Mini-App, Monats-Check-Welle, Datei einer anderen Session; Treffer
#   werden gemeldet, nicht als Fehler gezaehlt). Name =
#   "<pfad>|<fn oder Datei>|<Ausdruck>". Ein Eintrag ohne Treffer ist rot (Liste schrumpft nur).
# Aufruf: .\scripts\account_label_lint.ps1 [-Root <Baum>] [-AllowFile <json>] [-List]
#   -Root/-AllowFile nur fuer scripts/dev/account_label_lint_test.ps1 (mit -Root gilt <Root>/scripts/build/
#   account_label_allowlist.json); -List gibt jeden Treffer als Allowlist-Name aus.
# Exit-Code = Anzahl Fehler. Kein Docker, kein Netz.
param([string]$Root, [string]$AllowFile, [switch]$List)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
if (-not $Root) { $Root = $repo }
$Root = (Resolve-Path $Root).Path
$u8 = New-Object System.Text.UTF8Encoding($false)

# --- Ausnahmen ------------------------------------------------------------------------------------------------
# Mit -Root (Selbsttest) gilt die Liste im geprueften Baum; fehlt sie dort, gibt es keine Ausnahmen.
$isRepo = $Root -eq (Resolve-Path $repo).Path
if (-not $AllowFile -and -not $isRepo) { $AllowFile = Join-Path $Root 'scripts\build\account_label_allowlist.json' }
$allowLists = @{}
if ($AllowFile -and (Test-Path $AllowFile)) {
    $json = [System.IO.File]::ReadAllText($AllowFile, $u8) | ConvertFrom-Json
    foreach ($n in 'sql', 'workflow', 'followup') { $allowLists[$n] = @(@($json.$n) | Where-Object { $null -ne $_ }) }
} elseif ($AllowFile) {
    foreach ($n in 'sql', 'workflow', 'followup') { $allowLists[$n] = @() }
} else {
    . (Join-Path $PSScriptRoot 'lib\lint_allowlist.ps1')
    foreach ($n in 'sql', 'workflow', 'followup') { $allowLists[$n] = Read-LintAllowlist 'account_label' $n }
}
$fails = 0
$hits = New-Object System.Collections.Generic.List[object]
$riegel = New-Object System.Collections.Generic.List[object]
$canaryRel = 'tests\db\finance\test_account_label_canary.sql'
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }
foreach ($ln in $allowLists.Keys) {
    foreach ($a in $allowLists[$ln]) {
        if (-not $a.name -or [string]::IsNullOrWhiteSpace([string]$a.reason)) { Fail "Ausnahme in Liste '$ln' ohne name oder reason: $($a | ConvertTo-Json -Compress)" }
    }
}

# --- Hilfen ---------------------------------------------------------------------------------------------------
$sanitizers = @('fn_account_label', 'fn_account_name_without_emoji', 'fn_app_account_value', 'fn_name_matches', 'fn_account_emoji')
$outputFns  = @('jsonb_build_object', 'json_build_object', 'jsonb_build_array', 'json_build_array', 'format', 'string_agg',
                'array_agg', 'concat', 'concat_ws', 'to_jsonb', 'jsonb_agg', 'json_agg', 'array')
# '' = Klammer ohne Funktionsnamen (Unterabfrage, Gruppierung): der Wert fliesst nach aussen weiter
$transparent = @('coalesce', 'nullif', 'btrim', 'trim', 'lower', 'upper', 'left', 'substr', 'min', 'max', 'distinct', '')
$kwNotAlias = 'where|on|join|left|right|inner|full|cross|using|set|group|order|limit|window|union|returning|for|and|or|values|default|natural|lateral|having|except|intersect|offset|fetch|when|then|else|end|as'

# Kommentare durch Leerzeichen ersetzen (Zeilennummern bleiben); Strings bleiben stehen.
function Remove-SqlComments([string]$t) {
    $t = [regex]::Replace($t, '--[^\r\n]*', { param($m) ' ' * $m.Value.Length })
    return [regex]::Replace($t, '/\*[\s\S]*?\*/', { param($m) [regex]::Replace($m.Value, '[^\r\n]', ' ') })
}
function Get-LineNo([string]$t, [int]$i) { return ([regex]::Matches($t.Substring(0, $i), "`n")).Count + 1 }

# Kette der umschliessenden Funktionen (innen nach aussen) ab Position $i im Statement.
function Get-EnclosingFns([string]$s, [int]$i) {
    $chain = @(); $depth = 0
    for ($k = $i - 1; $k -ge 0; $k--) {
        $c = $s[$k]
        if ($c -eq ')') { $depth++ }
        elseif ($c -eq '(') {
            if ($depth -gt 0) { $depth-- }
            else {
                $pre = $s.Substring(0, $k)
                $fn = ''
                if ($pre -match '([A-Za-z_][A-Za-z0-9_\.]*)\s*$') { $fn = ($Matches[1] -replace '^.*\.', '').ToLower() }
                # Schluesselwort vor der Klammer (THEN (SELECT ...), IN (...)) ist kein Funktionsname
                if ($fn -match '^(then|else|when|select|in|and|or|not|from|where|as|exists|any|all|values|case|return|query|is|on|by|over|filter|join|lateral|using|distinct|into|end)$') { $fn = '' }
                $chain += $fn
                $chain += "@$k"
            }
        }
    }
    return , $chain
}

# Inhalt des Aufrufs, dessen "(" an Position $open steht.
function Get-CallBody([string]$s, [int]$open) {
    $depth = 0
    for ($k = $open; $k -lt $s.Length; $k++) {
        if ($s[$k] -eq '(') { $depth++ } elseif ($s[$k] -eq ')') { $depth--; if ($depth -eq 0) { return $s.Substring($open, $k - $open + 1) } }
    }
    return $s.Substring($open)
}

function Test-Sibling([string]$scope, [string]$key) {
    $base = $key -replace '_name$', ''
    $cands = @("${key}_label", "${base}_label", 'label', 'symbol')
    foreach ($c in $cands) {
        if ($scope -match "(?i)'$c'" -or $scope -match "(?i)(\bAS\s+|\.)$c\b") { return $true }
    }
    return $false
}

# Klassifiziert ein Vorkommen: 'ok' | 'assign:<var>' | 'out'
function Get-Context([string]$s, [int]$i, [int]$len) {
    $chain = Get-EnclosingFns $s $i
    $fnNames = @($chain | Where-Object { $_ -notlike '@*' })
    foreach ($f in $fnNames) { if ($sanitizers -contains $f) { return 'ok' } }
    $before = $s.Substring(0, $i); $after = $s.Substring($i + $len)
    # Zuweisung (vor dem Vergleich: ":=" ist kein "=")
    if ($before -match '(?i)\b([a-z_][a-z0-9_]*)\s*:=\s*$') { return "assign:$($Matches[1])" }
    if ($after -match '(?i)^\s*INTO\s+(STRICT\s+)?([a-z_][a-z0-9_]*)\s*(FROM|;|$|\))') { return "assign:$($Matches[2])" }
    # Vergleich (auch durch lower/btrim/coalesce hindurch)
    if ($before -match '(?i)((?<!:)=|<>|!=|\bI?LIKE|~\*?|\bIN)\s*(\(\s*)?((lower|upper|btrim|trim|coalesce)\s*\(\s*)*$') { return 'ok' }
    if ($after -match '(?i)^\s*(\)\s*|,[^()]*?\)\s*)*(=|<>|!=|\bI?LIKE\b|~|\bIS\b|\bIN\b|\bNOT\s+(I?LIKE|IN)\b)') { return 'ok' }
    # Klausel: letztes Schluesselwort auf derselben Klammer-Ebene
    # Ein abgeschlossenes CASE ... END vor der Stelle zaehlt nicht (sein THEN/ELSE gehoert zu einer anderen Spalte).
    $depth = 0; $kw = ''; $caseDepth = 0
    for ($k = $i - 1; $k -ge 0; $k--) {
        $c = $before[$k]
        if ($c -eq ')') { $depth++ } elseif ($c -eq '(') { if ($depth -eq 0) { break } ; $depth-- }
        elseif ($depth -eq 0 -and $c -match '[A-Za-z]' -and ($k -eq 0 -or $before[$k - 1] -notmatch '[A-Za-z0-9_\.]')) {
            $w = [regex]::Match($before.Substring($k), '^[A-Za-z]+').Value.ToUpper()
            if ($w -eq 'END') { $caseDepth++; continue }
            if ($caseDepth -gt 0) { if ($w -eq 'CASE') { $caseDepth-- }; continue }
            if ($w -in @('WHERE', 'ON', 'ORDER', 'GROUP', 'PARTITION', 'HAVING', 'WHEN', 'AND', 'OR', 'NOT', 'EXISTS', 'IF', 'ELSIF', 'CASE', 'DISTINCT')) {
                if ($w -eq 'DISTINCT' -and $before.Substring($k) -notmatch '^(?i)DISTINCT\s+ON') { continue }
                $kw = $w; break
            }
            if ($w -in @('SELECT', 'THEN', 'ELSE', 'RETURN', 'RETURNING', 'VALUES', 'SET', 'RAISE', 'QUERY')) { $kw = $w; break }
        }
    }
    # erste nicht-transparente Funktion
    $firstReal = ''; $firstPos = -1
    for ($q = 0; $q -lt $chain.Count; $q += 2) { if ($transparent -notcontains $chain[$q]) { $firstReal = $chain[$q]; $firstPos = [int]($chain[$q + 1].Substring(1)); break } }
    if ($kw -in @('ORDER', 'GROUP', 'PARTITION')) { return 'ok' }   # Sortier-/Gruppen-Schluessel, auch in string_agg(... ORDER BY)
    if ($kw -in @('WHERE', 'ON', 'HAVING', 'WHEN', 'AND', 'OR', 'NOT', 'EXISTS', 'IF', 'ELSIF', 'CASE', 'DISTINCT') -and $outputFns -notcontains $firstReal) { return 'ok' }
    # Regel R: jsonb_build_object('X', <quelle>) mit Geschwister im selben Objekt
    if ($firstReal -in @('jsonb_build_object', 'json_build_object') -and $firstPos -ge 0) {
        $body = Get-CallBody $s $firstPos
        # Schluessel = das Argument vor dem Wert-Argument, in dem die Quelle steht (auch in CASE/Unterabfrage)
        $argList = @(); $d = 0; $st = 1; $rel = $i - $firstPos; $argIdx = -1
        for ($k = 1; $k -lt $body.Length; $k++) {
            if ($k -eq $rel) { $argIdx = $argList.Count }
            $c = $body[$k]
            if ($c -eq '(') { $d++ } elseif ($c -eq ')') { if ($d -eq 0) { $argList += $body.Substring($st, $k - $st); break }; $d-- }
            elseif ($c -eq ',' -and $d -eq 0) { $argList += $body.Substring($st, $k - $st); $st = $k + 1 }
        }
        if ($argIdx -ge 1 -and ($argIdx % 2) -eq 1 -and $argList[$argIdx - 1] -match "^\s*'([a-z_]+)'\s*$") {
            if (Test-Sibling $body $Matches[1]) { return 'ok' }
        }
        return 'out'
    }
    if ($outputFns -contains $firstReal) { return 'out' }
    if ($before -match '\|\|\s*$' -or $after -match '^\s*\|\|') { return 'out' }
    # SELECT-Liste / RETURN: Spalte X mit Geschwister im Statement
    if ($kw -in @('SELECT', 'RETURN', 'RETURNING', 'THEN', 'ELSE', 'QUERY', '')) {
        $col = ''
        if ($after -match '(?i)^\s*(::[a-z_]+\s*)?(\)\s*)*AS\s+([a-z_][a-z0-9_]*)') { $col = $Matches[3] }
        elseif ($s.Substring($i, $len) -match '\.([a-z_]+)$') { $col = $Matches[1] }
        else { $col = $s.Substring($i, $len) }
        if ($kw -eq 'SELECT' -and $col -and (Test-Sibling $s $col)) { return 'ok' }
        if ($kw -in @('SELECT', 'RETURN', 'RETURNING', 'QUERY')) { return 'out' }
        if ($kw -in @('THEN', 'ELSE')) { return 'out' }
    }
    if ($kw -in @('VALUES', 'SET')) { return 'ok' }   # Schreiben in Tabellen ist keine Anzeige
    if ($kw -eq 'RAISE') { return 'out' }
    return 'ok'
}

function Get-Statements([string]$t) {
    # Statements an ';' ausserhalb von Strings, Dollar-Quotes werden wie normaler Text behandelt (fn-Bodies -> Statements).
    $res = @(); $start = 0; $inStr = $false
    for ($k = 0; $k -lt $t.Length; $k++) {
        $c = $t[$k]
        if ($c -eq "'") { $inStr = -not $inStr; continue }
        if (-not $inStr -and $c -eq ';') { $res += , @($start, $t.Substring($start, $k - $start + 1)); $start = $k + 1 }
    }
    if ($start -lt $t.Length) { $res += , @($start, $t.Substring($start)) }
    return , $res
}

function Get-Chunks([string]$t) {
    $ms = [regex]::Matches($t, '(?im)^\s*CREATE\s+(OR\s+REPLACE\s+)?(FUNCTION|VIEW|MATERIALIZED\s+VIEW)\s+([a-z_\.]+)')
    if ($ms.Count -eq 0) { return , @(, @(0, $t, '')) }
    $res = @()
    for ($q = 0; $q -lt $ms.Count; $q++) {
        $st = $ms[$q].Index; $en = if ($q + 1 -lt $ms.Count) { $ms[$q + 1].Index } else { $t.Length }
        # Funktion endet mit ihrem Dollar-Quote (danach folgende DO-Bloecke/ALTER gehoeren nicht zu ihr)
        if ($ms[$q].Groups[2].Value -match '(?i)^FUNCTION$') {
            $dq = [regex]::Match($t.Substring($st, $en - $st), '(?is)\bAS\s+(\$[A-Za-z_]*\$)')
            if ($dq.Success) {
                $close = $t.IndexOf($dq.Groups[1].Value, $st + $dq.Index + $dq.Length)
                if ($close -gt 0 -and $close -lt $en) { $en = $close + $dq.Groups[1].Value.Length }
            }
        }
        $res += , @($st, $t.Substring($st, $en - $st), $ms[$q].Groups[3].Value)
    }
    return , $res
}

function Find-SqlHits([string]$rel, [string]$raw, [switch]$NoColumnSources) {
    $text = Remove-SqlComments $raw
    foreach ($ch in (Get-Chunks $text)) {
        $chOff = $ch[0]; $chText = $ch[1]; $chName = $ch[2]
        if ($chText -notmatch '(?i)finance\.accounts|account_name|depot_name|settlement_name') { continue }
        $rowVars = @{}
        foreach ($m in [regex]::Matches($chText, '(?i)\b([a-z_][a-z0-9_]*)\s+finance\.accounts%ROWTYPE')) { $rowVars[$m.Groups[1].Value.ToLower()] = 1 }
        foreach ($m in [regex]::Matches($chText, '(?i)SELECT\s+(?:[a-z_]+\.)?\*\s+INTO\s+(?:STRICT\s+)?([a-z_][a-z0-9_]*)\s+FROM\s+finance\.accounts\b')) { $rowVars[$m.Groups[1].Value.ToLower()] = 1 }
        # Eine Stufe Datenfluss, in Statement-Reihenfolge: eine Zuweisung aus einer Quelle macht die Variable zur Quelle,
        # jede andere Zuweisung an dieselbe Variable hebt das wieder auf (Hilfsvariablen wie v_ref werden mehrfach benutzt).
        $taint = @{}; $dynRow = @{}; $multi = $false
        foreach ($stp in (Get-Statements $chText)) {
            $sOff = $stp[0]; $s = $stp[1]
            $aliases = @{}
            foreach ($m in [regex]::Matches($s, "(?i)\bfinance\.accounts\b(?!%)(?:\s+(?:AS\s+)?(?!(?:$kwNotAlias)\b)([a-z_][a-z0-9_]*))?")) {
                if ($m.Groups[1].Success) { $aliases[$m.Groups[1].Value.ToLower()] = 1 } else { $aliases['__bare__'] = 1 }
            }
            $pats = @()
            foreach ($a in $aliases.Keys) { if ($a -ne '__bare__') { $pats += "\b$a\.name\b" } }
            foreach ($v in @($rowVars.Keys) + @($dynRow.Keys)) { $pats += "\b$v\.name\b" }
            if ($aliases.ContainsKey('__bare__') -and $aliases.Count -eq 1) { $pats += '(?<![\.\w''])\bname\b(?!\s*(=>|:=|\())' }
            # In Workflow-Defs stehen neben SQL auch JS-Ausdruecke (json.account_name = Tool-Eingabe): dort nur Alias-Quellen.
            if (-not $NoColumnSources) { $pats += '\b[a-z_]+\.(account_name|depot_name|settlement_name|[a-z]+_account_name)\b' }
            foreach ($v in $taint.Keys) { $pats += "(?<![\.\w''])\b$v\b(?!\s*:=)" }
            if ($pats.Count -eq 0) { continue }   # leeres Muster traefe jede Stelle
            $re = '(?i)(' + ($pats -join '|') + ')'
            # SELECT <liste> INTO <vars> FROM: ein nacktes Listen-Element ist eine Zuweisung an seine Variable
            $selInto = [regex]::Match($s, '(?is)^(\s*SELECT\s+)(.*?)\s+INTO\s+(?:STRICT\s+)?([a-z_][a-z0-9_]*(?:\s*,\s*[a-z_][a-z0-9_]*)*)\s+FROM\b')
            $items = @(); $vars = @()
            if ($selInto.Success) {
                $listStart = $selInto.Groups[2].Index; $list = $selInto.Groups[2].Value
                $vars = @($selInto.Groups[3].Value -split '\s*,\s*' | ForEach-Object { $_.ToLower() })
                $d = 0; $st = 0
                for ($k = 0; $k -le $list.Length; $k++) {
                    if ($k -eq $list.Length -or ($list[$k] -eq ',' -and $d -eq 0)) { $items += , @(($listStart + $st), $list.Substring($st, $k - $st)); $st = $k + 1; continue }
                    if ($list[$k] -eq '(') { $d++ } elseif ($list[$k] -eq ')') { $d-- }
                }
            }
            $assigned = @{}; $newTaint = @{}; $newRow = @{}
            foreach ($m in [regex]::Matches($s, '(?i)\b([a-z_][a-z0-9_]*)\s*:=')) { $assigned[$m.Groups[1].Value.ToLower()] = 1 }
            foreach ($v in $vars) { $assigned[$v] = 1 }
            foreach ($m in [regex]::Matches($s, $re)) {
                $ctx = ''
                for ($q = 0; $q -lt $items.Count; $q++) {
                    $iStart = $items[$q][0]; $iText = $items[$q][1]
                    if ($m.Index -ge $iStart -and $m.Index -lt $iStart + $iText.Length) {
                        $bare = $iText.Trim() -replace '(?i)^(coalesce|nullif|btrim|trim|min|max)\s*\((.*)\)$', '$2'
                        if ($bare.Trim() -ieq $m.Value -or $bare -imatch ('^\s*' + [regex]::Escape($m.Value) + '\s*(,|$)')) {
                            if ($vars.Count -eq $items.Count) { $ctx = "assign:$($vars[$q])" }
                            elseif ($vars.Count -eq 1) { $ctx = "row:$($vars[0])" }
                        }
                    }
                }
                if (-not $ctx) { $ctx = Get-Context $s $m.Index $m.Length }
                if ($ctx -like 'assign:*') {
                    # Name ueber eine zweite Variable weitergereicht: die Stufe reicht nicht sicher -> Laufzeit-Riegel unten
                    if ($taint.ContainsKey($m.Value.ToLower())) { $multi = $true }
                    $newTaint[$ctx.Substring(7).ToLower()] = 1; continue
                }
                if ($ctx -like 'row:*') { $newRow[$ctx.Substring(4).ToLower()] = 1; continue }
                if ($ctx -eq 'out') {
                    $abs = $chOff + $sOff + $m.Index
                    $expr = ($m.Value -replace '\s+', ' ')
                    $script:hits.Add([pscustomobject]@{ Kind = 'sql'; File = $rel; Line = (Get-LineNo $text $abs); Name = "$rel|$chName|$expr" })
                }
            }
            foreach ($v in $assigned.Keys) { if (-not $newTaint.ContainsKey($v)) { $taint.Remove($v) } ; if (-not $newRow.ContainsKey($v)) { $dynRow.Remove($v) } }
            foreach ($v in $newTaint.Keys) { $taint[$v] = 1 }
            foreach ($v in $newRow.Keys) { $dynRow[$v] = 1 }
        }
        # Riegel fuer die Faelle, die das Muster nicht sicher sieht: fn liest Konten und nutzt dynamisches SQL oder reicht
        # einen Namen ueber mehr als eine Variable -> sie muss im Kanarien-Test aufgerufen werden (Laufzeit-Pruefung).
        $dyn = $chText -match '(?i)\bEXECUTE\s+(?!FUNCTION\b|PROCEDURE\b|ON\b)'
        if ($chName -match '\.' -and $chText -match '(?i)\bfinance\.accounts\b' -and ($dyn -or $multi)) {
            $why = @(); if ($dyn) { $why += 'EXECUTE' }; if ($multi) { $why += 'Name ueber mehrere Variablen' }
            $script:riegel.Add([pscustomobject]@{ File = $rel; Fn = $chName; Why = ($why -join ', ') })
        }
    }
}

$acctNameField = '(?i)\.(?:[a-z_]*account_name|depot_name|settlement_name|settlement_account|rate_pot_name)\b'
$acctLabelKeys = '(?i)^(finance\.label\.(account|from|to|depot|settlement_account|debit_account|debit_account_instalment|reserve_pot|credited_to|proceeds_account|disbursement_account|target_account|source_account))$'
function Find-WorkflowHits([string]$rel, [string]$raw) {
    $lines = $raw -split "`n"
    for ($n = 0; $n -lt $lines.Count; $n++) {
        $l = $lines[$n]
        if ($l -match '^\s*#') { continue }
        # Karten-Zeile, Text-Parameter oder Eintrag einer Parameter-Tabelle ueber mehrere Zeilen (account = "...")
        if ($l -notmatch '(New-HitlLine|New-HitlNote|-Params\s|-TitleParams|Get-UiTextExpr|&\s*\$[a-z]+\s+"|^\s*(account|accounts|from|to|depot|pot|name|value)\s*=\s*")') { continue }
        # Einfach gequotete Werte sind SQL-Parameter der Pg-Knoten ('$(''Start'')...'), keine Anzeige
        $v = [regex]::Replace($l, "'[^']*'", "''")
        $v = [regex]::Replace($v, '-If\s+"[^"]*"', '')
        # Vorhanden-Pruefung im Ausdruck (S.x_name ? <label> : null) zeigt den Namen nicht
        $v = [regex]::Replace($v, '!*[\$A-Za-z_\.]+(_name|settlement_account)\s*\?', '?')
        $v = [regex]::Replace($v, '-If\s+\$[a-z]+', '')
        if ($v -match $acctNameField) {
            $script:hits.Add([pscustomobject]@{ Kind = 'workflow'; File = $rel; Line = $n + 1; Name = "$rel|$($Matches[0].TrimStart('.'))|$($l.Trim())" })
            continue
        }
        if ($l -match "New-HitlLine\s+'([a-z_\.]+)'\s+(""[^""]*""|\`$[a-z]+)") {
            $key = $Matches[1]; $val = $Matches[2]
            if ($key -match $acctLabelKeys -and $val -notmatch '(?i)label' -and $l -notmatch '-Kind\s+tpl') {
                $script:hits.Add([pscustomobject]@{ Kind = 'workflow'; File = $rel; Line = $n + 1; Name = "$rel|$key|$($l.Trim())" })
            }
        }
    }
}

. (Join-Path $PSScriptRoot 'lib\config_reads.ps1')   # Get-KernSources, Get-TsLiterals, Get-TsMask, Find-Close
# Karten-Zeilen im Dienst kern. "x.y_label || s.y": erst das Label, der Name nur als Rueckfall fuer ein noch nicht angelegtes Konto.
# $lineFns: Namen der Funktionen, die Karten-Zeilen bauen.
function Find-KernCardHits([string]$rel, [string]$code, [string[]]$lineFns) {
    $mask = Get-TsMask $code
    $calls = (@('text', 'tpl') + $lineFns | Select-Object -Unique) -join '|'
    foreach ($m in [regex]::Matches($code, "(?<!\w|(?<!\.\.)\.)(?:$calls)\((?=[^)])|(?<!\w|(?<!\.\.)\.)\w+\((?=\s*'[a-z]+\.(?:label|note|tpl|value|hitl)\.)|\{(?=\s*label:)|\b(?:title_)?params:\s*\{")) {
        $open = $m.Index + $m.Length - 1
        if ($mask[$open] -ne $code[$open] -or $mask.Substring(0, $m.Index) -match '\bfunction\s+$') { continue }
        $body = $code.Substring($open, (Find-Close $mask $open $(if ($code[$open] -eq '(') { '()' } else { '{}' })) - $open)
        $v = [regex]::Replace($body, "'[^']*'", "''")
        $v = [regex]::Replace($v, '(?<=[{,]\s*)\w+\s*:', '')
        $v = [regex]::Replace($v, '!*[\w.]+(_name|settlement_account)\s*(\?(?![.?])|&&)', '')
        $v = [regex]::Replace($v, '[\w.]+_label\s*\|\|\s*[\w.]+', 'label')
        $key = [regex]::Match($body, "^(?:\(|\{\s*label:)\s*'([a-z_.]+)'").Groups[1].Value
        $hit = if ($v -match ($acctNameField -replace '\\\.', '(?<!\w)')) { $Matches[0] }
               elseif ($key -match $acctLabelKeys -and $v -match ',\s*(?:(?:p|i|entry|chosen)\.(?!\w*label)\w+|[\w.]+\.name)\s*(?:[,?|]|$)') { $key }
        if ($hit) { $script:hits.Add([pscustomobject]@{ Kind = 'workflow'; File = $rel; Line = (Get-LineNo $code $m.Index); Name = "$rel|$hit|$($m.Value)$(($body -replace '\s+', ' ').Substring(1))" }) }
    }
}

# --- Lauf -----------------------------------------------------------------------------------------------------
$sqlFiles = @(Get-ChildItem (Join-Path $Root 'packages') -Recurse -File -Include '*.sql' -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '[\\/]db[\\/]' })
$psFiles = @(Get-ChildItem (Join-Path $Root 'packages') -Recurse -File -Include '*.ps1' -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '[\\/]build[\\/]' })
foreach ($f in $sqlFiles) {
    $rel = $f.FullName.Substring($Root.Length + 1) -replace '\\', '/'
    Find-SqlHits $rel ([System.IO.File]::ReadAllText($f.FullName, $u8))
}
foreach ($f in $psFiles) {
    $rel = $f.FullName.Substring($Root.Length + 1) -replace '\\', '/'
    $raw = [System.IO.File]::ReadAllText($f.FullName, $u8)
    if ($raw -match '(?i)finance\.accounts|account_name|depot_name|settlement_name') { Find-SqlHits $rel $raw -NoColumnSources }
    if ($rel -match '/build/workflows/') { Find-WorkflowHits $rel $raw }
}

$tsFiles = @(Get-ChildItem (Join-Path $Root 'packages') -Directory -ErrorAction SilentlyContinue | ForEach-Object { Get-KernSources $_.FullName })
$lineFns = @($tsFiles | ForEach-Object { [regex]::Matches($_.Text, '\b(?:const|function)\s+(\w+)\s*(?:=\s*)?(?:<[^>]*>)?\((?:[^()]|\([^()]*\))*\)\s*:\s*[^=;]*?\bCardLine\b') } |
    ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -ne 'lines' } | Select-Object -Unique)
if ($isRepo -and (-not $sqlFiles.Count -or -not $tsFiles.Count)) { Fail "Scope-Selbst-Assert: $($sqlFiles.Count) SQL-Dateien, $($tsFiles.Count) Dienst-Quellen -- Scan tot (Pfad?)" }
foreach ($f in $tsFiles) {
    # Je Text eine Anweisung: alles ausserhalb wird leer, die Zeilen bleiben.
    $sb = New-Object System.Text.StringBuilder
    $at = 0
    foreach ($l in @(Get-TsLiterals $f.Text | Where-Object { $_.Text -match '(?i)finance\.accounts' })) {
        [void]$sb.Append([regex]::Replace($f.Text.Substring($at, $l.Start - $at), '[^\n]', ' ')).Append(' ').Append($f.Text.Substring($l.Start + 1, $l.End - $l.Start - 2)).Append(';')
        $at = $l.End
    }
    if ($at) { Find-SqlHits $f.Rel $sb.ToString() -NoColumnSources }
    Find-KernCardHits $f.Rel $f.Text $lineFns
}

$used = @{}
$pending = 0
foreach ($h in $hits) {
    if ($List) { Write-Host "$($h.File):$($h.Line)  $($h.Name)" ; continue }
    $listName = if ($h.Kind -eq 'sql') { 'sql' } else { 'workflow' }
    $hitAllow = @($allowLists[$listName] | Where-Object { $_.name -eq $h.Name })
    if ($hitAllow.Count) { $used["$listName|$($h.Name)"] = 1; continue }
    $hitApp = @($allowLists['followup'] | Where-Object { $_.name -eq $h.Name })
    if ($hitApp.Count) { $used["followup|$($h.Name)"] = 1; $pending++; continue }
    Fail "$($h.File):$($h.Line) -- Konto ohne Zeichen: $($h.Name.Split('|')[2]). Anzeige über finance.fn_account_label (bzw. *_label-Feld), Name nur als Maschinen-Feld neben X_label/label/symbol."
}
$canaryPath = Join-Path $Root $canaryRel
$canaryText = if (Test-Path $canaryPath) { [System.IO.File]::ReadAllText($canaryPath, $u8) } else { '' }
foreach ($r in $riegel) {
    if ($List) { Write-Host "RIEGEL $($r.File)  $($r.Fn) ($($r.Why))"; continue }
    if ($canaryText -notmatch ([regex]::Escape($r.Fn) + '\s*\(')) {
        Fail "$($r.File) -- $($r.Fn) liest Konten mit $($r.Why): das Muster sieht den Weg nicht sicher, darum muss der Kanarien-Test sie aufrufen (tests/db/finance/test_account_label_canary.sql, Teil (2))."
    }
}
if ($List) { exit 0 }
foreach ($ln in $allowLists.Keys) {
    foreach ($a in $allowLists[$ln]) {
        if (-not $used.ContainsKey("$ln|$($a.name)")) { Fail "Ausnahme ohne Treffer in Liste '$ln' (entfernen): $($a.name)" }
    }
}
if ($pending) { Write-Host "account_label_lint: $pending Stelle(n) mit Folgeplan offen (Liste followup)." -ForegroundColor Yellow }
if ($fails -eq 0) { Write-Host "account_label_lint: OK ($($sqlFiles.Count + $psFiles.Count + $tsFiles.Count) Dateien geprüft)" }
exit ([Math]::Min($fails, 255))
