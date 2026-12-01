#Requires -Version 5.1
# Reine Bausteine fuer db_test.ps1 (ohne Docker/psql; Test: scripts/dev/db_test_parallel_test.ps1): Driver-Zeilen, Auswertung
# der stderr-Marker, Gewichte und Verteilung der Dateien auf Teile, Zahl der Worker, Auswahl der Dateien zum Filter, verstelltes
# Datum (Tag, Versatz, Name des Test-Abbilds).
#
# Parallel-Modell: jeder Worker hat eine eigene Datenbank im selben Postgres-Container (Kopie der gebauten Test-DB per
# CREATE DATABASE ... TEMPLATE). Daten einer Datenbank sieht keine andere Session einer anderen Datenbank; gemeinsam sind nur
# die Objekte des ganzen Clusters (Rollen, pg_database). Ein Test, der Rollen anlegt, wartet darum hoechstens auf einen
# anderen (Sperre bis zu dessen ROLLBACK), sieht aber nie dessen Daten.

# Driver einer psql-Session: je Test Zeitstempel + BEGIN-Marker, \i, Guard, Zeitstempel + END-Marker. Marker via \warn (stderr):
# nur im selben Stream wie ERROR ist die Reihenfolge garantiert (db_test.ps1 Kopf). Der Zeitstempel kommt per \gset aus dem
# Server; scheitert die Abfrage, fehlt er nur (die Zeile liegt ausserhalb jedes Blocks und zaehlt nicht als FAIL).
function New-DbTestDriverLines {
    param([Parameter(Mandatory)]$Tests)   # Objekte mit Key, Path
    $now = 'SELECT extract(epoch FROM clock_timestamp()) AS dbt_t \gset'
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($t in @($Tests)) {
        $lines.Add($now)
        $lines.Add("\warn === BEGIN $($t.Key) @:dbt_t ===")
        $lines.Add("\i $($t.Path.Replace('\', '/'))")   # psql \i will Forward-Slashes
        $lines.Add('ROLLBACK;')                         # Guard: aborted/vergessene Transaktion raeumen
        $lines.Add('RESET ALL;')                        # Guard: Session-GUC-Leakage zwischen Tests
        $lines.Add($now)
        $lines.Add("\warn === END $($t.Key) @:dbt_t ===")
    }
    return , $lines.ToArray()
}

# stderr einer Session -> je Test-Key Zeilen, END gesehen, Sekunden (aus den Zeitstempeln, sonst $null).
function ConvertFrom-DbTestStderr {
    param([string[]]$Lines = @())
    $blocks = @{}; $ended = @{}; $seconds = @{}; $start = @{}
    $current = $null
    foreach ($line in $Lines) {
        if ($line -match '^=== BEGIN (\S+)(?: @([0-9.]+))?.*===$') {
            $current = $Matches[1]
            $blocks[$current] = New-Object System.Collections.Generic.List[string]
            if ($Matches[2]) { $start[$current] = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture) }
        } elseif ($line -match '^=== END (\S+)(?: @([0-9.]+))?.*===$') {
            $k = $Matches[1]
            $ended[$k] = $true
            if ($Matches[2] -and $start.ContainsKey($k)) {
                $seconds[$k] = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture) - $start[$k]
            }
            $current = $null
        } elseif ($null -ne $current) {
            $blocks[$current].Add($line)
        }
    }
    return [pscustomobject]@{ Blocks = $blocks; Ended = $ended; Seconds = $seconds }
}

# Urteil je Test aus dem Block: PASS / FAIL mit Grund. ERROR als Severity-Token ankern: Zeilenstart oder nach
# "psql:<datei>:<zeile>: " (\i-Praefix); ein "ERROR:" mitten in einer NOTICE-Message zaehlt nicht als FAIL.
function Get-DbTestVerdict {
    param([Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)]$Parsed, [int]$ExitCode = 0)
    $lines = $Parsed.Blocks[$Key]
    if ($null -eq $lines) {
        return [pscustomobject]@{ Key = $Key; Pass = $false; Detail = @("(kein Marker-Block - psql-Session endete vorzeitig, Exit $ExitCode)") }
    }
    if (-not $Parsed.Ended[$Key]) {
        return [pscustomobject]@{ Key = $Key; Pass = $false
            Detail = @("(END-Marker fehlt - psql-Session starb in diesem Test, Exit $ExitCode)") + @($lines | Select-Object -Last 3) }
    }
    $errorHits = @($lines | Where-Object { $_ -match '^(?:psql:.*:\d+: +)?ERROR:' })
    if ($errorHits.Count -eq 0) {
        return [pscustomobject]@{ Key = $Key; Pass = $true; Detail = @($lines | Where-Object { $_ -match 'PASS' }) }
    }
    return [pscustomobject]@{ Key = $Key; Pass = $false; Detail = @($lines | Where-Object { $_ -match 'ERROR:|DETAIL:|CONTEXT:|HINT:|FAIL' }) }
}

# Gewicht je Test: gemessene Sekunden aus dem letzten vollen Lauf; unbekannte Dateien bekommen den Median der bekannten. Ohne
# Messung (frischer Clone, CI) zaehlt die Dateigroesse - nur das Verhaeltnis zaehlt fuer die Verteilung.
function Get-DbTestWeights {
    param([Parameter(Mandatory)]$Tests, [hashtable]$Measured = @{})   # Tests: Key, Bytes
    $known = @($Tests | Where-Object { $Measured.ContainsKey($_.Key) } | ForEach-Object { [double]$Measured[$_.Key] } | Sort-Object)
    $w = @{}
    if ($known.Count -eq 0) {
        foreach ($t in @($Tests)) { $w[$t.Key] = [double][math]::Max(1, $t.Bytes) }
        return $w
    }
    $median = $known[[int][math]::Floor(($known.Count - 1) / 2)]
    foreach ($t in @($Tests)) { $w[$t.Key] = if ($Measured.ContainsKey($t.Key)) { [double]$Measured[$t.Key] } else { $median } }
    return $w
}

# Teile fuer die Warteschlange: schwerste Dateien zuerst, jeder Teil bis etwa Gesamt/(Worker*PerWorker). Die Worker holen sich den
# naechsten Teil, sobald einer frei wird; die schweren Einzel-Dateien laufen so am Anfang, die kleinen fuellen am Ende die Luecken.
function Split-DbTestChunks {
    param([Parameter(Mandatory)]$Tests, [Parameter(Mandatory)][hashtable]$Weights, [int]$Workers = 1, [int]$PerWorker = 4)
    $all = @($Tests)
    if ($Workers -le 1 -or $all.Count -le 1) { $one = New-Object object[] 1; $one[0] = $all; return $one }
    $total = 0.0; foreach ($t in $all) { $total += $Weights[$t.Key] }
    $target = $total / ($Workers * $PerWorker)
    # Gleiche Gewichte: nach Key, damit die Verteilung bei gleichem Stand gleich ausfaellt.
    $sorted = @($all | Sort-Object @{ Expression = { $Weights[$_.Key] }; Descending = $true }, @{ Expression = { $_.Key } })
    $chunks = New-Object System.Collections.Generic.List[object]
    $cur = New-Object System.Collections.Generic.List[object]; $sum = 0.0
    foreach ($t in $sorted) {
        $cur.Add($t); $sum += $Weights[$t.Key]
        if ($sum -ge $target) { $chunks.Add($cur.ToArray()); $cur = New-Object System.Collections.Generic.List[object]; $sum = 0.0 }
    }
    if ($cur.Count) { $chunks.Add($cur.ToArray()) }
    return $chunks.ToArray()   # Aufrufer sammelt mit @(): ein Element je Teil
}

# Zahl der Worker: Einstellung (Parameter > $env:DBTEST_WORKERS) gewinnt; sonst aus den Kernen und dem Speicher, den Docker sieht.
# Je Worker eine Kopie der Test-DB plus ein Backend (~$PerWorkerMb); die Haelfte der Kerne bleibt fuer die uebrigen Hooks des Pushes.
# Nie mehr Worker als Teile mit je mindestens $MinTestsPerWorker Dateien (das Anlegen der Kopien kostet mehr als es spart).
function Get-DbTestWorkerCount {
    param([int]$Setting = 0, [int]$Cpu = 1, [long]$MemBytes = 0, [int]$Tests = 0, [int]$PerWorkerMb = 256, [int]$MaxAuto = 8, [int]$MinTestsPerWorker = 20)
    if ($Setting -gt 0) { $n = $Setting }
    else {
        $n = [math]::Max(1, [math]::Floor($Cpu / 2))
        if ($MemBytes -gt 0) { $n = [math]::Min($n, [math]::Max(1, [math]::Floor(($MemBytes / 1MB) / 4 / $PerWorkerMb))) }
        $n = [math]::Min($n, $MaxAuto)
    }
    if ($Tests -gt 0) { $n = [math]::Min($n, [math]::Max(1, [math]::Floor($Tests / $MinTestsPerWorker))) }
    return [int]$n
}

# db_test -Date: Schluesselwort oder yyyy-MM-dd -> Tag, den die Test-DB meldet. Die Schluesselwoerter meinen den naechsten solchen
# Tag nach -Today (heute selbst deckt der Lauf ohne -Date): relativ statt fest, weil feste Tage veralten und die Tests dann an
# ihren eigenen Jahreszahlen scheiterten. month_end laesst den 31.12. aus, den year_end abdeckt.
function Resolve-DbTestDate {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][datetime]$Today)
    $t = $Today.Date
    $monthStart = New-Object datetime($t.Year, $t.Month, 1)
    switch ($Name) {
        'first' { return $monthStart.AddMonths(1) }
        'mid' { $d = $monthStart.AddDays(14); if ($d -le $t) { $d = $d.AddMonths(1) }; return $d }
        'month_end' {
            $i = 1
            do { $d = $monthStart.AddMonths($i).AddDays(-1); $i++ } while ($d -le $t -or $d.Month -eq 12)
            return $d
        }
        'year_end' { $d = New-Object datetime($t.Year, 12, 31); if ($d -le $t) { $d = $d.AddYears(1) }; return $d }
    }
    $d = [datetime]::MinValue
    if ([datetime]::TryParseExact($Name, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$d)) { return $d }
    throw "Datum '$Name' unbekannt: first, mid, month_end, year_end oder yyyy-MM-dd."
}

# Wert fuer FAKETIME: Sekunden von -Now bis 12:00 UTC des Tages (Mittag: der Lauf kippt nicht ueber Mitternacht). Das Vorzeichen
# macht daraus einen Versatz mit weiterlaufender Uhr; ohne waere es fuer libfaketime eine stehende Uhrzeit.
function Get-DbTestFakeOffset {
    param([Parameter(Mandatory)][datetime]$Date, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    $noon = New-Object DateTimeOffset($Date.Year, $Date.Month, $Date.Day, 12, 0, 0, [TimeSpan]::Zero)
    $sec = [long][math]::Round(($noon - $Now).TotalSeconds)
    return $(if ($sec -ge 0) { "+$sec" } else { "$sec" })
}

# Test-Abbild mit libfaketime. Basis = postgres-Pin des Verbunds, Tag = Hash aus Dockerfile und Pin: ein neuer Stand bekommt einen
# neuen Namen, ein vorhandener Name wird nie neu gebaut. MirrorRepo = Pfad unter ghcr.io/<owner>/mirror/ (scripts/ci_images.ps1).
function Get-DbTestFaketimeImage {
    param([Parameter(Mandatory)][string]$RepoRoot)
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $dockerfile = Join-Path $RepoRoot 'tests/util/faketime.Dockerfile'
    $compose = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning/compose/compose.yml'), $u8)
    if ($compose -notmatch '(?m)^\s+postgres:\s*&img_postgres\s+"?([^\s"#]+)') { throw 'compose.yml: Pin &img_postgres nicht gefunden.' }
    $base = $Matches[1]
    $text = [System.IO.File]::ReadAllText($dockerfile, $u8).Replace("`r`n", "`n")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hex = [System.BitConverter]::ToString($sha.ComputeHash($u8.GetBytes("$text`n$base"))).Replace('-', '').ToLowerInvariant()
    $tag = "src-$($hex.Substring(0, 12))"
    return [pscustomobject]@{ Base = $base; Tag = $tag; Dockerfile = $dockerfile
        LocalRef = "lifeagents-dbtest-faketime:$tag"; MirrorRepo = 'self/dbtest-faketime' }
}

# Test-Dateien zum Filter (komma-getrennt oder Liste -> Vereinigung). Jedes Muster muss mindestens eine Datei treffen, sonst wirft
# es mit dem Muster: ein Tippfehler im Filter lief sonst null Tests und meldete gruen. -File: ein Muster wie '*estate*' trifft
# sonst den Paket-Ordner tests/db/<pkg>.
function Resolve-DbTestFiles {
    param([Parameter(Mandatory)][string]$TestDir, [Parameter(Mandatory)][string[]]$Filter)
    $patterns = @($Filter | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (-not $patterns.Count) { throw 'Filter ist leer.' }
    $files = @()
    foreach ($p in $patterns) {
        $hit = @(Get-ChildItem -Path $TestDir -Filter $p -Recurse -File)
        if (-not $hit.Count) { throw "Filter '$p' trifft keine Test-Datei in $TestDir." }
        $files += $hit
    }
    return @($files | Sort-Object FullName -Unique)
}
