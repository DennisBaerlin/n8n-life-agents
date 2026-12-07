#Requires -Version 7.6
# threshold_literal_lint.ps1 -- keine neue feste Schwelle in der Datenbank-Logik (hartes Gate, Ratchet).
# Eine Schwelle, die eine Entscheidung traegt (Tage, Monate, Prozent, Betraege), liest die fn aus core.config (Standard im
# Manifest, .claude/rules/sql.md *Integritaets-Konventionen*); feste Zahlen nur fuer Gesetz, Tatsache oder Technik, begruendet
# in scripts/build/threshold_literal_allowlist.json.
# Scan: packages/*/db/migrations/R__*.sql und packages/*/db/*_init.sql (V__ sind eingefroren). Ohne Kommentare, Text-Literale
# (RAISE-/format-Texte) und CHECK-Klauseln (die sind selbst Gesetz). Dollar-Quotes ($$, $q$ ...) gelten als Code (Rumpf bzw.
# dynamisches SQL); ein '-Text, der bis zum Ende seines Dollar-Blocks oder der Datei offen bleibt, ist rot (sonst verschwaende
# der Rest der Datei still aus dem Scan). Treffer:
#   cmp <n>            Zahl direkt an <, <=, >, >= (rechts oder links) oder in BETWEEN <a> AND <b>;
#   interval <n> <e>.. interval '<n> <e> [<n> <e>]', interval '<n>' <e>, '<...>'::interval, <n> * interval '1 <e>' (beide
#                      Seiten), make_interval benannt oder positionell. Einheiten normiert (mons -> months, d -> days, ...).
# Bewusst nicht: = <n>, <> <n>, IN (...) (Codes und Zustaende, zu viel Rauschen), Zahl in Rechnung rechts vom Vergleich
# (b < y * 30), 0/1/-1 (auch 1.0), JSON-Index (-> n, ->> n, #> ...), benannte Argumente (=> n) ausser make_interval, LIMIT.
# Allowlist {file, literal, count, reason}, je (file, literal) genau ein Eintrag. reason beginnt mit
#   law:<warum>  Gesetz oder Regel, die ein CHECK traegt;  fact:<warum>  aeussere Tatsache (Kalender, Norm);
#   tech:<warum> technische Grenze (API-Limit, Rundung);   example:<warum> Beispiel/Testwert;
#   debt:<warum> Entscheidungs-Zahl, die eine Einstellung werden soll (Liste schrumpft).
# Rot: Fund ohne Eintrag, count weicht ab, Eintrag ohne Fund, reason ohne bekanntes Praefix, doppelter Eintrag, offener Text.
# Nachtrag fuer neue Dateien (Merge paralleler Sessions): -Baseline druckt die fehlenden Eintraege als JSON-Zeilen mit reason
# 'TODO' und daneben die uebrigen Fehler (Anzahl, ORPHAN); Gruende einsetzen, Zeilen in "allow" einfuegen (Sortierung egal).
# Aufruf: .\scripts\threshold_literal_lint.ps1 [-Baseline] [-Verbose] [-Root <Baum>]   (-Root nur fuer den Test)
# Test: scripts/dev/threshold_literal_lint_test.ps1. Exit-Code = Anzahl Fehler (auch mit -Baseline, fehlende Eintraege zaehlen
# dort nicht). Kein Docker, kein Netz.
param([string]$Root, [switch]$Baseline, [switch]$Verbose)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path.TrimEnd('\', '/')
$u8 = New-Object System.Text.UTF8Encoding($false)
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }
function Get-Rel([string]$Full) { return $Full.Substring($Root.Length + 1).Replace('\', '/') }
$reasonRx = '^(law|fact|tech|example|debt):\s*\S'
function Test-Trivial([string]$v) { $d = [decimal]::Parse($v, $inv); return ($d -eq 0 -or $d -eq 1 -or $d -eq -1) }

# Ein Durchlauf ueber den SQL-Text -> @{code; mask; error}: code = Kommentare als Leerzeichen (Zeilenumbrueche bleiben),
# mask = code mit '_' statt Text-Inhalt. Beide gleich lang wie die Eingabe, Positionen passen aufeinander.
function Split-Sql([string]$s) {
    $code = $s.ToCharArray(); $mask = $s.ToCharArray()
    $n = $s.Length; $i = 0; $tags = New-Object System.Collections.Generic.List[string]
    $inStr = $false; $eStr = $false; $err = $null
    $tagRx = [regex]'\G\$([A-Za-z_][A-Za-z_0-9]*)?\$'
    while ($i -lt $n) {
        $c = $s[$i]
        if ($inStr) {
            $t = if ($c -eq '$' -and $tags.Count -gt 0) { $tagRx.Match($s, $i) } else { $null }
            if ($t -and $t.Success -and $t.Value -eq $tags[$tags.Count - 1]) {
                if (-not $err) { $err = "offener '-Text bis zum Ende des Blocks $($t.Value) (Zeile $(($s.Substring(0, $i) -split "`n").Count))" }
                $inStr = $false; continue
            }
            if ($eStr -and $c -eq '\') { $mask[$i] = '_'; if ($i + 1 -lt $n) { $mask[$i + 1] = '_' }; $i += 2; continue }
            if ($c -eq "'") {
                if ($i + 1 -lt $n -and $s[$i + 1] -eq "'") { $mask[$i] = '_'; $mask[$i + 1] = '_'; $i += 2; continue }
                $inStr = $false; $i++; continue
            }
            if ($c -ne "`n") { $mask[$i] = '_' }; $i++; continue
        }
        if ($c -eq '-' -and $i + 1 -lt $n -and $s[$i + 1] -eq '-') {
            while ($i -lt $n -and $s[$i] -ne "`n") { $code[$i] = ' '; $mask[$i] = ' '; $i++ }; continue
        }
        if ($c -eq '/' -and $i + 1 -lt $n -and $s[$i + 1] -eq '*') {
            $e = $s.IndexOf('*/', $i + 2, [System.StringComparison]::Ordinal); if ($e -lt 0) { $e = $n - 2 }
            for ($k = $i; $k -lt $e + 2 -and $k -lt $n; $k++) { if ($s[$k] -ne "`n") { $code[$k] = ' '; $mask[$k] = ' ' } }
            $i = $e + 2; continue
        }
        if ($c -eq '$' -and ($i -eq 0 -or $s[$i - 1] -notmatch '\w')) {
            $t = $tagRx.Match($s, $i)
            if ($t.Success) {
                if ($tags.Count -gt 0 -and $tags[$tags.Count - 1] -eq $t.Value) { $tags.RemoveAt($tags.Count - 1) } else { $tags.Add($t.Value) }
                $i += $t.Length; continue
            }
        }
        if ($c -eq "'") {
            $inStr = $true; $eStr = ($i -gt 0 -and $s[$i - 1] -match '[eE]' -and ($i -lt 2 -or $s[$i - 2] -notmatch '\w'))
            $i++; continue
        }
        $i++
    }
    if ($inStr -and -not $err) { $err = "offener '-Text bis zum Dateiende" }
    return @{ code = [string]::new($code); mask = [string]::new($mask); error = $err }
}
# CHECK (...) im maskierten Text mit '_' ueberschreiben (Klammer-Ebene zaehlen).
function Remove-CheckClause([string]$m) {
    $a = $m.ToCharArray()
    foreach ($hit in [regex]::Matches($m, '(?i)\bCHECK\s*\(')) {
        $d = 0
        for ($i = $hit.Index + $hit.Length - 1; $i -lt $a.Length; $i++) {
            if ($a[$i] -eq '(') { $d++ } elseif ($a[$i] -eq ')') { $d--; if ($d -eq 0) { $a[$i] = '_'; break } }
            if ($a[$i] -ne "`n") { $a[$i] = '_' }
        }
    }
    return [string]::new($a)
}
$unitMap = @{}
foreach ($p in @(
        @('years', 'y', 'yr', 'yrs', 'year', 'years'), @('months', 'mon', 'mons', 'month', 'months'), @('weeks', 'w', 'week', 'weeks'),
        @('days', 'd', 'day', 'days'), @('hours', 'h', 'hr', 'hrs', 'hour', 'hours'), @('minutes', 'm', 'min', 'mins', 'minute', 'minutes'),
        @('seconds', 's', 'sec', 'secs', 'second', 'seconds'), @('milliseconds', 'ms', 'msec', 'msecs', 'millisecond', 'milliseconds'))) {
    foreach ($a in $p[1..($p.Count - 1)]) { $unitMap[$a] = $p[0] }
}
# Inhalt eines Intervall-Literals -> 'interval <n> <e> ...' oder $null (nur triviale Zahlen / keine Einheit).
function Get-IntervalLiteral([string]$Body, [string]$TrailUnit) {
    $pairs = @(); $any = $false
    foreach ($m in [regex]::Matches($Body.ToLowerInvariant(), '(-?\d+(?:\.\d+)?)\s*([a-z]*)')) {
        $u = $m.Groups[2].Value; if (-not $u -and $TrailUnit) { $u = $TrailUnit.ToLowerInvariant() }
        if (-not $unitMap.ContainsKey($u)) { continue }
        $pairs += "$($m.Groups[1].Value) $($unitMap[$u])"
        if (-not (Test-Trivial $m.Groups[1].Value)) { $any = $true }
    }
    if (-not $any) { return $null }
    return 'interval ' + ($pairs -join ' ')
}

$num = '-?\d+(?:\.\d+)?'
$cmpRight = [regex]"(?<![-=#<>!])(<=|>=|<|>)\s*\(?\s*($num)(?![\w.])"
$cmpLeft = [regex]"(?<![\w.$])($num)\s*(<=|>=|<|>)(?![>=@])"
$between = [regex]"(?i)\bBETWEEN\s+($num)\s+AND\s+($num)(?![\w.])"
$ivLit = [regex]"(?i)\binterval\s*'([^']*)'(?:\s*(years?|months?|days?|hours?|minutes?|seconds?)\b)?"
$ivCast = [regex]"(?i)'([^']*)'\s*::\s*interval\b"
$ivMulL = [regex]"(?i)(?<![\w.])($num)\s*\*\s*interval\s*'\s*1\s*([a-z]+)\s*'"
$ivMulR = [regex]"(?i)\binterval\s*'\s*1\s*([a-z]+)\s*'\s*\*\s*($num)(?![\w.])"
$makeNames = @('years', 'months', 'weeks', 'days', 'hours', 'minutes', 'seconds')

function Get-Findings([string]$Text) {
    $sp = Split-Sql $Text
    $script:scanError = $sp.error
    $code = $sp.code
    $mask = Remove-CheckClause $sp.mask
    $out = New-Object System.Collections.Generic.List[string]
    # Intervalle stehen in Text-Literalen: im Code suchen, aber nicht in einer CHECK-Klausel (dort ist die Maske ganz '_').
    $inCheck = { param($m) $mask.Substring($m.Index, [Math]::Min(8, $m.Length)) -match '^_+$' }
    foreach ($m in $ivLit.Matches($code)) {
        if (& $inCheck $m) { continue }
        $l = Get-IntervalLiteral $m.Groups[1].Value $m.Groups[2].Value; if ($l) { $out.Add($l) }
    }
    foreach ($m in $ivCast.Matches($code)) {
        if (& $inCheck $m) { continue }
        $l = Get-IntervalLiteral $m.Groups[1].Value ''; if ($l) { $out.Add($l) }
    }
    foreach ($m in $ivMulL.Matches($code)) {
        if (& $inCheck $m) { continue }
        $l = Get-IntervalLiteral "$($m.Groups[1].Value) $($m.Groups[2].Value)" ''; if ($l) { $out.Add($l) }
    }
    foreach ($m in $ivMulR.Matches($code)) {
        if (& $inCheck $m) { continue }
        $l = Get-IntervalLiteral "$($m.Groups[2].Value) $($m.Groups[1].Value)" ''; if ($l) { $out.Add($l) }
    }
    foreach ($m in [regex]::Matches($mask, '(?i)\bmake_interval\s*\(')) {
        $d = 0; $open = $m.Index + $m.Length - 1; $end = $mask.Length
        for ($i = $open; $i -lt $mask.Length; $i++) { if ($mask[$i] -eq '(') { $d++ } elseif ($mask[$i] -eq ')') { $d--; if ($d -eq 0) { $end = $i; break } } }
        $margs = @(); $d = 0; $from = $open + 1
        for ($i = $open + 1; $i -lt $end; $i++) {
            if ($mask[$i] -eq '(') { $d++ } elseif ($mask[$i] -eq ')') { $d-- } elseif ($mask[$i] -eq ',' -and $d -eq 0) { $margs += $mask.Substring($from, $i - $from); $from = $i + 1 }
        }
        $margs += $mask.Substring($from, $end - $from)
        for ($k = 0; $k -lt $margs.Count; $k++) {
            $a = $margs[$k].Trim()
            $nm = [regex]::Match($a, "(?i)^(years|months|weeks|days|hours|mins|secs)\s*=>\s*($num)$")
            if ($nm.Success) { $l = Get-IntervalLiteral "$($nm.Groups[2].Value) $($nm.Groups[1].Value)" '' }
            elseif ($a -match "^$num$" -and $k -lt $makeNames.Count) { $l = Get-IntervalLiteral "$a $($makeNames[$k])" '' }
            else { $l = $null }
            if ($l) { $out.Add($l) }
        }
    }
    $btwSpans = @()
    foreach ($m in $between.Matches($mask)) {
        $btwSpans += , @($m.Index, $m.Index + $m.Length)
        foreach ($g in 1, 2) { $v = $m.Groups[$g].Value; if (-not (Test-Trivial $v)) { $out.Add("cmp $v") } }
    }
    foreach ($m in $cmpRight.Matches($mask)) { $v = $m.Groups[2].Value; if (-not (Test-Trivial $v)) { $out.Add("cmp $v") } }
    foreach ($m in $cmpLeft.Matches($mask)) {
        $inBtw = $false; foreach ($s in $btwSpans) { if ($m.Index -ge $s[0] -and $m.Index -lt $s[1]) { $inBtw = $true } }
        if ($inBtw) { continue }
        $v = $m.Groups[1].Value; if (-not (Test-Trivial $v)) { $out.Add("cmp $v") }
    }
    return , $out.ToArray()
}


# --- Selbst-Asserts (Erkennung defekt -> Fehler, sonst waere der Lint still gruen) -----------------------------------
$asserts = @(
    @{ sql = 'SELECT a > 45'; want = 'cmp 45' }
    @{ sql = "SELECT now() - interval '14 days'"; want = 'interval 14 days' }
    @{ sql = "SELECT x->>2, f(p => 30), '> 9'"; want = '' }
    @{ sql = "SELECT now() - interval '4 hours 30 minutes'"; want = 'interval 4 hours 30 minutes' }
    @{ sql = "SELECT `$q`$ it's `$q`$, h > 45"; want = 'cmp 45' }
)
foreach ($s in $asserts) {
    $got = (Get-Findings $s.sql) -join ','
    if ($got -ne $s.want) { Fail "Selbst-Assert: '$($s.sql)' -> erwartet '$($s.want)', gefunden '$got' -- Erkennung defekt" }
}

# --- Scan ------------------------------------------------------------------------------------------------------------
$found = @{}   # "file|literal" -> count
$files = @()
$pkgRoot = Join-Path $Root 'packages'
if (Test-Path $pkgRoot) {
    foreach ($pkg in Get-ChildItem $pkgRoot -Directory) {
        $db = Join-Path $pkg.FullName 'db'
        if (-not (Test-Path $db)) { continue }
        $files += @(Get-ChildItem $db -File -Filter '*_init.sql')
        $mig = Join-Path $db 'migrations'
        if (Test-Path $mig) { $files += @(Get-ChildItem $mig -File -Filter 'R__*.sql') }
    }
}
foreach ($f in $files) {
    $rel = Get-Rel $f.FullName
    foreach ($lit in (Get-Findings ([System.IO.File]::ReadAllText($f.FullName, $u8)))) {
        $k = "$rel|$lit"; if ($found.ContainsKey($k)) { $found[$k]++ } else { $found[$k] = 1 }
    }
    if ($script:scanError) { Fail "${rel}: $($script:scanError) -- Hochkomma pruefen (in Prosa '' schreiben oder Dollar-Quote meiden)" }
}
if ($Verbose) { foreach ($k in ($found.Keys | Sort-Object)) { Write-Host "  $k x$($found[$k])" } }

# --- Allowlist -------------------------------------------------------------------------------------------------------
$allow = @{}
$alPath = Join-Path $Root 'scripts\build\threshold_literal_allowlist.json'
if (Test-Path $alPath) {
    $al = [System.IO.File]::ReadAllText($alPath, $u8) | ConvertFrom-Json
    foreach ($e in @($al.allow)) {
        if ($null -eq $e) { continue }
        $k = "$($e.file)|$($e.literal)"
        if ([string]$e.reason -notmatch $reasonRx) { Fail "allowlist: '$k' braucht reason law:|fact:|tech:|example:|debt:<warum>, ist '$($e.reason)'" }
        if ($allow.ContainsKey($k)) { Fail "allowlist: doppelter Eintrag '$k'"; continue }
        $allow[$k] = [int]$e.count
    }
}

if ($Baseline) {
    foreach ($k in ($found.Keys | Sort-Object)) {
        if ($allow.ContainsKey($k)) { continue }
        $p = $k.Split('|')
        Write-Host ('    { "file": "' + $p[0] + '", "literal": "' + $p[1] + '", "count": ' + $found[$k] + ', "reason": "TODO" },')
    }
}

foreach ($k in ($found.Keys | Sort-Object)) {
    if (-not $allow.ContainsKey($k)) { if (-not $Baseline) { Fail "neue feste Schwelle '$($k.Split('|')[1])' in $($k.Split('|')[0]) ($($found[$k])x) -- als Einstellung lesen (core.fn_config_require, Standard im Manifest) oder begruendet in scripts/build/threshold_literal_allowlist.json" } }
    elseif ($allow[$k] -ne $found[$k]) { Fail "'$k': $($found[$k])x gefunden, allowlist sagt $($allow[$k]) -- count anpassen" }
}
foreach ($k in ($allow.Keys | Sort-Object)) { if (-not $found.ContainsKey($k)) { Fail "allowlist-ORPHAN '$k' -- nicht (mehr) vorhanden, Eintrag entfernen" } }
if ($fails -eq 0) { Write-Host "threshold_literal_lint: OK ($($files.Count) SQL-Dateien, $($found.Count) Stellen, alle begruendet)" -ForegroundColor Green }
exit ([Math]::Min($fails, 255))
