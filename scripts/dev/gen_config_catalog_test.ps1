#Requires -Version 7.6
# Test von scripts/gen_config_catalog.ps1: Wegwerf-Baum mit einem Manifest (drei Keys) und einer Lese-Stelle je Key.
# Gruen: die erzeugte Uebersicht enthaelt je Key Standard, Typ samt Grenzen, Kurztext und Leser; -Verify auf dem frischen Stand
# ist 0, nach einer Manifest-Aenderung ohne Neuerzeugen 1; zweimal erzeugt ist byte-gleich. Ein Paket im Dienst kern nennt auch fuer
# Zeitplan und Modell seine .ts-Datei.
# Danach scripts/build/gen_help_catalog.ps1 in einem Baum, der nur die Eingaben der Hilfe enthaelt (Manifeste, Texte, Werkzeug-Dateien, Routing-
# Cases) und keinen Ablauf: unveraendert gruen, neu geschrieben byte-gleich; rot bei Gross-/Kleinschreibung, weichem Trennstrich, Kategorie
# ohne Werkzeug, fehlendem Text und Beispiel ohne Case.
# Zuletzt scripts/gen_fn_catalog.ps1 -Verify: rot bei weichem Trennstrich, und das Rechte-Gate sieht jede SECURITY-DEFINER-Funktion einzeln, in jeder
# SQL-Datei der Pakete.
# Aufruf: .\scripts\dev\gen_config_catalog_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$gen = (Resolve-Path (Join-Path $PSScriptRoot '..\gen_config_catalog.ps1')).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$ps = (Get-Process -Id $PID).Path
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:fails++ }
}

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('gcc_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    foreach ($d in @('packages\finance\db\migrations', 'packages\finance\workflows', 'docs')) { New-Item -ItemType Directory -Force (Join-Path $dir $d) | Out-Null }
    $mf = '{ "name": "finance", "config": { "advisor": { "window": { "value": "60", "type": "integer", "minimum": 1, "maximum": 120, "summary": "Fenster in Monaten." }, ' +
          '"mode": { "value": "a|b", "summary": "Art." } }, "schedule": { "x": { "value": "0 6 * * *", "summary": "Plan." } } } }'
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\manifest.json'), $mf, $u8)
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\db\migrations\R__fn_x.sql'),
        "v := core.fn_config_require('finance','advisor','window')::int;`nw := core.fn_config_require('finance','advisor','mode');", $u8)
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\workflows\a-agent.finance.x.json'), '{ "name": "agent.finance.x", "nodes": [] }', $u8)
    $out = Join-Path $dir 'docs\config_catalog.md'

    & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir | Out-Null
    Check 'erzeugt ohne Fehler' ($LASTEXITCODE -eq 0) "Exit $LASTEXITCODE"
    $text = if (Test-Path $out) { [System.IO.File]::ReadAllText($out, $u8) } else { '' }
    Check 'Zeile mit Standard, Grenzen, Kurztext, Leser' ($text.Contains('| `window` | `60` | integer 1..120 | Fenster in Monaten. | packages/finance/db/migrations/R__fn_x.sql |')) $text
    Check 'senkrechter Strich im Wert maskiert' ($text.Contains('| `mode` | `a\|b` | text | Art. |')) $text
    Check 'Zeitplan als Bau-Platzhalter' ($text.Contains('| `x` | `0 6 * * *` | text | Plan. | Bau-Platzhalter im Cron-Workflow |')) $text
    Check 'Kopf: generiert, nie hand-editieren' ($text.Contains('GENERIERT') -and $text.Contains('nie hand-editieren')) ''

    & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir -Verify | Out-Null
    Check '-Verify auf frischem Stand = 0' ($LASTEXITCODE -eq 0) "Exit $LASTEXITCODE"
    $first = [System.IO.File]::ReadAllBytes($out)
    & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir | Out-Null
    Check 'deterministisch (byte-gleich)' ([Convert]::ToBase64String($first) -eq [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($out))) ''

    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\manifest.json'), $mf.Replace('"60"', '"61"'), $u8)
    & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir -Verify | Out-Null
    Check '-Verify nach Manifest-Aenderung = 1' ($LASTEXITCODE -eq 1) "Exit $LASTEXITCODE"

    New-Item -ItemType Directory -Force (Join-Path $dir 'packages\finance\kern\crons') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\kern\crons\x.ts'),
        "export default defineCron({ scheduleKey: 'x', run: (ctx) => modelId(ctx.db.as('host'), 'finance', 'small') });", $u8)
    $model = '"model": { "small": { "value": "m", "summary": "Klein." }, "big": { "value": "m", "summary": "Gross." } }, "schedule"'
    foreach ($c in @(@{ rt = 'kern'; plan = 'packages/finance/kern/crons/x.ts'; small = 'packages/finance/kern/crons/x.ts'; big = '-' }   # lint-ignore: erfundener Pfad
                     @{ rt = 'n8n'; plan = 'Bau-Platzhalter im Cron-Workflow'; small = 'Modell-Knoten (config_test 4b)'; big = 'Modell-Knoten (config_test 4b)' })) {
        [System.IO.File]::WriteAllText((Join-Path $dir 'packages\finance\manifest.json'), $mf.Replace('"config"', "`"runtime`": `"$($c.rt)`", `"config`"").Replace('"schedule"', $model), $u8)
        & $ps -NoProfile -ExecutionPolicy Bypass -File $gen -Root $dir | Out-Null
        $text = [System.IO.File]::ReadAllText($out, $u8)
        Check "runtime $($c.rt): Leser von Zeitplan und Modell" ($text.Contains("| Plan. | $($c.plan) |") -and $text.Contains("| Klein. | $($c.small) |") -and $text.Contains("| Gross. | $($c.big) |")) $text
    }
} finally { Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue }

$helpGen = (Resolve-Path (Join-Path $PSScriptRoot '..\build\gen_help_catalog.ps1')).Path
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('ghc_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
function Invoke-Help([string[]]$More) {
    $out = (& $ps -NoProfile -ExecutionPolicy Bypass -File $helpGen -Root $dir @More 2>&1 | Out-String)
    return @{ code = $LASTEXITCODE; out = $out }
}
function Get-HelpFiles {
    $files = [ordered]@{}
    foreach ($f in (Get-ChildItem (Join-Path $dir 'packages\*\seed\capabilities_catalog\*.md') | Sort-Object FullName)) { $files[$f.FullName] = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($f.FullName)) }
    return $files
}
# Aendert eine Datei, laesst Then pruefen und stellt sie wieder her.
function Test-Changed([string]$Rel, [scriptblock]$Edit, [scriptblock]$Then) {
    $path = Join-Path $dir $Rel; $text = [System.IO.File]::ReadAllText($path, $u8); $edited = & $Edit $text
    Check "$Rel ist fuer den Fall geaendert" (-not [string]::Equals($text, $edited, [System.StringComparison]::Ordinal))
    [System.IO.File]::WriteAllText($path, $edited, $u8)
    try { & $Then } finally { [System.IO.File]::WriteAllText($path, $text, $u8) }
}
try {
    foreach ($p in (Get-ChildItem (Join-Path $repo 'packages\*\manifest.json')).Directory) {
        $to = New-Item -ItemType Directory -Force (Join-Path $dir "packages\$($p.Name)\kern")
        foreach ($rel in 'manifest.json', 'locales', 'seed', 'kern\tools') { if (Test-Path (Join-Path $p $rel)) { Copy-Item (Join-Path $p $rel) (Join-Path $to.Parent $rel) -Recurse } }
    }
    New-Item -ItemType Directory (Join-Path $dir 'tests') | Out-Null
    Copy-Item (Join-Path $repo 'tests\agent') (Join-Path $dir 'tests\agent') -Recurse
    $shipped = Get-HelpFiles
    Check 'Hilfe: ausgelieferte Dateien sind da' ($shipped.Count -ge 6) "$($shipped.Count)"
    $r = Invoke-Help '-Verify'
    Check 'Hilfe: ohne einen einzigen Ablauf gruen' ($r.code -eq 0 -and $r.out -match 'Catalog-Verify OK') "(Exit $($r.code)): $($r.out)"

    $frag = 'packages\finance\seed\capabilities_catalog\de.fragment.md'
    $heading = [regex]::Match([System.IO.File]::ReadAllText((Join-Path $dir $frag), $u8), '(?m)^## (\p{Lu})(\w{3,})').Value
    foreach ($case in @(@{ n = 'andere Gross-/Kleinschreibung'; t = $heading.ToLowerInvariant() }, @{ n = 'unsichtbares Zeichen'; t = $heading.Insert(5, [string][char]0x00AD) })) {
        Test-Changed $frag { param($t) $t.Replace($heading, $case.t) } {
            $r = Invoke-Help '-Verify'
            Check "Hilfe: $($case.n) im Fragment ist Drift" ($r.code -eq 1 -and $r.out -match 'DRIFT: Fragment packages/finance') "(Exit $($r.code))"
        }
    }
    Test-Changed 'packages\core\seed\capabilities_catalog\ko.md' { param($t) $t.Substring(0, $t.Length - 2) } {
        $r = Invoke-Help '-Verify'
        Check 'Hilfe: gekuerzte Uebersicht ist Drift' ($r.code -eq 1 -and $r.out -match 'DRIFT: packages/core/seed/capabilities_catalog/ko\.md') "(Exit $($r.code))"
    }
    $withCategories = @(Get-ChildItem (Join-Path $dir 'packages\*\manifest.json') | Where-Object { @(([System.IO.File]::ReadAllText($_.FullName, $u8) | ConvertFrom-Json).catalog.categories).Count })
    Check 'Hilfe: Pakete mit Kategorien sind da' ($withCategories.Count -ge 1)
    foreach ($mf in $withCategories) {
        $pkg = $mf.Directory.Name
        $categories = @(([System.IO.File]::ReadAllText($mf.FullName, $u8) | ConvertFrom-Json).catalog.categories)
        $texts = [System.IO.File]::ReadAllText((Join-Path $mf.Directory 'locales\de.json'), $u8) | ConvertFrom-Json
        $own = [System.IO.File]::ReadAllText((Join-Path $mf.Directory 'seed\capabilities_catalog\de.fragment.md'), $u8)
        $lost = @($categories | Where-Object { $h = [string]$texts."$pkg.help.$($_.id).title"; -not $h -or -not $own.Contains("## $h") })
        Check "Hilfe: jede Kategorie von $pkg steht im Fragment" ($lost.Count -eq 0) "($(@($lost.id) -join ', '))"
        $tools = Join-Path $mf.Directory 'kern\tools'; $aside = Join-Path $dir 'tools_aside'
        Move-Item -LiteralPath $tools -Destination $aside
        $r = Invoke-Help '-Verify'
        Check "Hilfe: Kategorie von $pkg ohne ein Werkzeug ist Drift" ($r.code -eq 1 -and $r.out -match "DRIFT: Fragment packages/$pkg") "(Exit $($r.code))"
        Move-Item -LiteralPath $aside -Destination $tools
    }
    Test-Changed 'packages\finance\locales\de.json' { param($t) ([regex]'(?m)("finance\.help\.\w+\.ex1": ")').Replace($t, '${1}Ohne Case ', 1) } {
        $r = Invoke-Help '-Verify'
        Check 'Hilfe: Beispiel ohne Routing-Case ist rot' ($r.code -eq 1 -and $r.out -match "finance\.help\.\w+\.ex1 -> 'Ohne Case ") "(Exit $($r.code))"
    }
    Test-Changed 'packages\finance\locales\en.json' { param($t) ([regex]'"finance\.help\.(\w+)\.title"').Replace($t, '"finance.help.$1.weg"', 1) } {
        $r = Invoke-Help '-Verify'
        Check 'Hilfe: fehlender Text ist rot' ($r.code -eq 1 -and $r.out -match '- finance\.help\.\w+\.title') "(Exit $($r.code)): $($r.out)"
        $before = Get-HelpFiles; $r = Invoke-Help
        Check 'Hilfe: fehlender Text schreibt nichts' ($r.code -eq 1 -and (($before.Values -join ',') -ceq ((Get-HelpFiles).Values -join ','))) "(Exit $($r.code))"
    }

    Get-ChildItem (Join-Path $dir 'packages\*\seed\capabilities_catalog\*.md') | Remove-Item
    $r = Invoke-Help
    $fresh = Get-HelpFiles
    Check 'Hilfe: neu geschrieben, byte-gleich mit dem ausgelieferten Stand' ($r.code -eq 0 -and (($fresh.Keys -join ',') -ceq ($shipped.Keys -join ',')) -and (($fresh.Values -join ',') -ceq ($shipped.Values -join ','))) "(Exit $($r.code)): $($r.out)"
} finally { Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue }

$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('gfc_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
function Invoke-Fn([string[]]$More) {
    $out = (& $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'scripts\gen_fn_catalog.ps1') @More 2>&1 | Out-String)
    return @{ code = $LASTEXITCODE; out = $out }
}
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    Initialize-GitSandbox $dir
    foreach ($rel in @(@((Get-ChildItem (Join-Path $repo 'packages') -Directory).Name | ForEach-Object { "packages\$_\db" }) + 'scripts\lib' + 'scripts\gen_fn_catalog.ps1' + 'docs\fn_catalog.md')) {
        if (-not (Test-Path (Join-Path $repo $rel))) { continue }
        $to = Join-Path $dir $rel
        New-Item -ItemType Directory -Force (Split-Path $to) | Out-Null
        Copy-Item -LiteralPath (Join-Path $repo $rel) -Destination $to -Recurse
    }
    # Der Vergleich ist ordinal: -ne uebergeht Zeichen ohne Gewicht (weicher Trennstrich U+00AD), ein Hand-Eingriff bliebe gruen.
    $fnMd = Join-Path $dir 'docs\fn_catalog.md'
    $r = Invoke-Fn @('-Verify')
    Check 'fn-Katalog: unveraenderter Stand ist gruen' ($r.code -eq 0 -and $r.out -match 'fn-Katalog OK') "(Exit $($r.code)): $($r.out)"
    $fnText = [System.IO.File]::ReadAllText($fnMd, $u8)
    [System.IO.File]::WriteAllText($fnMd, $fnText.Insert($fnText.IndexOf('fn_', [System.StringComparison]::Ordinal) + 1, [string][char]0x00AD), $u8)
    $r = Invoke-Fn @('-Verify')
    Check 'fn-Katalog: unsichtbares Zeichen ist Drift' ($r.code -ne 0 -and $r.out -match 'DRIFT') "(Exit $($r.code))"
    [System.IO.File]::WriteAllText($fnMd, $fnText, $u8)

    # Rechte-Gate: Die Proben liegen in Init-Dateien (der Katalog liest sie nicht, ein roter Lauf kommt also nie von Drift).
    $probeDir = Join-Path $dir 'packages\core\db'
    $pin = 'SET search_path = pg_catalog, pg_temp'
    function New-Definer([string]$Sig, [string]$Attr = "SECURITY DEFINER $pin", [string]$Kind = 'FUNCTION') {
        $ret = if ($Kind -eq 'FUNCTION') { ' RETURNS int' } else { '' }
        return "CREATE OR REPLACE $Kind $Sig$ret LANGUAGE plpgsql $Attr AS `$`$ BEGIN RETURN 1; END; `$`$;`n"
    }
    function New-Revoke([string]$Target, [string]$From = 'PUBLIC') { return "REVOKE ALL ON FUNCTION $Target FROM $From;`n" }
    function Invoke-Probe([hashtable]$Files) {
        foreach ($n in $Files.Keys) { [System.IO.File]::WriteAllText((Join-Path $probeDir $n), $Files[$n], $u8) }
        try { return (Invoke-Fn @('-Verify')) } finally { foreach ($n in $Files.Keys) { Remove-Item -LiteralPath (Join-Path $probeDir $n) } }
    }
    $green = @(
        (New-Definer 'x.fn_ok_two_a()'), (New-Revoke 'x.fn_ok_two_a()')
        (New-Definer 'x.fn_ok_two_b()'), "REVOKE EXECUTE ON FUNCTION x.fn_ok_two_b()`n  FROM context_ro, public;`n"
        (New-Definer 'x.fn_ok_invoker()' ''), (New-Definer 'x.fn_ok_comment()' "/* SECURITY DEFINER */ -- SECURITY DEFINER`n")
        "COMMENT ON FUNCTION x.fn_ok_two_a() IS 'Alter der Person; laeuft als SECURITY DEFINER';`n"
        (New-Definer "x.fn_ok_default(p text DEFAULT ';')"), "REVOKE ALL PRIVILEGES ON FUNCTION x.fn_ok_default(text) FROM PUBLIC;`n"
        (New-Definer 'x.fn_ok_over(a int)'), (New-Definer 'x.fn_ok_over(a text)'), (New-Revoke 'x.fn_ok_over(int), x.fn_ok_over(text)')
        (New-Definer 'x.pr_ok()' -Kind 'PROCEDURE'), "REVOKE ALL ON PROCEDURE x.pr_ok() FROM PUBLIC;`n"
        # `/*` im Zeilenkommentar oeffnet keinen Block bis zum naechsten `*/`.
        "-- packages/*/db`nCREATE FUNCTION x.fn_ok_tail() RETURNS int AS `$b`$ SELECT 1 `$b`$ LANGUAGE sql SECURITY DEFINER $pin;`nREVOKE ALL ON ROUTINE x.fn_ok_tail() FROM PUBLIC; /* Ende */`n"
    ) -join ''
    $r = Invoke-Probe @{ 'zz_green_init.sql' = $green }
    Check 'Rechte-Gate: jede richtige Schreibweise ist gruen' ($r.code -eq 0 -and $r.out -match 'fn-Katalog OK') "(Exit $($r.code)): $($r.out)"
    $noRevoke = 'REVOKE .* FROM PUBLIC'
    $red = [ordered]@{
        'x.fn_bad_second'  = @('zweite Funktion einer Datei ohne eigenes REVOKE', $noRevoke, (New-Definer 'x.fn_bad_second()'))
        'x.fn_bad_role'    = @('REVOKE nur fuer eine andere Rolle', $noRevoke, ((New-Definer 'x.fn_bad_role()') + (New-Revoke 'x.fn_bad_role()' 'context_ro')))
        'x.fn_bad_tail'    = @('SECURITY DEFINER hinter dem Rumpf', $noRevoke, "CREATE FUNCTION x.fn_bad_tail() RETURNS int AS `$b`$ SELECT 1 `$b`$ LANGUAGE sql SECURITY DEFINER $pin;`n")
        'x.fn_bad_default' = @('Semikolon im Vorgabewert', $noRevoke, (New-Definer "x.fn_bad_default(p text DEFAULT ';')"))
        'x.fn_bad_body'    = @('REVOKE nur im Rumpf einer anderen Funktion', $noRevoke, ((New-Definer 'x.fn_bad_body()') + "CREATE FUNCTION x.fn_other() RETURNS void LANGUAGE sql AS `$`$ ; $(New-Revoke 'x.fn_bad_body()') `$`$;`n"))
        'x.fn_bad_over'    = @('zwei gleichnamige Funktionen, ein REVOKE', $noRevoke, ((New-Definer 'x.fn_bad_over(a int)') + (New-Definer 'x.fn_bad_over(a text)') + (New-Revoke 'x.fn_bad_over(int)')))
        'x.fn_bad_mixed'   = @('REVOKE nur fuer die gleichnamige INVOKER-Funktion', $noRevoke, ((New-Definer 'x.fn_bad_mixed(a int)') + (New-Definer 'x.fn_bad_mixed(a text)' '') + (New-Revoke 'x.fn_bad_mixed(text)')))
        'x.fn_bad_alias'   = @('dieselbe Signatur zweimal geschrieben (int, integer)', $noRevoke, ((New-Definer 'x.fn_bad_alias(a int)') + (New-Definer 'x.fn_bad_alias(a text)') + (New-Revoke 'x.fn_bad_alias(int), x.fn_bad_alias(integer)')))
        'x.fn_bad_nested'  = @('REVOKE steht in einem verschachtelten Kommentar', $noRevoke, ((New-Definer 'x.fn_bad_nested()') + "/* alt /* Notiz */ $(New-Revoke 'x.fn_bad_nested()') */`n"))
        'x.fn_bad_nopin'   = @('search_path fehlt', 'SET search_path', ((New-Definer 'x.fn_bad_nopin()' 'SECURITY DEFINER') + (New-Revoke 'x.fn_bad_nopin()')))
        'x.fn_bad_order'   = @('pg_temp nicht zuletzt', 'pg_temp als letztes', ((New-Definer 'x.fn_bad_order()' 'SECURITY DEFINER SET search_path = pg_temp, pg_catalog') + (New-Revoke 'x.fn_bad_order()')))
    }
    $unreadable = [ordered]@{
        'zz_do_init.sql'     = @('DEFINER in einem DO-Block', "DO `$do`$ BEGIN EXECUTE 'CREATE FUNCTION x.f() RETURNS int LANGUAGE sql SECURITY DEFINER AS ''SELECT 1'''; END `$do`$;`n")
        'zz_text_init.sql'   = @('DEFINER in einem Text ausserhalb eines Rumpfs', "DO 'BEGIN EXECUTE ''CREATE FUNCTION x.f() RETURNS int LANGUAGE sql SECURITY DEFINER AS ''''SELECT 1''''''; END';`n")
        'zz_alter_init.sql'  = @('ALTER FUNCTION macht zum DEFINER', "ALTER FUNCTION x.f() SECURITY DEFINER;`n")
        'zz_quoted_init.sql' = @('Name in Anfuehrungszeichen', (New-Definer '"X".f()'))
    }
    $probes = @{ 'zz_red_init.sql' = $green + (@($red.Values | ForEach-Object { $_[2] }) -join '') }
    foreach ($n in $unreadable.Keys) { $probes[$n] = $unreadable[$n][1] }
    $r = Invoke-Probe $probes
    $lines = @($r.out -split "`r?`n")
    foreach ($fn in $red.Keys) {
        $hit = @($lines | Where-Object { $_ -match "zz_red_init\.sql.*$([regex]::Escape($fn))\b.*$($red[$fn][1])" })
        Check "Rechte-Gate rot: $($red[$fn][0])" ($r.code -ne 0 -and $hit.Count -eq 1)
    }
    foreach ($n in $unreadable.Keys) { Check "Rechte-Gate rot: $($unreadable[$n][0])" (@($lines | Where-Object { $_ -match "$([regex]::Escape($n)).*nicht pruefbar" }).Count -eq 1) }
    Check 'Rechte-Gate: richtige Funktionen derselben Datei bleiben ungenannt' ($r.out -notmatch '_ok') $r.out
} finally { Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue }

if ($fails -eq 0) { Write-Host 'PASS gen_config_catalog_test' -ForegroundColor Green } else { Write-Host "gen_config_catalog_test: $fails rot" -ForegroundColor Red }
exit $fails
