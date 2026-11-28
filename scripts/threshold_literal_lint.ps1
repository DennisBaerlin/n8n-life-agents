#Requires -Version 5.1
# threshold_literal_lint.ps1 -- keine neue feste Schwelle in der Datenbank-Logik (hartes Gate, Ratchet).
# Eine Schwelle, die eine Entscheidung traegt (Tage, Monate, Prozent, Betraege), liest die fn aus core.config (Standard im
# Manifest, .claude/rules/sql.md *Integritaets-Konventionen*); feste Zahlen nur fuer Gesetz, Tatsache oder Technik, begruendet
# in scripts/build/threshold_literal_allowlist.json.
# Scan: packages/*/db/migrations/R__*.sql und packages/*/db/*_init.sql (V__ sind eingefroren). Ohne Kommentare, Text-Literale
# (RAISE-/format-Texte) und CHECK-Klauseln (die sind selbst Gesetz). Treffer:
#   cmp <n>            Zahl in einem Vergleich (<, <=, >, >=, auch links davon) oder in BETWEEN <a> AND <b>;
#   interval <n> <e>   interval '<n> <einheit>', '<n> <einheit>'::interval, make_interval(<einheit> => <n>) (Einheit im Plural).
# Nicht: 0, 1, -1; JSON-Index (-> n, ->> n, #> ...); benannte Argumente (=> n) ausser in make_interval; LIMIT, round(x, n).
# Allowlist {file, literal, count, reason}, je (file, literal) genau ein Eintrag. reason beginnt mit
#   law:<warum>  Gesetz oder Regel, die ein CHECK traegt;  fact:<warum>  aeussere Tatsache (Kalender, Norm);
#   tech:<warum> technische Grenze (API-Limit, Rundung);   example:<warum> Beispiel/Testwert;
#   debt:<warum> Entscheidungs-Zahl, die eine Einstellung werden soll (Liste schrumpft).
# Rot: Fund ohne Eintrag, count weicht ab, Eintrag ohne Fund, reason ohne bekanntes Praefix, doppelter Eintrag.
# Nachtrag fuer neue Dateien (Merge paralleler Sessions): -Baseline druckt nur die fehlenden Eintraege als JSON-Zeilen mit
# reason 'TODO' (Exit 0); Gruende einsetzen, Zeilen in "allow" einfuegen (Sortierung egal).
# Aufruf: .\scripts\threshold_literal_lint.ps1 [-Baseline] [-Verbose] [-Root <Baum>]   (-Root nur fuer den Test)
# Test: scripts/dev/threshold_literal_lint_test.ps1. Exit-Code = Anzahl Fehler. Kein Docker, kein Netz.
param([string]$Root, [switch]$Baseline, [switch]$Verbose)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path.TrimEnd('\', '/')
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }
function Get-Rel([string]$Full) { return $Full.Substring($Root.Length + 1).Replace('\', '/') }
$reasonRx = '^(law|fact|tech|example|debt):\s*\S'
$trivial = @('0', '1', '-1')

# Kommentare raus (quote-aware), Zeilenumbrueche bleiben.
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
# Gleiche Laenge, Inhalt der '...'-Literale als '_' -> Zahlen in Texten zaehlen nicht, Klammern lassen sich zaehlen.
function Get-Mask([string]$s) {
    $a = $s.ToCharArray(); $inStr = $false
    for ($i = 0; $i -lt $a.Length; $i++) {
        if ($a[$i] -eq "'") { $inStr = -not $inStr; continue }
        if ($inStr) { $a[$i] = '_' }
    }
    return [string]::new($a)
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
function Get-Unit([string]$u) { $u = $u.ToLowerInvariant().TrimEnd('s'); if ($u -eq 'min') { $u = 'minute' }; if ($u -eq 'sec') { $u = 'second' }; return "${u}s" }

$num = '-?\d+(?:\.\d+)?'
$cmpRight = [regex]"(?<![-=#<>!])(<=|>=|<|>)\s*\(?\s*($num)(?![\w.])"
$cmpLeft = [regex]"(?<![\w.$])($num)\s*(<=|>=|<|>)(?![>=@])"
$between = [regex]"(?i)\bBETWEEN\s+($num)\s+AND\s+($num)(?![\w.])"
$ivUnit = '(year|month|week|day|hour|minute|min|second|sec)s?'
$ivLit = [regex]"(?i)\binterval\s*'\s*($num)\s*$ivUnit\s*'"
$ivCast = [regex]"(?i)'\s*($num)\s*$ivUnit\s*'\s*::\s*interval\b"
$ivMake = [regex]"(?i)\b(years|months|weeks|days|hours|mins|secs)\s*=>\s*($num)(?![\w.])"

function Get-Findings([string]$Text) {
    $code = Remove-SqlComment $Text
    $mask = Remove-CheckClause (Get-Mask $code)
    $out = New-Object System.Collections.Generic.List[string]
    # Intervalle stehen in Text-Literalen: im Kommentar-freien Code suchen, aber nur, wo die Maske keine CHECK-Klausel war.
    foreach ($rx in @($ivLit, $ivCast)) {
        foreach ($m in $rx.Matches($code)) {
            if ($mask.Substring($m.Index, [Math]::Min(8, $m.Length)) -match '^_+$') { continue }
            $v = $m.Groups[1].Value; if ($v -in $trivial) { continue }
            $out.Add("interval $v $(Get-Unit $m.Groups[2].Value)")
        }
    }
    foreach ($m in [regex]::Matches($mask, '(?i)\bmake_interval\s*\(')) {
        $d = 0; $end = $mask.Length
        for ($i = $m.Index + $m.Length - 1; $i -lt $mask.Length; $i++) { if ($mask[$i] -eq '(') { $d++ } elseif ($mask[$i] -eq ')') { $d--; if ($d -eq 0) { $end = $i; break } } }
        foreach ($a in $ivMake.Matches($mask.Substring($m.Index, $end - $m.Index))) {
            $v = $a.Groups[2].Value; if ($v -in $trivial) { continue }
            $out.Add("interval $v $(Get-Unit $a.Groups[1].Value)")
        }
    }
    $btwSpans = @()
    foreach ($m in $between.Matches($mask)) {
        $btwSpans += , @($m.Index, $m.Index + $m.Length)
        foreach ($g in 1, 2) { $v = $m.Groups[$g].Value; if ($v -notin $trivial) { $out.Add("cmp $v") } }
    }
    foreach ($m in $cmpRight.Matches($mask)) { $v = $m.Groups[2].Value; if ($v -notin $trivial) { $out.Add("cmp $v") } }
    foreach ($m in $cmpLeft.Matches($mask)) {
        $inBtw = $false; foreach ($s in $btwSpans) { if ($m.Index -ge $s[0] -and $m.Index -lt $s[1]) { $inBtw = $true } }
        if ($inBtw) { continue }
        $v = $m.Groups[1].Value; if ($v -notin $trivial) { $out.Add("cmp $v") }
    }
    return , $out.ToArray()
}

# --- Selbst-Asserts (Erkennung defekt -> Fehler, sonst waere der Lint still gruen) -----------------------------------
$asserts = @(
    @{ sql = 'SELECT a > 45'; want = 'cmp 45' }
    @{ sql = "SELECT now() - interval '14 days'"; want = 'interval 14 days' }
    @{ sql = "SELECT x->>2, f(p => 30), '> 9'"; want = '' }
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
    exit 0
}

foreach ($k in ($found.Keys | Sort-Object)) {
    if (-not $allow.ContainsKey($k)) { Fail "neue feste Schwelle '$($k.Split('|')[1])' in $($k.Split('|')[0]) ($($found[$k])x) -- als Einstellung lesen (core.fn_config_get, Standard im Manifest) oder begruendet in scripts/build/threshold_literal_allowlist.json" }
    elseif ($allow[$k] -ne $found[$k]) { Fail "'$k': $($found[$k])x gefunden, allowlist sagt $($allow[$k]) -- count anpassen" }
}
foreach ($k in ($allow.Keys | Sort-Object)) { if (-not $found.ContainsKey($k)) { Fail "allowlist-ORPHAN '$k' -- nicht (mehr) vorhanden, Eintrag entfernen" } }
if ($fails -eq 0) { Write-Host "threshold_literal_lint: OK ($($files.Count) SQL-Dateien, $($found.Count) Stellen, alle begruendet)" -ForegroundColor Green }
exit $fails
