#Requires -Version 7.6
# fn-Katalog-Generator.
#
# Parst die packages/*/db/migrations/R__fn_*.sql (Header-Kommentar + CREATE FUNCTION-Signaturen + direkt
# gelesene jsonb-Keys) und generiert den getrackten Katalog docs/fn_catalog.md: eine Datei
# fuer Kontrakt-Lookups ueber alle fn-Dateien. Quelle bleiben die SQL-Dateien; der Katalog ist ein
# generierter Index (nie hand-editieren).
#
# Deterministisch (ordinal sortiert, LF-normalisiert, keine Zeitstempel), Drift-Gate per String-Vergleich:
#   .\scripts\gen_fn_catalog.ps1            # Katalog (neu) schreiben
#   .\scripts\gen_fn_catalog.ps1 -Verify    # kein Write; Exit 1 wenn getrackt != frisch generiert
#                                           #   (hartes Gate: prek-Hook `fn-catalog`)
# Exit-Code: 0 = ok/geschrieben, 1 = Drift (-Verify) oder DEFINER-Hygiene-Verstoss; unerwartete Fehler brechen mit Exception ab.
# Hygiene-Gate vor jedem Schreiben/Vergleichen, ueber alle SQL-Dateien der Pakete: jede SECURITY-DEFINER-fn pinnt search_path
# (pg_temp zuletzt) und hat ein eigenes REVOKE ... FROM PUBLIC, sonst Exit 1 ohne Katalog-Write. Test: scripts/dev/gen_config_catalog_test.ps1.
param([switch]$Verify)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot  = git -C $PSScriptRoot rev-parse --show-toplevel
# Flyway-Repeatables: die Tool-Functions liegen als R__fn_*.sql (R__ = repeatable, fn_ = Function)
# paketweise unter packages/<pkg>/db/migrations/ (kein flaches db/ im Repo-Root).
# Der Katalog-Name = Dateiname ohne R__-Praefix (siehe ConvertFrom-FnFile/$byName);
# fn_catalog.md ist ein global aggregiertes Artefakt.
$FnGlobs   = @((Join-Path $RepoRoot 'packages\*\db\migrations\R__fn_*.sql'))
$OutPath   = Join-Path $RepoRoot 'docs\fn_catalog.md'

. (Join-Path $PSScriptRoot 'lib\ordinal.ps1')   # Sort-Ordinal: Reihenfolge ohne Kultur, sonst driftet der Katalog je Rechner

# --- Eine fn-Datei parsen: Header (Titel-Tag + Beschreibung), Signaturen, jsonb-Reads ---
function ConvertFrom-FnFile([string]$Path) {
    # Katalog-Name = fn_<name> (wie die Titelzeile im File)
    $name = [System.IO.Path]::GetFileNameWithoutExtension($Path) -replace '^R__', ''
    $text = [System.IO.File]::ReadAllText($Path, (New-Object System.Text.UTF8Encoding($false)))

    # Fuehrender Kommentar-Block: Ruler-/Pfad-Zeilen verwerfen, Titelzeile "-- fn_x (TAG)" -> Tag,
    # Rest = Beschreibung (zum Einzeiler zusammengezogen).
    $tag = ''; $titleSeen = $false; $descLines = @()
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -notmatch '^\s*--') { break }
        if ($line -match '^\s*--\s*=+\s*$') { continue }
        if ($line -match '^\s*--\s*packages/[a-z0-9_]+/db/(functions|migrations)/') { continue }
        if (-not $titleSeen -and $descLines.Count -eq 0 -and
            $line -match ('^\s*--\s*' + [regex]::Escape($name) + '\b\s*(.*)$')) {
            $tag = $Matches[1].Trim(); $titleSeen = $true; continue
        }
        $descLines += ($line -replace '^\s*--\s?', '')
    }
    $desc = (($descLines -join ' ') -replace '\s+', ' ').Trim()

    # Signaturen: alle CREATE FUNCTION im File (eine fn pro Datei; Overloads moeglich)
    $sigs = @()
    foreach ($m in [regex]::Matches($text, '(?is)CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([a-z0-9_]+\.[a-z0-9_]+)\s*\((.*?)\)\s*RETURNS\s+(.+?)\s+(?:LANGUAGE|AS)\b')) {
        $fnArgs = ($m.Groups[2].Value -replace '\s+', ' ').Trim()
        $ret    = ($m.Groups[3].Value -replace '\s+', ' ').Trim()
        $ret    = ($ret -replace '\s+(IMMUTABLE|STABLE|VOLATILE|STRICT|SECURITY\s+DEFINER|PARALLEL\s+\w+)\b.*$', '').Trim()
        $sigs  += ('{0}({1}) -> {2}' -f $m.Groups[1].Value, $fnArgs, $ret)
    }
    $sigs = @($sigs | Select-Object -Unique)

    # Direkt im File gelesene jsonb-Keys (Ueberapproximation, gleiche Regexes wie contract_lint;
    # transitive fn-in-fn-Reads prueft contract_lint selbst)
    $keys = New-Object System.Collections.Generic.HashSet[string]
    foreach ($m in [regex]::Matches($text, "->>?\s*'([A-Za-z0-9_]+)'")) { [void]$keys.Add($m.Groups[1].Value) }
    foreach ($m in [regex]::Matches($text, "\?\s*'([A-Za-z0-9_]+)'"))   { [void]$keys.Add($m.Groups[1].Value) }

    return @{ Name = $name; Tag = $tag; Desc = $desc; Sigs = $sigs; Keys = (Sort-Ordinal @($keys)) }
}

# --- Katalog generieren ---
$files = @(Get-ChildItem $FnGlobs -File -ErrorAction SilentlyContinue)
if ($files.Count -eq 0) { throw "Keine R__fn_*.sql unter packages/*/db/migrations gefunden." }

# --- DEFINER-Hygiene-Gate: jede SECURITY-DEFINER-fn pinnt search_path (CVE-2018-1058) und hat
#     ein eigenes REVOKE ... FROM PUBLIC in ihrer Datei (Least-Privilege); mehr prueft das Gate nicht (Standard: Splinter 0011 + CVE-2018-1058).
#     Gelesen wird jede SQL-Datei der Pakete, je Anweisung: Kommentare fallen weg, Texte und $$-Ruempfe werden leer, sonst
#     beendete ein ';' darin die Anweisung zu frueh. Ist eine von mehreren gleichnamigen Funktionen DEFINER, braucht jede ihr REVOKE
#     (gezaehlt je Signatur, die Typen gleicht das Gate nicht ab). Was so nicht lesbar ist (DEFINER in einem Rumpf oder Text,
#     ALTER FUNCTION, Name in Anfuehrungszeichen), ist rot statt still gruen.
#     (1b) der gepinnte search_path endet auf pg_temp, sonst durchsucht PostgreSQL das temporaere Schema der
#     Sitzung bei Tabellen zuerst (PG-Doku CREATE FUNCTION, "Writing SECURITY DEFINER Functions Safely").
$rxDefiner = '(?i)\bSECURITY\s+DEFINER\b'
$rxDynamic = '(?is)\b(?:CREATE(?:\s+OR\s+REPLACE)?|ALTER)\s+(?:FUNCTION|PROCEDURE|ROUTINE)\b.*\bSECURITY\s+DEFINER\b'
$rxComment = '--[^\r\n]*|/\*(?>/\*(?<d>)|\*/(?<-d>)|(?!/\*|\*/).)*(?(d)(?!))\*/'   # PostgreSQL schachtelt Block-Kommentare
$rxQuiet   = [regex]::new($rxComment + '|(?<text>\b[eE]''(?:[^''\\]|\\.|'''')*''|''(?:[^'']|'''')*'')|\$(?<tag>[A-Za-z_]\w*|)\$(?<body>.*?)\$\k<tag>\$', 'Singleline')
$rxCreate  = [regex]'(?is)\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE)\s+([a-z0-9_]+\.[a-z0-9_]+)\s*(\(.*?)(?=\b(?:RETURNS|LANGUAGE|SECURITY|AS)\b)'
$rxRevoke  = [regex]'(?is)\bREVOKE\s+(?:ALL|EXECUTE)(?:\s+PRIVILEGES)?\s+ON\s+(?:FUNCTION|PROCEDURE|ROUTINE)\s+(.+?)\s+FROM\s+(.*\bPUBLIC\b)'
$rxTarget  = [regex]'(?i)([a-z0-9_]+\.[a-z0-9_]+)\s*(\((?:[^()]|\([^()]*\))*\))?'
function Add-Signature([hashtable]$Map, [string]$Name, [string]$Sig) {
    if (-not $Map.ContainsKey($Name)) { $Map[$Name] = @{} }
    $Sig = $Sig -replace '\b(integer|int4)\b', 'int' -replace '\bboolean\b', 'bool' -replace '\bcharacter\s+varying\b', 'varchar' -replace '\btimestamp\s+with\s+time\s+zone\b', 'timestamptz'
    $Map[$Name][($Sig -replace '\s+', '')] = $true
}
$hygiene = @()
# Get-Item loest das Muster auf: Get-ChildItem 'packages\*\db' -Recurse -Filter liefert unter pwsh 7.6 still nichts.
$definerCount = 0
foreach ($f in (Get-Item (Join-Path $RepoRoot 'packages\*\db') | Get-ChildItem -Recurse -File -Filter '*.sql')) {
    $t = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom)
    if ($t -notmatch $rxDefiner) { continue }
    $rel = [System.IO.Path]::GetRelativePath($RepoRoot, $f.FullName).Replace('\', '/')
    $unread = @($rxQuiet.Matches($t) | Where-Object { [regex]::Replace($_.Groups['body'].Value, $rxComment, ' ', 'Singleline') -match $rxDefiner -or $_.Groups['text'].Value -match $rxDynamic }).Count
    $code = $rxQuiet.Replace($t, [System.Text.RegularExpressions.MatchEvaluator] {
            param($m)
            if ($m.Groups['body'].Success) { return '$$' }
            if ($m.Groups['text'].Success) { return "''" }
            return ' '
        })
    $created = @{}; $revoked = @{}; $miss = [ordered]@{}
    foreach ($stmt in $code.Split(';')) {
        $rv = $rxRevoke.Match($stmt)
        if ($rv.Success) { foreach ($m in $rxTarget.Matches($rv.Groups[1].Value)) { Add-Signature $revoked $m.Groups[1].Value $m.Groups[2].Value } }
        $fn = $rxCreate.Match($stmt)
        $name = $fn.Groups[1].Value
        if ($fn.Success) { Add-Signature $created $name $fn.Groups[2].Value }
        if ($stmt -notmatch $rxDefiner) { continue }
        if (-not $fn.Success) { $unread++; continue }
        $definerCount++
        if (-not $miss.Contains($name)) { $miss[$name] = @() }
        $pin = [regex]::Match($stmt, '(?i)\bSET\s+search_path\s*=\s*([a-z_]+(?:\s*,\s*[a-z_]+)*)')
        if (-not $pin.Success) { $miss[$name] += 'SET search_path (CVE-2018-1058)' }
        elseif (($pin.Groups[1].Value -split '\s*,\s*')[-1] -ne 'pg_temp') { $miss[$name] += "pg_temp als letztes search_path-Element ($($pin.Groups[1].Value))" }
    }
    foreach ($name in $miss.Keys) {
        $have = if ($revoked.ContainsKey($name)) { $revoked[$name].Count } else { 0 }
        $need = $created[$name].Count
        $what = @($miss[$name])
        if ($have -lt $need) { $what += "REVOKE ... FROM PUBLIC$(if ($need -gt 1) { " ($have von $need Signaturen)" })" }
        if ($what.Count) { $hygiene += ('  {0}: {1}: fehlt {2}' -f $rel, $name, ($what -join ' + ')) }
    }
    if ($unread) { $hygiene += "  ${rel}: SECURITY DEFINER nicht pruefbar ($unread Stelle(n)): als eigene Anweisung CREATE FUNCTION <schema>.<name>(...) schreiben" }
}
if ($definerCount -eq 0) { throw 'DEFINER-Hygiene: keine SECURITY-DEFINER-fn unter packages/*/db gelesen -- Suche kaputt?' }
if ($hygiene.Count -gt 0) {
    Write-Host 'DEFINER-Hygiene-Verstoss (jede SECURITY DEFINER-fn braucht search_path-Pin mit pg_temp zuletzt + eigenes REVOKE FROM PUBLIC):' -ForegroundColor Red
    $hygiene | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
    Write-Host '  Fix: SET search_path = pg_catalog[,...], pg_temp in der fn + REVOKE ALL ON FUNCTION <fn> FROM PUBLIC; danach Grant an die Rolle.' -ForegroundColor Yellow
    exit 1
}

# Key = <name>|<paket>: gleichnamige fns verschiedener Pakete (z. B. die per-Paket-Registry-fns
# fn_advisor_review / fn_clear_e2e_data) sind legitim und bekommen je einen eigenen Eintrag (ein Key nur
# nach Basename wuerde sie still verschlucken).
$byName = @{}
foreach ($f in $files) {
    $pkg = Split-Path (Split-Path (Split-Path (Split-Path $f.FullName -Parent) -Parent) -Parent) -Leaf
    $byName[(($f.BaseName -replace '^R__', '') + '|' + $pkg)] = $f.FullName
}
if ($byName.Count -ne $files.Count) {
    throw "fn-Katalog: $($byName.Count) Eintraege fuer $($files.Count) Dateien -- Key-Kollision."
}

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('# fn-Katalog (generiert)')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('> GENERIERT von `scripts/gen_fn_catalog.ps1` aus `packages/*/db/migrations/R__fn_*.sql` -- NIE hand-editieren.')
[void]$sb.AppendLine('> Je Function: Signatur(en), direkt im File gelesene jsonb-Keys (`->>`/`?`-Zugriffe;')
[void]$sb.AppendLine('> Ueberapproximation inkl. Reads auf jsonb-Spalten -- transitive fn-in-fn-Reads prueft')
[void]$sb.AppendLine('> `scripts/contract_lint.ps1`) und der Header-Kommentar als Einzeiler. Source of Truth')
[void]$sb.AppendLine('> bleibt die jeweilige SQL-Datei. Nach jeder fn-Aenderung neu generieren + committen;')
[void]$sb.AppendLine('> Drift ist hartes Gate (prek-Hook `fn-catalog` -> `gen_fn_catalog.ps1 -Verify`).')
[void]$sb.AppendLine('')

foreach ($n in (Sort-Ordinal @($byName.Keys))) {
    $e = ConvertFrom-FnFile $byName[$n]
    # Titel schema-qualifiziert (Schema aus der ersten Signatur; Fallback Paketname)
    $schema = ($n -split '\|')[1]
    if ($e.Sigs.Count -gt 0 -and $e.Sigs[0] -match '^([a-z0-9_]+)\.') { $schema = $Matches[1] }
    $title = "$schema.$($e.Name)"
    if ($e.Tag) { $title = "$title $($e.Tag)" }
    [void]$sb.AppendLine("## $title")
    if ($e.Sigs.Count -gt 0) {
        foreach ($s in $e.Sigs) { [void]$sb.AppendLine(('- `{0}`' -f $s)) }
    } else {
        [void]$sb.AppendLine('- (keine CREATE FUNCTION-Signatur erkannt)')
    }
    $keyStr = '--'
    if ($e.Keys.Count -gt 0) { $keyStr = ($e.Keys -join ', ') }
    [void]$sb.AppendLine("- jsonb-Keys: $keyStr")
    if ($e.Desc) { [void]$sb.AppendLine("- $($e.Desc)") }
    [void]$sb.AppendLine('')
}

$md = ($sb.ToString() -replace "`r`n", "`n").TrimEnd() + "`n"

# --- Verify (Drift-Gate) oder Write ---
if ($Verify) {
    $onDisk = ''
    if (Test-Path $OutPath) {
        $onDisk = (([System.IO.File]::ReadAllText($OutPath, $Utf8NoBom)) -replace "`r`n", "`n").TrimEnd() + "`n"
    }
    # Ordinal: -cne uebergeht Zeichen ohne Gewicht (weicher Trennstrich, U+FEFF), ein solcher Hand-Eingriff bliebe gruen.
    if (-not [string]::Equals($onDisk, $md, [System.StringComparison]::Ordinal)) {
        Write-Host "DRIFT: docs/fn_catalog.md != frisch generiert ($($files.Count) fn-Dateien)." -ForegroundColor Red
        $a = $md -split "`n"; $b = $onDisk -split "`n"
        $max = [Math]::Min($a.Count, $b.Count)
        for ($i = 0; $i -lt $max; $i++) {
            if (-not [string]::Equals($a[$i], $b[$i], [System.StringComparison]::Ordinal)) {
                Write-Host ("  Zeile {0}:`n    generiert: {1}`n    tracked:   {2}" -f ($i + 1), $a[$i], $b[$i]) -ForegroundColor Yellow
                break
            }
        }
        if ($a.Count -ne $b.Count) { Write-Host "  (Zeilenzahl: generiert $($a.Count) vs. tracked $($b.Count))" -ForegroundColor Yellow }
        Write-Host "  Fix: .\scripts\gen_fn_catalog.ps1 ausfuehren + committen." -ForegroundColor Yellow
        exit 1
    }
    Write-Host "fn-Katalog OK: docs/fn_catalog.md == frisch generiert ($($files.Count) fn-Dateien)." -ForegroundColor Green
    exit 0
}

[System.IO.File]::WriteAllText($OutPath, $md, $Utf8NoBom)
Write-Host "docs/fn_catalog.md generiert ($($files.Count) fn-Dateien)." -ForegroundColor Green
exit 0
