#Requires -Version 5.1
# Bausteine des parallelen db_test (scripts/lib/db_test_parallel.ps1) an erfundenen Dateien und stderr-Zeilen: Marker mit
# Zeitstempel, Urteil je Test (PASS, ERROR, Session-Abbruch), Gewichte, Verteilung auf Teile (jede Datei genau einmal, schwere
# zuerst), Zahl der Worker, Dateiauswahl zum Filter (auch db_test.ps1 selbst mit Filter ohne Treffer). Kein Docker, kein psql. Die echte Gegenprobe (seriell gegen parallel) faehrt db_test.ps1 -CrossCheck.
# Usage: .\scripts\dev\db_test_parallel_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\db_test_parallel.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
function T([string]$Key, [int]$Bytes = 100) { [pscustomobject]@{ Key = $Key; Path = "C:\x\$Key.sql"; Bytes = $Bytes } }

# Driver: Marker mit Zeitstempel-Variable, Forward-Slashes, Guard nach jedem Test
$d = New-DbTestDriverLines -Tests @((T 'core/test_a'))
Check 'Driver: BEGIN-Marker mit :dbt_t' ($d -contains '\warn === BEGIN core/test_a @:dbt_t ===') ($d -join ' | ')
Check 'Driver: \i mit Forward-Slashes' ($d -contains '\i C:/x/core/test_a.sql') ($d -join ' | ')
Check 'Driver: ROLLBACK und RESET ALL vor END' ([array]::IndexOf($d, 'ROLLBACK;') -lt [array]::IndexOf($d, '\warn === END core/test_a @:dbt_t ===') -and $d -contains 'RESET ALL;') ($d -join ' | ')

# Auswertung: Zeiten, ERROR, NOTICE mit "ERROR:" im Text, Abbruch mitten im Test, fehlender Block
$err = @(
    '=== BEGIN core/test_a @100.25 ===', 'psql:x.sql:3: NOTICE:  PASS a', '=== END core/test_a @101.75 ==='
    '=== BEGIN core/test_b @102 ===', 'psql:x.sql:9: ERROR:  FAIL b', 'CONTEXT:  PL/pgSQL', '=== END core/test_b @103 ==='
    'WARNING:  there is no transaction in progress'
    '=== BEGIN core/test_n @104 ===', 'NOTICE:  Text mit ERROR: drin', '=== END core/test_n @104.5 ==='
    '=== BEGIN core/test_c @105 ===', 'NOTICE:  halb'
)
$p = ConvertFrom-DbTestStderr -Lines $err
Check 'Sekunden aus BEGIN/END' ([math]::Abs($p.Seconds['core/test_a'] - 1.5) -lt 1e-9) "$($p.Seconds['core/test_a'])"
Check 'Zeile zwischen Bloecken gehoert zu keinem Test' (-not (@($p.Blocks.Values | ForEach-Object { $_ }) -contains 'WARNING:  there is no transaction in progress')) ''
Check 'PASS ohne ERROR' ((Get-DbTestVerdict -Key 'core/test_a' -Parsed $p).Pass) ''
Check 'FAIL bei ERROR, Detail mit CONTEXT' (-not (Get-DbTestVerdict -Key 'core/test_b' -Parsed $p).Pass -and ((Get-DbTestVerdict -Key 'core/test_b' -Parsed $p).Detail -contains 'CONTEXT:  PL/pgSQL')) ''
Check 'ERROR: mitten in einer NOTICE ist kein FAIL' ((Get-DbTestVerdict -Key 'core/test_n' -Parsed $p).Pass) ''
Check 'fehlender END-Marker = FAIL' (-not (Get-DbTestVerdict -Key 'core/test_c' -Parsed $p -ExitCode 2).Pass) ''
Check 'fehlender Block = FAIL' (-not (Get-DbTestVerdict -Key 'core/test_z' -Parsed $p).Pass) ''
$old = ConvertFrom-DbTestStderr -Lines @('=== BEGIN core/test_a ===', '=== END core/test_a ===')
Check 'Marker ohne Zeitstempel: PASS, keine Sekunden' ((Get-DbTestVerdict -Key 'core/test_a' -Parsed $old).Pass -and -not $old.Seconds.ContainsKey('core/test_a')) ''

# Gewichte: gemessen, Median fuer Unbekannte, ohne Messung die Dateigroesse
$tests = @((T 'a' 10), (T 'b' 20), (T 'c' 30), (T 'neu' 5000))
$w = Get-DbTestWeights -Tests $tests -Measured @{ a = 1.0; b = 3.0; c = 8.0 }
Check 'Gewicht gemessen' ($w['c'] -eq 8.0) "$($w['c'])"
Check 'Unbekannte Datei bekommt den Median' ($w['neu'] -eq 3.0) "$($w['neu'])"
$w0 = Get-DbTestWeights -Tests $tests
Check 'Ohne Messung zaehlt die Dateigroesse' ($w0['neu'] -eq 5000 -and $w0['a'] -eq 10) "$($w0['neu']) $($w0['a'])"

# Verteilung: jede Datei genau einmal, die schwerste im ersten Teil, mehr Teile als Worker
$many = @(1..60 | ForEach-Object { T ('t{0:D2}' -f $_) })
$mw = @{}; foreach ($t in $many) { $mw[$t.Key] = 1.0 }; $mw['t42'] = 30.0
$chunks = @(Split-DbTestChunks -Tests $many -Weights $mw -Workers 3)
$keys = @($chunks | ForEach-Object { $_ } | ForEach-Object { $_.Key })
Check 'jede Datei genau einmal' ($keys.Count -eq 60 -and @($keys | Sort-Object -Unique).Count -eq 60) "$($keys.Count)"
Check 'schwerste Datei im ersten Teil, allein' ($chunks[0].Count -eq 1 -and $chunks[0][0].Key -eq 't42') "$($chunks[0] | ForEach-Object { $_.Key })"
Check 'mehr Teile als Worker (Warteschlange)' ($chunks.Count -gt 3) "$($chunks.Count)"
$again = @(Split-DbTestChunks -Tests ($many | Sort-Object { Get-Random }) -Weights $mw -Workers 3)
Check 'gleiche Eingabe in anderer Reihenfolge -> gleiche Teile' ((($chunks | ForEach-Object { ($_ | ForEach-Object { $_.Key }) -join ',' }) -join ';') -eq (($again | ForEach-Object { ($_ | ForEach-Object { $_.Key }) -join ',' }) -join ';')) ''
$one = @(Split-DbTestChunks -Tests $many -Weights $mw -Workers 1)
Check 'ein Worker = ein Teil mit allen Dateien' ($one.Count -eq 1 -and $one[0].Count -eq 60) "$($one.Count)"

# Worker-Zahl: Einstellung gewinnt, sonst halbe Kerne, Speicher deckelt, kleine Filter-Laeufe bleiben seriell
Check 'Einstellung gewinnt' ((Get-DbTestWorkerCount -Setting 3 -Cpu 12 -MemBytes 8GB -Tests 700) -eq 3) ''
Check 'halbe Kerne' ((Get-DbTestWorkerCount -Cpu 12 -MemBytes 8GB -Tests 700) -eq 6) "$(Get-DbTestWorkerCount -Cpu 12 -MemBytes 8GB -Tests 700)"
Check 'Speicher deckelt' ((Get-DbTestWorkerCount -Cpu 12 -MemBytes 2GB -Tests 700) -eq 2) "$(Get-DbTestWorkerCount -Cpu 12 -MemBytes 2GB -Tests 700)"
Check 'Obergrenze ohne Einstellung' ((Get-DbTestWorkerCount -Cpu 64 -MemBytes 64GB -Tests 700) -eq 8) ''
Check 'Filter-Lauf mit wenigen Dateien = 1 Worker' ((Get-DbTestWorkerCount -Cpu 12 -MemBytes 8GB -Tests 5) -eq 1) ''
Check 'Docker unbekannt = 1 Worker' ((Get-DbTestWorkerCount -Cpu 0 -Tests 700) -eq 1) ''

# Dateiauswahl: jedes Muster muss treffen (Tippfehler = rot statt null Tests gruen); Gegenprobe: treffende Muster laufen,
# ein Paket-Ordner zaehlt nicht als Treffer, doppelte Treffer zaehlen einmal.
$sel = Join-Path ([System.IO.Path]::GetTempPath()) ('dbtsel_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory (Join-Path $sel 'estate') -Force | Out-Null
foreach ($f in 'estate\test_estate_a.sql', 'estate\test_loan_b.sql', 'test_cross_c.sql') { Set-Content (Join-Path $sel $f) '-- x' }
function Get-SelError([string[]]$F) { try { [void](Resolve-DbTestFiles -TestDir $sel -Filter $F); '' } catch { "$($_.Exception.Message)" } }
$got = @(Resolve-DbTestFiles -TestDir $sel -Filter 'test_*.sql')
Check 'Auswahl: Standard-Muster trifft alle Dateien' ($got.Count -eq 3) "$($got.Count)"
$got = @(Resolve-DbTestFiles -TestDir $sel -Filter '*loan*,*estate*')
Check 'Auswahl: zwei Muster = Vereinigung, Ordner estate kein Treffer' ($got.Count -eq 2 -and -not @($got | Where-Object { $_.PSIsContainer }).Count) "$($got.Name -join ',')"
$got = @(Resolve-DbTestFiles -TestDir $sel -Filter @('*loan*', 'test_loan*'))
Check 'Auswahl: doppelter Treffer zaehlt einmal' ($got.Count -eq 1) "$($got.Count)"
$e = Get-SelError 'test_nope*'
Check 'Auswahl: Muster ohne Treffer wirft mit dem Muster' ($e -match "Filter 'test_nope\*' trifft keine Test-Datei") $e
$e = Get-SelError '*loan*,*tippfehler*'
Check 'Auswahl: ein Muster der Liste ohne Treffer wirft' ($e -match "'\*tippfehler\*'") $e
$e = Get-SelError ' , '
Check 'Auswahl: leerer Filter wirft' ($e -match 'leer') $e
Remove-Item $sel -Recurse -Force

# Verstelltes Datum (db_test -Date): die Schluesselwoerter meinen den naechsten Tag nach heute, ueber Monats- und Jahreswechsel.
function Get-Day([string]$Name, [string]$Today) {
    $t = [datetime]::ParseExact($Today, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
    try { (Resolve-DbTestDate -Name $Name -Today $t).ToString('yyyy-MM-dd') } catch { "Fehler: $($_.Exception.Message)" }
}
foreach ($c in @(
        @('first', '2026-12-01', '2027-01-01'), @('first', '2026-06-30', '2026-07-01'), @('first', '2027-01-31', '2027-02-01')
        @('mid', '2026-06-14', '2026-06-15'), @('mid', '2026-06-15', '2026-07-15'), @('mid', '2026-12-16', '2027-01-15')
        @('month_end', '2026-06-29', '2026-06-30'), @('month_end', '2026-06-30', '2026-07-31'), @('month_end', '2027-01-31', '2027-02-28')
        @('month_end', '2028-02-01', '2028-02-29'), @('month_end', '2026-11-29', '2026-11-30')
        # Der 31.12. gehoert year_end: month_end nimmt den naechsten anderen Monatsletzten.
        @('month_end', '2026-11-30', '2027-01-31'), @('month_end', '2026-12-01', '2027-01-31'), @('month_end', '2026-12-31', '2027-01-31')
        @('year_end', '2026-01-01', '2026-12-31'), @('year_end', '2026-12-30', '2026-12-31'), @('year_end', '2026-12-31', '2027-12-31')
        @('2027-03-28', '2026-06-01', '2027-03-28'), @('2025-02-28', '2026-06-01', '2025-02-28'))) {
    $got = Get-Day $c[0] $c[1]
    Check "Datum $($c[0]) am $($c[1]) = $($c[2])" ($got -eq $c[2]) $got
}
foreach ($bad in 'morgen', '2027-13-01', '2027-02-30', '31.12.2027') {
    $got = Get-Day $bad '2026-06-01'
    Check "Datum '$bad' wird abgelehnt und nennt die erlaubten Werte" ($got -match '^Fehler: .*month_end') $got
}
# Versatz fuer libfaketime: Sekunden bis 12:00 UTC des Zieltags, mit Vorzeichen (ohne waere es eine feste Uhrzeit).
$now = [DateTimeOffset]::new(2026, 6, 1, 11, 0, 0, [TimeSpan]::Zero)
Check 'Versatz in die Zukunft' ((Get-DbTestFakeOffset -Date ([datetime]'2026-06-02') -Now $now) -eq '+90000') (Get-DbTestFakeOffset -Date ([datetime]'2026-06-02') -Now $now)
Check 'Versatz in die Vergangenheit' ((Get-DbTestFakeOffset -Date ([datetime]'2026-05-31') -Now $now) -eq '-82800') (Get-DbTestFakeOffset -Date ([datetime]'2026-05-31') -Now $now)
# Name des Test-Abbilds aus seinem Inhalt: gleich bei CRLF/LF, neu bei geaenderter Datei oder neuem Basis-Pin.
$img = Join-Path ([System.IO.Path]::GetTempPath()) ('dbtimg_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory (Join-Path $img 'tests\util'), (Join-Path $img 'provisioning\compose') -Force | Out-Null
$pin = 'postgres:17@sha256:' + ('a' * 64)
function Get-Img([string]$Docker, [string]$Pin) {
    [System.IO.File]::WriteAllText((Join-Path $img 'tests\util\faketime.Dockerfile'), $Docker)
    [System.IO.File]::WriteAllText((Join-Path $img 'provisioning\compose\compose.yml'), "x-images:`n  postgres: &img_postgres $Pin`n")
    Get-DbTestFaketimeImage -RepoRoot $img
}
$a = Get-Img "FROM x`nRUN y`n" $pin
Check 'Abbild: Basis ist der postgres-Pin des Verbunds' ($a.Base -eq $pin) "$($a.Base)"
Check 'Abbild: Tag aus dem Inhalt' ($a.Tag -match '^src-[0-9a-f]{12}$') "$($a.Tag)"
Check 'Abbild: CRLF = LF' ((Get-Img "FROM x`r`nRUN y`r`n" $pin).Tag -eq $a.Tag) ''
Check 'Abbild: geaenderte Datei = neuer Tag' ((Get-Img "FROM x`nRUN z`n" $pin).Tag -ne $a.Tag) ''
Check 'Abbild: neuer Basis-Pin = neuer Tag' ((Get-Img "FROM x`nRUN y`n" ('postgres:17@sha256:' + ('b' * 64))).Tag -ne $a.Tag) ''
Remove-Item $img -Recurse -Force
$real = try { Get-DbTestFaketimeImage -RepoRoot (Join-Path $PSScriptRoot '..\..') } catch { $null }
Check 'Abbild: im echten Baum aufloesbar' ($real -and $real.Base -match '^postgres:17@sha256:[0-9a-f]{64}$') "$($real.Base)"

# Ende zu Ende: db_test endet vor dem Container mit Exit 1 (kein Docker noetig). Eigener Container-Name und Sperr-Ordner: ein
# paralleler echter Lauf auf der Test-DB des Aufrufers haelt sonst deren Sperre.
$dbt = Join-Path $PSScriptRoot '..\db_test.ps1'
$keep = @{ C = $env:DBTEST_CONTAINER; D = $env:TEST_CONTAINER_LOCK_DIR }
$lockDir = Join-Path ([System.IO.Path]::GetTempPath()) ('dbtsel_lock_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    $env:DBTEST_CONTAINER = 'dbtsel-' + $PID; $env:TEST_CONTAINER_LOCK_DIR = $lockDir
    $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File $dbt -Filter 'test_gibt_es_nicht_*' *>&1 | Out-String
    $code = $LASTEXITCODE
} finally { $env:DBTEST_CONTAINER = $keep.C; $env:TEST_CONTAINER_LOCK_DIR = $keep.D; Remove-Item $lockDir -Recurse -Force -ErrorAction SilentlyContinue }
Check 'db_test: Filter ohne Treffer = Exit 1 mit Meldung' ($code -eq 1 -and $out -match "Filter 'test_gibt_es_nicht_\*' trifft keine Test-Datei") "exit=$code"

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
