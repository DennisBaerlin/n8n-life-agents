#Requires -Version 7.6
# watch_bounded_test.ps1 -- Waechter-Starter scripts/dev/watch_bounded.ps1 und sein Kern scripts/lib/bounded_process.ps1 mit ECHTEN Prozessen
# (kein Netz, kein Docker): Der Befehl endet in der Frist (Exit-Code und Ausgabe kommen durch), die Frist beendet ihn samt Enkelprozess
# (Exit 3, Zwischenstand, der Enkel ist danach weg), ein haengender Befehl verlaengert die Frist nie, Werte ueber 15 und unter 0,01 werden
# abgelehnt. Bruchteile von Minuten gibt es nur, damit der Test in Sekunden laeuft.
# Usage: .\scripts\dev\watch_bounded_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
$wb = Join-Path $repo 'scripts\dev\watch_bounded.ps1'
$pw = (Get-Process -Id $PID).Path
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
function Run-Wb([string[]]$Argv) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $o = (& $pw -NoProfile -ExecutionPolicy Bypass -File $wb @Argv 2>&1 | Out-String)
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $o; Sec = $sw.Elapsed.TotalSeconds }
}

# Befehl endet in der Frist: Exit-Code und Ausgabe des Befehls kommen durch
$r = Run-Wb @('-MaxMinutes', '1', '-Command', 'Write-Output hallo-wache; exit 7')
Check 'Befehl endet in der Frist: Exit-Code des Befehls (7) kommt durch' ($r.Exit -eq 7) "$($r.Exit) $($r.Out)"
Check 'Befehl endet in der Frist: seine Ausgabe steht da, kein "noch offen"' ($r.Out -match 'hallo-wache' -and $r.Out -notmatch 'NOCH OFFEN') $r.Out
$r = Run-Wb @('-Command', 'Write-Output ok')
Check 'ohne -MaxMinutes gilt der Standard 12 (Kopfzeile nennt ihn), Exit 0' ($r.Exit -eq 0 -and $r.Out -match 'hoechstens 12 min') $r.Out

# Frist erreicht: Exit 3, Zwischenstand, schnell; ein haengender Befehl verlaengert nichts
$r = Run-Wb @('-MaxMinutes', '0.05', '-Command', 'Write-Output vor-dem-haengen; Start-Sleep 120')
Check 'Frist 3 s: Exit 3 (noch offen) und Ende nach wenigen Sekunden, nicht nach den 120 s des Befehls' ($r.Exit -eq 3 -and $r.Sec -lt 20) "$($r.Exit) $([int]$r.Sec) s"
Check 'Frist erreicht: Meldung "NOCH OFFEN" mit Zwischenstand (letzte Ausgabezeile des Befehls)' ($r.Out -match 'NOCH OFFEN' -and $r.Out -match 'Zwischenstand' -and $r.Out -match '\| vor-dem-haengen') $r.Out
$r = Run-Wb @('-MaxMinutes', '0.05', '-Command', 'while ($true) { }')
Check 'Befehl mit Dauerschleife (CPU, ohne Sleep): trotzdem Ende nach der Frist, Exit 3' ($r.Exit -eq 3 -and $r.Sec -lt 20) "$($r.Exit) $([int]$r.Sec) s"

# Enkelprozess: die Frist beendet den ganzen Baum
$pidFile = Join-Path ([System.IO.Path]::GetTempPath()) ('wb_grand_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
try {
    $inner = "`$g = Start-Process -FilePath '$pw' -ArgumentList '-NoProfile','-Command','Start-Sleep 300' -PassThru; Set-Content -Path '$pidFile' -Value `$g.Id; Start-Sleep 300"
    $r = Run-Wb @('-MaxMinutes', '0.1', '-Command', $inner)
    $gid = 0; if (Test-Path $pidFile) { $gid = [int](Get-Content $pidFile -Raw).Trim() }
    Start-Sleep -Seconds 1
    $alive = [bool](Get-Process -Id $gid -ErrorAction SilentlyContinue)
    Check 'Frist beendet auch den Enkelprozess (Prozessbaum), Exit 3' ($r.Exit -eq 3 -and $gid -gt 0 -and -not $alive) "exit=$($r.Exit) enkel=$gid lebt=$alive"
    if ($alive) { Stop-Process -Id $gid -Force -ErrorAction SilentlyContinue }
} finally { Remove-Item $pidFile -ErrorAction SilentlyContinue }

# Netzaufruf ohne Antwort: ein lokaler Port nimmt die Verbindung an und antwortet nie; der Befehl waere mit seiner eigenen Frist (600 s) lange blockiert
$lst = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $lst.Start()
try {
    $port = $lst.LocalEndpoint.Port
    $r = Run-Wb @('-MaxMinutes', '0.1', '-Command', "Invoke-RestMethod -Uri http://127.0.0.1:$port/ -TimeoutSec 600")
    Check 'Kind haengt in einem Netzaufruf ohne Antwort: Ende nach der Frist, Exit 3' ($r.Exit -eq 3 -and $r.Sec -lt 25) "$($r.Exit) $([int]$r.Sec) s"
} finally { $lst.Stop() }

# Kind, das alle 300 ms einen Nachkommen startet (ein sich selbst neu startendes Skript): nach der Frist lebt keiner davon
$respawnFile = Join-Path ([System.IO.Path]::GetTempPath()) ('wb_respawn_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
try {
    $respawn = "`$f = '$respawnFile'; `$end = (Get-Date).AddSeconds(40); while ((Get-Date) -lt `$end) { `$g = Start-Process -FilePath '$pw' -ArgumentList '-NoProfile','-Command','Start-Sleep 300' -PassThru; Add-Content -Path `$f -Value `$g.Id; Start-Sleep -Milliseconds 300 }"
    $r = Run-Wb @('-MaxMinutes', '0.1', '-Command', $respawn)
    Start-Sleep -Seconds 2
    $ids = @(if (Test-Path $respawnFile) { Get-Content $respawnFile | ForEach-Object { [int]$_ } })
    $alive = @($ids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    # Das Job-Objekt (Windows) faengt auch spaet gestartete Nachkommen; auf anderen Systemen bleibt nur der Prozessbaum, dort zaehlt der Beleg, dass Nachkommen entstanden sind.
    if ($IsWindows) { Check 'Kind startet laufend neue Nachkommen: nach der Frist lebt keiner (Job-Objekt), Exit 3' ($r.Exit -eq 3 -and $ids.Count -ge 3 -and $alive.Count -eq 0) "exit=$($r.Exit) gestartet=$($ids.Count) lebend=$($alive.Count)" }
    else { Check 'Kind startet laufend neue Nachkommen: Exit 3 (Linux: Prozessbaum)' ($r.Exit -eq 3 -and $ids.Count -ge 3) "exit=$($r.Exit) gestartet=$($ids.Count)" }
    foreach ($a in $alive) { Stop-Process -Id $a -Force -ErrorAction SilentlyContinue }
} finally { Remove-Item $respawnFile -ErrorAction SilentlyContinue }

# Ende ohne Frist: ein liegengelassener, abgekoppelter Nachkomme endet mit dem Ende der Wache (sie darf nie laenger leben als ihr Befehl)
$leftFile = Join-Path ([System.IO.Path]::GetTempPath()) ('wb_left_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
try {
    $left = "`$g = Start-Process -FilePath '$pw' -ArgumentList '-NoProfile','-Command','Start-Sleep 300' -PassThru; Set-Content -Path '$leftFile' -Value `$g.Id; Write-Output fertig"
    $r = Run-Wb @('-MaxMinutes', '1', '-Command', $left)
    Start-Sleep -Seconds 2
    $lid = 0; if (Test-Path $leftFile) { $lid = [int](Get-Content $leftFile -Raw).Trim() }
    $lalive = [bool](Get-Process -Id $lid -ErrorAction SilentlyContinue)
    if ($IsWindows) { Check 'Befehl endet normal und laesst einen Nachkommen liegen: der endet mit der Wache (Exit 0)' ($r.Exit -eq 0 -and $lid -gt 0 -and -not $lalive) "exit=$($r.Exit) nachkomme=$lid lebt=$lalive" }
    else { Check 'Befehl endet normal (Linux: Exit 0)' ($r.Exit -eq 0) "$($r.Exit)" }
    if ($lalive) { Stop-Process -Id $lid -Force -ErrorAction SilentlyContinue }
} finally { Remove-Item $leftFile -ErrorAction SilentlyContinue }
# Decke 15 Minuten: nichts darueber, nichts darunter, nichts ohne Befehl
foreach ($bad in '16', '90', '15.5', '0', '-1') {
    $r = Run-Wb @('-MaxMinutes', $bad, '-Command', 'Write-Output sollte-nicht-laufen')
    Check "-MaxMinutes $bad wird abgelehnt (Exit ungleich 0, Befehl laeuft nicht)" ($r.Exit -ne 0 -and $r.Out -notmatch 'sollte-nicht-laufen' -and $r.Out -match 'nur von 0,01 bis 15') "$($r.Exit) $($r.Out)"
}
$r = Run-Wb @('-MaxMinutes', '15', '-Command', 'Write-Output grenze')
Check '-MaxMinutes 15 (die Decke selbst) ist erlaubt' ($r.Exit -eq 0) "$($r.Exit) $($r.Out)"

# Kern direkt: Frist gilt auch, wenn der Befehl keine Zeile ausgibt
. (Join-Path $repo 'scripts\lib\bounded_process.ps1')
$x = Invoke-BoundedProcess -FilePath $pw -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep 120') -MaxSeconds 2 -OnLine { param($l) }
Check 'Invoke-BoundedProcess: stiller Befehl wird nach 2 s beendet (TimedOut, kein Exit-Code)' ($x.TimedOut -and $null -eq $x.ExitCode -and $x.Seconds -lt 15) "$($x.TimedOut) $($x.Seconds)"
$x = Invoke-BoundedProcess -FilePath $pw -ArgumentList @('-NoProfile', '-Command', '[Console]::Error.WriteLine("fehlerzeile"); exit 4') -MaxSeconds 30 -OnLine { param($l) }
Check 'Invoke-BoundedProcess: stderr wird mitgelesen, Exit-Code kommt durch' (-not $x.TimedOut -and $x.ExitCode -eq 4 -and ($x.Last -contains 'fehlerzeile')) "$($x.ExitCode) $($x.Last -join '|')"

# check_ci_status.ps1 -Wait laeuft als beaufsichtigtes Kind mit derselben Decke (Netz-Verhalten: scripts/dev/ci_wait_test.ps1)
$ci = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\check_ci_status.ps1'))
Check 'check_ci_status.ps1: Aufseher mit Invoke-BoundedProcess und harter Frist, Decke 15 im Parameter' ($ci.Contains('Invoke-BoundedProcess') -and $ci.Contains('$MaxMinutes * 60 + 25') -and $ci.Contains('$_ -le 15')) ''

if ($fails -eq 0) { Write-Host 'PASS watch_bounded_test' -ForegroundColor Green } else { Write-Host "watch_bounded_test: $fails Fehler" -ForegroundColor Red }
exit $fails
