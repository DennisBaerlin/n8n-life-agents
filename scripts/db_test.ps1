#Requires -Version 5.1
# DB Smoke Tests (Daten-Korrektheit: fn_*-Writes, Resolve/Verify, Hard-Guarantee-CHECKs/Trigger, View-Smoke).
# Fuehrt alle tests\db\**\test_*.sql (rekursiv, ein Unterordner je Paket + cross) gegen eine ephemere,
# hermetische Docker-Test-DB aus: bootstrap_test_db.ps1 faehrt den Wegwerf-Container hoch und baut das
# Schema aus den packages/*/db-Quellen (hash-gegated).
# Jede SQL-Datei laeuft in BEGIN/DO-Block/ROLLBACK, kein Residual-State.
#
# Default = Batch-Modus, parallel: je Worker eine psql-Session auf einer eigenen Kopie der Test-DB im selben Container (Driver-File aus
# \warn-Markern + \i + Guard-ROLLBACK/RESET); die Dateien kommen aus einer Warteschlange, die schwersten zuerst (Gewichte = gemessene
# Sekunden des letzten vollen Laufs, .local/db_test_weights.json). Zahl der Worker: -Workers > Einstellung (scripts/dev/test_capacity.ps1)
# > abgeleitet aus Kernen und Speicher von Docker. Bausteine und Isolation: scripts/lib/db_test_parallel.ps1.
# Mechanik-Invarianten:
#   - Marker via \warn (stderr), nicht \echo: psql-stdout ist im Pipe-Modus block-gepuffert,
#     ERROR: geht auf stderr -> nur im selben Stream ist die Marker<->ERROR-Ordnung garantiert.
#   - ON_ERROR_STOP muss aus sein: es wirkt session-weit ueber alle \i und wuerde beim ersten
#     FAIL die ganze Kette beenden. Pass/Fail kommt komplett aus dem stderr-Parsing.
#   - Guard "ROLLBACK; RESET ALL;" nach jedem \i faengt vergessene/aborted Transaktionen +
#     Session-State-Leakage; sein "WARNING: there is no transaction in progress" ist normal.
# FAIL je Test = >=1 "ERROR:"-Zeile zwischen seinen Markern (RAISE EXCEPTION -> ERROR).
#
# Usage:
#   .\scripts\db_test.ps1                        # alle Tests (Batch, Worker automatisch)
#   .\scripts\db_test.ps1 -Workers 1             # eine Session (wie frueher)
#   .\scripts\db_test.ps1 -CrossCheck            # Gegenprobe: parallel und mit einem Worker, jede Abweichung im Urteil zaehlt als Fehler
#   .\scripts\db_test.ps1 -Filter "*transfer*"   # nur Matching-Tests (mehrere: "*transfer*,*reconcile*")
#   .\scripts\db_test.ps1 -Verbose               # NOTICE-Messages (PASS-Details) anzeigen
#   .\scripts\db_test.ps1 -Sequential            # 1 psql-Spawn je Datei (Debug)
#   .\scripts\db_test.ps1 -Reset                 # Test-Container + DB verwerfen und frisch bauen
#   .\scripts\db_test.ps1 -Date first            # Server-Uhr verstellt: first | mid | month_end | year_end | yyyy-MM-dd
#
# -Date: die Dateien laufen unveraendert, der Server meldet aber diesen Tag ab 12:00 UTC (first = naechster 1., mid = naechster 15.,
# month_end = naechster Monatsletzter ausser dem 31.12., year_end = naechster 31.12.). Der GitHub-Job db faehrt alle vier zusaetzlich
# zum heutigen Tag, damit Kalender-Fehler vor dem Datum auffallen. Verstellt wird nur die Server-Uhr (libfaketime,
# bootstrap_test_db.ps1 -FakeDate): now() ueberschreiben oder eine Zeit-Funktion im Produktcode liesse CURRENT_DATE und DEFAULTs echt.
# Nach einem regulaer beendeten Lauf wird der verstellte Container entfernt; nach einem Abbruch bleibt er bis zum naechsten
# bootstrap ohne -FakeDate. Zum Nachsehen in der Datenbank: bootstrap_test_db.ps1 -FakeDate.
#
# Vorbedingung: Docker (Desktop) laeuft (die Test-DB ist ein Wegwerf-Container), psql im PATH oder unter
# C:\Program Files\PostgreSQL\17\bin. Eigener Container/Port je Worktree: $env:DBTEST_CONTAINER / $env:DBTEST_PG_PORT.
# Bricht mit throw ab, solange ein anderer Lauf dieselbe Test-DB haelt (Sperre je Container, scripts/lib/container_lock.ps1).
# Exit-Code = Anzahl fehlgeschlagener Tests plus Abweichungen der Gegenprobe (0 = alle gruen, >0 = CI-Fehler).
param(
    [string[]]$Filter = @('test_*.sql'),
    [switch]$Verbose,
    [switch]$Sequential,
    [switch]$Reset,
    [int]$Workers = 0,
    [switch]$CrossCheck,
    [string]$Date = ''
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
. (Join-Path $PSScriptRoot 'lib\db_test_parallel.ps1')
. (Join-Path $PSScriptRoot 'lib\test_capacity.ps1')   # Get-DbTestWorkerSetting, Get-DockerResources
. (Join-Path $PSScriptRoot 'lib\test_common.ps1')   # Invoke-Native

# Die Test-DB kommt aus bootstrap_test_db.ps1 (hash-gegated, -Reset erzwingt Neubau); db_test liest
# keine Prod-PG_*-Keys (struktureller Schutz gegen Prod-Kontamination).
# Volle Laeufe laufen auf GitHub (scripts/lib/local_runs.ps1); lokal nur -Filter, vor dem ersten Container.
. (Join-Path $PSScriptRoot 'lib\local_runs.ps1')
if ((@($Filter) -join ',') -eq 'test_*.sql' -or $CrossCheck) { Assert-LocalFullRunAllowed -What 'db_test ueber alle Dateien' }

# Kollisionsschutz: ein zweiter Lauf auf derselben Test-DB (paralleler git push mit Pre-Push-db_test, run_free_gates) baute die
# DB unter dem ersten neu. Die Sperre gilt bis zum Ende dieses Prozesses; Kind-Laeufe derselben Kette nutzen sie mit.
. (Join-Path $PSScriptRoot 'lib\container_lock.ps1')
Enter-TestContainerLock $(if ($env:DBTEST_CONTAINER) { $env:DBTEST_CONTAINER } else { 'lifeagents-dbtest' }) -Purpose 'db_test.ps1'

# Dateiauswahl nach der Sperre (container_lock_test prueft sie mit einem Filter ohne Treffer), vor dem Container: ein Filter
# ohne Treffer endet mit Exit 1.
$testDir = Join-Path $RepoRoot 'tests\db'
if (-not (Test-Path $testDir)) { throw "Test-Verzeichnis nicht gefunden: $testDir" }
try { $tests = @(Resolve-DbTestFiles -TestDir $testDir -Filter $Filter) }
catch { Write-Host "db_test: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }

$bootstrapArgs = @{}
if ($Reset) { $bootstrapArgs['Reset'] = $true }
$fakeDay = ''
if ($Date) {
    try { $fakeDay = (Resolve-DbTestDate -Name $Date -Today ([datetime]::UtcNow.Date)).ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
    catch { Write-Host "db_test: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
    $bootstrapArgs['FakeDate'] = $fakeDay
}
$dayNote = if ($fakeDay) { ", Datum der Datenbank $fakeDay (verstellt)" } else { '' }
& "$PSScriptRoot\bootstrap_test_db.ps1" @bootstrapArgs

$PG_HOST     = if ($env:DBTEST_PG_HOST)     { $env:DBTEST_PG_HOST }     else { '127.0.0.1' }
$PG_PORT     = if ($env:DBTEST_PG_PORT)     { $env:DBTEST_PG_PORT }     else { '55432' }
$PG_USER     = if ($env:DBTEST_PG_USER)     { $env:DBTEST_PG_USER }     else { 'postgres' }
$PG_DATABASE = if ($env:DBTEST_PG_DATABASE) { $env:DBTEST_PG_DATABASE } else { 'lifeagents_dbtest' }
$PG_PASSWORD = ''

if (-not (Get-Command psql -ErrorAction SilentlyContinue)) {
    $pgBin = 'C:\Program Files\PostgreSQL\17\bin'
    if (Test-Path "$pgBin\psql.exe") { $env:PATH = "$pgBin;$env:PATH" }
    else { throw "psql.exe nicht gefunden ($pgBin)." }
}

$env:PGHOST           = $PG_HOST
$env:PGPORT           = $PG_PORT
$env:PGUSER           = $PG_USER
$env:PGPASSWORD       = $PG_PASSWORD
$env:PGDATABASE       = $PG_DATABASE
$env:PGCLIENTENCODING = 'UTF8'


# Report-Key = Relativpfad zu tests\db (Forward-Slash, ohne .sql), nicht BaseName: gleichnamige Dateien in
# verschiedenen Paket-Ordnern wuerden ihre Marker-Bloecke lautlos ineinander maskieren.
function Get-TestKey([System.IO.FileInfo]$File) {
    $rel = $File.FullName.Substring($testDir.Length).TrimStart('\', '/')
    return ($rel -replace '\.sql$', '').Replace('\', '/')
}

$fullRun = (@($Filter) -join ',') -eq 'test_*.sql'
$workerCount = 1
if (-not $Sequential) {
    $setting = if ($Workers -gt 0) { $Workers } else { Get-DbTestWorkerSetting }
    $d = Get-DockerResources
    $workerCount = Get-DbTestWorkerCount -Setting $setting -Cpu $d.Cpu -MemBytes $d.MemBytes -Tests $tests.Count
}

# Je Worker eine Kopie der gebauten Test-DB (<db>_w<n>, CREATE DATABASE ... TEMPLATE). Eine Kopie mit demselben Bau-Vermerk wie
# die Vorlage bleibt stehen (die Tests rollen alles zurueck, wie bei der Vorlage selbst); sonst neu kopieren. Worker 1 ist die
# Vorlage selbst: ein Lauf mit einem Worker legt nichts an.
function Initialize-WorkerDatabases([int]$Count) {
    $names = @($PG_DATABASE)
    if ($Count -le 1) { return $names }
    $q = { param($sql) Invoke-Native psql @('--no-psqlrc', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1', '-tAc', $sql) }
    $mark = ((& $q "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname='$PG_DATABASE'").Output -join '').Trim()
    for ($i = 2; $i -le $Count; $i++) {
        $n = "${PG_DATABASE}_w$i"
        $have = ((& $q "SELECT shobj_description(oid, 'pg_database') FROM pg_database WHERE datname='$n'").Output -join '').Trim()
        if (-not $mark -or $have -cne $mark) {
            $r = & $q "DROP DATABASE IF EXISTS $n WITH (FORCE)"
            if ($r.Code -ne 0) { throw "Worker-DB $n liess sich nicht entfernen: $($r.Output -join "`n")" }
            # Die Vorlage darf keine offene Verbindung haben (CREATE DATABASE ... TEMPLATE verlangt das).
            # Kodierung ausdruecklich wie die Vorlage (bootstrap_test_db.ps1): weicht die Vorlage je ab, scheitert CREATE, statt still anders zu kodieren.
            $r = & $q "CREATE DATABASE $n TEMPLATE $PG_DATABASE ENCODING 'UTF8' LOCALE 'C.UTF-8'"
            if ($r.Code -ne 0) { throw "Worker-DB $n liess sich nicht aus $PG_DATABASE kopieren: $($r.Output -join "`n")" }
            if ($mark) { [void](& $q "COMMENT ON DATABASE $n IS '$mark'") }
        }
        $names += $n
    }
    return $names
}

Write-Host ""
$mode = if ($Sequential) { 'sequentiell' } elseif ($workerCount -gt 1) { "Batch, $workerCount Sessions parallel" } else { 'Batch, 1 Session' }
Write-Host "DB Smoke Tests — $($tests.Count) Datei(en) gegen $PG_DATABASE@${PG_HOST}:$PG_PORT (Docker, $mode)$dayNote"
Write-Host ("-" * 60)

$sw       = [System.Diagnostics.Stopwatch]::StartNew()
$passed   = 0
$failed   = 0

if (-not $Sequential) {
    # Batch-Modus: je Worker eine psql-Session auf einer eigenen Datenbank, die Teile kommen aus einer Warteschlange.
    $items = @(foreach ($t in $tests) { [pscustomobject]@{ Key = (Get-TestKey $t); Path = $t.FullName; Bytes = $t.Length } })
    $weightFile = Join-Path $RepoRoot '.local\db_test_weights.json'
    $measured = @{}
    if (Test-Path $weightFile) {
        try {
            $o = [System.IO.File]::ReadAllText($weightFile, $Utf8NoBom) | ConvertFrom-Json
            foreach ($p in $o.PSObject.Properties) { $measured[$p.Name] = [double]$p.Value }
        } catch { Write-Host "  (Gewichte in $weightFile unlesbar - Verteilung nach Dateigroesse)" -ForegroundColor Yellow }
    }
    $weights = Get-DbTestWeights -Tests $items -Measured $measured

    # Ein Durchlauf aller $items mit $Count Workern -> Urteil je Key (Hashtable Key -> Verdict) und Sekunden je Key.
    function Invoke-DbTestBatch([int]$Count) {
        $chunks = @(Split-DbTestChunks -Tests $items -Weights $weights -Workers $Count)
        $dbs = @(Initialize-WorkerDatabases $Count)
        $tmpBase = Join-Path $env:TEMP "db_test_${PID}_$Count"
        $parsedAll = New-Object System.Collections.Generic.List[object]
        $exitOf = @{}
        $running = @{}   # Worker-Index -> @{ Proc; Err; Keys }
        $next = 0
        try {
            while ($next -lt $chunks.Count -or $running.Count) {
                for ($w = 0; $w -lt $dbs.Count -and $next -lt $chunks.Count; $w++) {
                    if ($running.ContainsKey($w)) { continue }
                    $i = $next; $next++
                    $driverPath = "${tmpBase}_$i.sql"; $outPath = "${tmpBase}_$i.out"; $errPath = "${tmpBase}_$i.err"
                    [System.IO.File]::WriteAllLines($driverPath, (New-DbTestDriverLines -Tests $chunks[$i]))
                    # Kein ON_ERROR_STOP (s. Kopf). Redirect ueber die Shell: stdout/stderr je eigene Datei -> garantierte Zeilen-Ordnung
                    # im stderr-Stream, kein PS-5.1-NativeCommandError-Quirk. $IsLinux gibt es in PS 5.1 nicht ($null).
                    $psqlCmd = "psql --no-psqlrc -P pager=off --no-align -t -q -d $($dbs[$w]) -f `"$driverPath`" >`"$outPath`" 2>`"$errPath`""
                    # Linux: Argumente einzeln (ArgumentList, nur pwsh 7) -- .NET zerlegt den Arguments-Text nach Windows-Regeln, ein
                    # '...' um den Befehl kaeme bei sh zerstueckelt an.
                    if ($IsLinux) { $psi = New-Object System.Diagnostics.ProcessStartInfo('sh'); $psi.ArgumentList.Add('-c'); $psi.ArgumentList.Add($psqlCmd) }
                    else { $psi = New-Object System.Diagnostics.ProcessStartInfo('cmd.exe', "/c `"$psqlCmd`"") }
                    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                    $running[$w] = @{ Proc = [System.Diagnostics.Process]::Start($psi); Err = $errPath; Keys = @($chunks[$i] | ForEach-Object { $_.Key }) }
                }
                foreach ($w in @($running.Keys)) {
                    $r = $running[$w]
                    if (-not $r.Proc.WaitForExit(100)) { continue }
                    $code = $r.Proc.ExitCode
                    $errLines = if (Test-Path $r.Err) { [System.IO.File]::ReadAllLines($r.Err) } else { @() }
                    $parsed = ConvertFrom-DbTestStderr -Lines $errLines
                    if ($parsed.Blocks.Count -eq 0) {
                        # kein Marker: psql kam nicht bis zum Driver (Verbindung o. ae.)
                        $errLines | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
                        throw "psql-Batch auf $($dbs[$w]) lieferte keine Test-Marker (Exit $code) - Verbindung/Driver pruefen."
                    }
                    foreach ($k in $r.Keys) { $exitOf[$k] = $code }
                    $parsedAll.Add($parsed)
                    $running.Remove($w)
                }
            }
        } finally {
            foreach ($r in $running.Values) { try { $r.Proc.Kill() } catch { $null = $_ } }
            Remove-Item -Path "${tmpBase}_*" -Force -ErrorAction SilentlyContinue
        }
        # Zusammenfuehren: jeder Key liegt in genau einem Teil.
        $merged = [pscustomobject]@{ Blocks = @{}; Ended = @{}; Seconds = @{} }
        foreach ($p in $parsedAll) {
            foreach ($k in $p.Blocks.Keys) { $merged.Blocks[$k] = $p.Blocks[$k] }
            foreach ($k in $p.Ended.Keys) { $merged.Ended[$k] = $p.Ended[$k] }
            foreach ($k in $p.Seconds.Keys) { $merged.Seconds[$k] = $p.Seconds[$k] }
        }
        $verdicts = @{}
        foreach ($it in $items) { $verdicts[$it.Key] = Get-DbTestVerdict -Key $it.Key -Parsed $merged -ExitCode ([int]$exitOf[$it.Key]) }
        return [pscustomobject]@{ Verdicts = $verdicts; Seconds = $merged.Seconds }
    }

    $run = Invoke-DbTestBatch $workerCount
    foreach ($it in $items) {
        $v = $run.Verdicts[$it.Key]
        if ($v.Pass) {
            $passed++
            Write-Host "  [PASS] $($it.Key)"
            if ($Verbose) { $v.Detail | ForEach-Object { Write-Host "         $_" } }
        } else {
            $failed++
            Write-Host "  [FAIL] $($it.Key)" -ForegroundColor Red
            $v.Detail | ForEach-Object { Write-Host "         $_" -ForegroundColor Red }
        }
    }
    # Gegenprobe: dieselben Dateien mit einem Worker (eine Session, Vorlage selbst); jede Abweichung im Urteil zaehlt als Fehler.
    if ($CrossCheck) {
        $other = if ($workerCount -gt 1) { 1 } else { [math]::Max(2, (Get-DbTestWorkerCount -Cpu (Get-DockerResources).Cpu -MemBytes (Get-DockerResources).MemBytes)) }
        Write-Host ("-" * 60)
        Write-Host "Gegenprobe mit $other Worker(n) ..."
        $cmp = Invoke-DbTestBatch $other
        $diff = @($items | Where-Object { $run.Verdicts[$_.Key].Pass -ne $cmp.Verdicts[$_.Key].Pass })
        foreach ($it in $diff) {
            Write-Host ("  [ABWEICHUNG] {0}: {1} Worker {2}, {3} Worker {4}" -f $it.Key, $workerCount, $(if ($run.Verdicts[$it.Key].Pass) { 'PASS' } else { 'FAIL' }),
                $other, $(if ($cmp.Verdicts[$it.Key].Pass) { 'PASS' } else { 'FAIL' })) -ForegroundColor Red
        }
        Write-Host "Gegenprobe: $($diff.Count) Abweichung(en) bei $($items.Count) Dateien." -ForegroundColor $(if ($diff.Count) { 'Red' } else { 'Green' })
        $failed += $diff.Count
    }
    # Gewichte nur aus einem vollen Lauf fortschreiben (ein Filter-Lauf misst unter anderer Last); fehlende Keys fallen weg.
    if ($fullRun -and $run.Seconds.Count) {
        $out = [ordered]@{}
        foreach ($k in ($run.Seconds.Keys | Sort-Object)) { $out[$k] = [math]::Round($run.Seconds[$k], 3) }
        try {
            New-Item -ItemType Directory -Force -Path (Split-Path $weightFile) | Out-Null
            [System.IO.File]::WriteAllText($weightFile, ($out | ConvertTo-Json), $Utf8NoBom)
        } catch { Write-Host "  (Gewichte nicht gespeichert: $($_.Exception.Message))" -ForegroundColor Yellow }
    }
} else {
    # Sequentieller Modus (Debug-Fallback): 1 psql-Spawn je Datei
    foreach ($test in $tests) {
        $name = Get-TestKey $test

        $psqlArgs = @(
            '--no-psqlrc'
            '-v', 'ON_ERROR_STOP=1'
            '-P', 'pager=off'
            '--no-align', '-t'
            '-f', $test.FullName
        )
        if (-not $Verbose) { $psqlArgs += '-q' }

        # psql schreibt RAISE NOTICE/EXCEPTION auf stderr. 2>&1 wuerde unter $ErrorActionPreference='Stop'
        # jede stderr-Zeile als terminierenden NativeCommandError werfen (PS-5.1-Quirk) -> lokal 'Continue'.
        # Pass/Fail kommt allein aus $LASTEXITCODE (ON_ERROR_STOP=1).
        $prevEAP = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $output = & psql @psqlArgs 2>&1
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = $prevEAP

        if ($exitCode -eq 0) {
            $passed++
            $noticeLines = ($output | Where-Object { $_ -match 'PASS' }) -join "`n"
            if ($Verbose -and $noticeLines) {
                Write-Host "  [PASS] $name"
                $noticeLines -split "`n" | Where-Object { $_ } | ForEach-Object { Write-Host "         $_" }
            } else {
                Write-Host "  [PASS] $name"
            }
        } else {
            $failed++
            Write-Host "  [FAIL] $name" -ForegroundColor Red
            $output | Where-Object { $_ } | ForEach-Object { Write-Host "         $_" -ForegroundColor Red }
        }
    }
}

$sw.Stop()
Write-Host ("-" * 60)
$color = if ($failed -eq 0) { 'Green' } else { 'Red' }
$secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
Write-Host "$passed/$($tests.Count) Tests bestanden, $failed fehlgeschlagen ($($tests.Count) Tests, ${secs}s)$dayNote." -ForegroundColor $color
Write-Host ""

# Nach regulaerem Ende weg mit der verstellten Uhr: db_apply und Vorschau-Skripte verbinden sich direkt mit diesem Container.
if ($fakeDay) { & "$PSScriptRoot\bootstrap_test_db.ps1" -Down }

exit $failed
