#Requires -Version 7.6
# bounded_process_test.ps1 -- scripts/lib/bounded_process.ps1 mit ECHTEN Prozessen (kein Netz, kein Docker): Ein Befehl in der Frist gibt
# Exit-Code und Ausgabe durch; die Frist beendet ihn samt allen Nachkommen, auch wenn er haengt; scripts/check_ci_status.ps1 nutzt sie.
# Usage: .\scripts\dev\bounded_process_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $repo 'scripts\lib\bounded_process.ps1')
$pw = (Get-Process -Id $PID).Path
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
# Exit $null = Frist erreicht.
function Run-Wb([double]$Seconds, [string]$Command) {
    $lines = [System.Collections.Generic.List[string]]::new()
    $x = Invoke-BoundedProcess -FilePath $pw -ArgumentList @('-NoProfile', '-Command', $Command) -MaxSeconds $Seconds -OnLine { param($l) $lines.Add("$l") }.GetNewClosure()
    return [pscustomobject]@{ Exit = $x.ExitCode; TimedOut = $x.TimedOut; Out = ($lines -join "`n"); Sec = $x.Seconds }
}

# Befehl endet in der Frist: Exit-Code und Ausgabe des Befehls kommen durch
$r = Run-Wb 60 ('Write-Output hallo-wache; exit 7')
Check 'Befehl endet in der Frist: Exit-Code des Befehls (7) kommt durch' ($r.Exit -eq 7) "$($r.Exit) $($r.Out)"
Check 'Befehl endet in der Frist: seine Ausgabe steht da' ($r.Out -match 'hallo-wache' -and -not $r.TimedOut) $r.Out

# Frist erreicht: Exit 3, Zwischenstand, schnell; ein haengender Befehl verlaengert nichts
$r = Run-Wb 3 ('Write-Output vor-dem-haengen; Start-Sleep 120')
Check 'Frist 3 s: Ende nach wenigen Sekunden, nicht nach den 120 s des Befehls' ($r.TimedOut -and $r.Sec -lt 20) "$($r.Exit) $([int]$r.Sec) s"
Check 'Frist erreicht: die Ausgabe bis dahin ist da' ($r.Out -match 'vor-dem-haengen') $r.Out
$r = Run-Wb 3 ('while ($true) { }')
Check 'Befehl mit Dauerschleife (CPU, ohne Sleep): trotzdem Ende nach der Frist' ($r.TimedOut -and $r.Sec -lt 20) "$($r.Exit) $([int]$r.Sec) s"

# Enkelprozess: die Frist beendet den ganzen Baum
$pidFile = Join-Path ([System.IO.Path]::GetTempPath()) ('wb_grand_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
try {
    $inner = "`$g = Start-Process -FilePath '$pw' -ArgumentList '-NoProfile','-Command','Start-Sleep 300' -PassThru; Set-Content -Path '$pidFile' -Value `$g.Id; Start-Sleep 300"
    $r = Run-Wb 6 ($inner)
    $gid = 0; if (Test-Path $pidFile) { $gid = [int](Get-Content $pidFile -Raw).Trim() }
    Start-Sleep -Seconds 1
    $alive = [bool](Get-Process -Id $gid -ErrorAction SilentlyContinue)
    Check 'Frist beendet auch den Enkelprozess (Prozessbaum)' ($r.TimedOut -and $gid -gt 0 -and -not $alive) "exit=$($r.Exit) enkel=$gid lebt=$alive"
    if ($alive) { Stop-Process -Id $gid -Force -ErrorAction SilentlyContinue }
} finally { Remove-Item $pidFile -ErrorAction SilentlyContinue }

# Netzaufruf ohne Antwort: ein lokaler Port nimmt die Verbindung an und antwortet nie; der Befehl waere mit seiner eigenen Frist (600 s) lange blockiert
$lst = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $lst.Start()
try {
    $port = $lst.LocalEndpoint.Port
    $r = Run-Wb 6 ("Invoke-RestMethod -Uri http://127.0.0.1:$port/ -TimeoutSec 600")
    Check 'Kind haengt in einem Netzaufruf ohne Antwort: Ende nach der Frist' ($r.TimedOut -and $r.Sec -lt 25) "$($r.Exit) $([int]$r.Sec) s"
} finally { $lst.Stop() }

# Kind, das alle 300 ms einen Nachkommen startet (ein sich selbst neu startendes Skript): nach der Frist lebt keiner davon
$respawnFile = Join-Path ([System.IO.Path]::GetTempPath()) ('wb_respawn_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
try {
    $respawn = "`$f = '$respawnFile'; `$end = (Get-Date).AddSeconds(40); while ((Get-Date) -lt `$end) { `$g = Start-Process -FilePath '$pw' -ArgumentList '-NoProfile','-Command','Start-Sleep 300' -PassThru; Add-Content -Path `$f -Value `$g.Id; Start-Sleep -Milliseconds 300 }"
    $r = Run-Wb 6 ($respawn)
    Start-Sleep -Seconds 2
    $ids = @(if (Test-Path $respawnFile) { Get-Content $respawnFile | ForEach-Object { [int]$_ } })
    $alive = @($ids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
    # Das Job-Objekt (Windows) faengt auch spaet gestartete Nachkommen; auf anderen Systemen bleibt nur der Prozessbaum, dort zaehlt der Beleg, dass Nachkommen entstanden sind.
    if ($IsWindows) { Check 'Kind startet laufend neue Nachkommen: nach der Frist lebt keiner (Job-Objekt)' ($r.TimedOut -and $ids.Count -ge 3 -and $alive.Count -eq 0) "exit=$($r.Exit) gestartet=$($ids.Count) lebend=$($alive.Count)" }
    else { Check 'Kind startet laufend neue Nachkommen: beendet (Linux: Prozessbaum)' ($r.TimedOut -and $ids.Count -ge 3) "exit=$($r.Exit) gestartet=$($ids.Count)" }
    foreach ($a in $alive) { Stop-Process -Id $a -Force -ErrorAction SilentlyContinue }
} finally { Remove-Item $respawnFile -ErrorAction SilentlyContinue }

# Ende ohne Frist: ein liegengelassener, abgekoppelter Nachkomme endet mit dem Ende der Wache (sie darf nie laenger leben als ihr Befehl)
$leftFile = Join-Path ([System.IO.Path]::GetTempPath()) ('wb_left_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
try {
    $left = "`$g = Start-Process -FilePath '$pw' -ArgumentList '-NoProfile','-Command','Start-Sleep 300' -PassThru; Set-Content -Path '$leftFile' -Value `$g.Id; Write-Output fertig"
    $r = Run-Wb 60 ($left)
    Start-Sleep -Seconds 2
    $lid = 0; if (Test-Path $leftFile) { $lid = [int](Get-Content $leftFile -Raw).Trim() }
    $lalive = [bool](Get-Process -Id $lid -ErrorAction SilentlyContinue)
    if ($IsWindows) { Check 'Befehl endet normal und laesst einen Nachkommen liegen: der endet mit der Wache (Exit 0)' ($r.Exit -eq 0 -and $lid -gt 0 -and -not $lalive) "exit=$($r.Exit) nachkomme=$lid lebt=$lalive" }
    else { Check 'Befehl endet normal (Linux: Exit 0)' ($r.Exit -eq 0) "$($r.Exit)" }
    if ($lalive) { Stop-Process -Id $lid -Force -ErrorAction SilentlyContinue }
} finally { Remove-Item $leftFile -ErrorAction SilentlyContinue }

# Frist gilt auch, wenn der Befehl keine Zeile ausgibt
$x = Invoke-BoundedProcess -FilePath $pw -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep 120') -MaxSeconds 2 -OnLine { param($l) }
Check 'Invoke-BoundedProcess: stiller Befehl wird nach 2 s beendet (TimedOut, kein Exit-Code)' ($x.TimedOut -and $null -eq $x.ExitCode -and $x.Seconds -lt 15) "$($x.TimedOut) $($x.Seconds)"
$x = Invoke-BoundedProcess -FilePath $pw -ArgumentList @('-NoProfile', '-Command', '[Console]::Error.WriteLine("fehlerzeile"); exit 4') -MaxSeconds 30 -OnLine { param($l) }
Check 'Invoke-BoundedProcess: stderr wird mitgelesen, Exit-Code kommt durch' (-not $x.TimedOut -and $x.ExitCode -eq 4 -and ($x.Last -contains 'fehlerzeile')) "$($x.ExitCode) $($x.Last -join '|')"

# check_ci_status.ps1 -Wait laeuft als beaufsichtigtes Kind mit derselben Decke (Netz-Verhalten: scripts/dev/ci_wait_test.ps1)
$ci = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\check_ci_status.ps1'))
Check 'check_ci_status.ps1: Aufseher mit Invoke-BoundedProcess und harter Frist, Decke 15 im Parameter' ($ci.Contains('Invoke-BoundedProcess') -and $ci.Contains('$MaxMinutes * 60 + 25') -and $ci.Contains('$_ -le 15')) ''

if ($fails -eq 0) { Write-Host 'PASS bounded_process_test' -ForegroundColor Green } else { Write-Host "bounded_process_test: $fails Fehler" -ForegroundColor Red }
exit $fails
