#Requires -Version 7.6
# watch_bounded.ps1 -- Waechter-Starter: fuehrt einen Warte-Befehl als Kindprozess aus und beendet ihn samt Kindprozessen, wenn die
# eigene Uhr dieses Skripts -MaxMinutes erreicht (hart gedeckelt auf 15). Die Frist steht hier (Stopwatch in scripts/lib/bounded_process.ps1),
# nicht im Befehlstext: ein haengender Aufruf im Befehl verlaengert sie nie. Wozu: Eine Wache der Leitung muss enden und wecken
# (Hook .claude/hooks/enforce_wait_bound.ps1 laesst Wachen im Hintergrund nur so oder als check_ci_status.ps1 -Wait durch).
# Exit-Code: der des Befehls, wenn er in der Frist endet (0 gruen, 1 rot, 2 nicht entschieden);
#            3 = noch offen (Frist erreicht, Befehl beendet, letzte Ausgabezeilen als Zwischenstand).
# Usage:  .\scripts\dev\watch_bounded.ps1 -MaxMinutes 12 -Command 'gh run watch 123 --exit-status'
#         .\scripts\dev\watch_bounded.ps1 -Command 'Start-Sleep 30; .\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234'
# Test: scripts/dev/watch_bounded_test.ps1 (Bruchteile von Minuten nur dort, damit der Test in Sekunden laeuft).
param(
    [ValidateScript({ if ($_ -ge 0.01 -and $_ -le 15) { $true } else { throw '-MaxMinutes nur von 0,01 bis 15: die Wache muss enden und die Leitung wecken; laengeres Warten heisst mehrere Aufrufe.' } })]
    [double]$MaxMinutes = 12,
    [Parameter(Mandatory)][string]$Command
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\bounded_process.ps1')

$exe = (Get-Process -Id $PID).Path
Write-Host ("Wache: hoechstens {0} min auf eigener Uhr (danach Ende mit Exit 3 und Zwischenstand)" -f $MaxMinutes.ToString('0.##', [cultureinfo]::InvariantCulture))
$r = Invoke-BoundedProcess -FilePath $exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $Command) -MaxSeconds ($MaxMinutes * 60)
if ($r.TimedOut) {
    Write-Host ("NOCH OFFEN: Frist von {0} min erreicht, der Befehl ist samt Kindprozessen beendet. Zwischenstand (letzte Zeilen):" -f $MaxMinutes.ToString('0.##', [cultureinfo]::InvariantCulture)) -ForegroundColor Yellow
    foreach ($l in $r.Last) { Write-Host "  | $l" }
    exit 3
}
exit ([int]$r.ExitCode)
