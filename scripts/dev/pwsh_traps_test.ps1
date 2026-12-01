#Requires -Version 5.1
# pwsh_traps_test.ps1 -- die Fallen, die es nur unter pwsh gibt: je Falle ein Nachstellen (wird es gruen statt rot, hat pwsh
# sein Verhalten geaendert und der Umweg darf weg) und der Nachweis, dass der Helfer des Repos sie abfaengt.
#   (1) ConvertFrom-Json macht aus ISO-Zeiten DateTime; als Text ist das kulturabhaengig -> ConvertTo-GateUtc, ConvertTo-WatchTime.
#   (2) [Environment]::SetEnvironmentVariable(name, $null) legt eine leere Variable an (aus $null wird ''), ein Kindprozess sieht
#       sie -> Clear-GitEnvironment loescht per Set-Item.
#   (3) Native Argumente: an ein Programm (.exe) gehen leere und Anfuehrungszeichen-Argumente unveraendert, ein fuer 5.1
#       maskiertes \" kommt mit Backslash an; an .cmd/.bat faellt pwsh auf die alte Uebergabe zurueck (leeres Argument fehlt).
#       ConvertTo-NativeArgLine (ProcessStartInfo) liefert dieselben Argumente wie der direkte Aufruf.
# Aufruf: .\scripts\dev\pwsh_traps_test.ps1     Exit-Code = Anzahl roter Faelle. Nur Windows, kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\gate_timing.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_watch.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\native_process.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name $Detail" -ForegroundColor Red; $script:fails++ }
}
$pwsh = (Get-Process -Id $PID).Path
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('pwt_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
New-Item -ItemType Directory -Force $dir | Out-Null
try {
    Write-Host '(1) ISO-Zeit aus JSON'
    $iso = '2026-12-01T10:00:00Z'
    $want = [datetime]::new(2026, 12, 1, 10, 0, 0, [DateTimeKind]::Utc)
    $parsed = ('{"t":"' + $iso + '"}' | ConvertFrom-Json).t
    Check 'Falle: ConvertFrom-Json liefert DateTime statt Text' ($parsed -is [datetime]) "($($parsed.GetType().Name))"
    $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
        Check 'Falle: als Text kulturabhaengig, nicht mehr ISO' ("$parsed" -ne $iso) "($parsed)"
    } finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
    foreach ($v in @($parsed, $iso)) {
        $kind = $v.GetType().Name
        Check "ConvertTo-GateUtc ($kind) = 10:00 UTC" ((ConvertTo-GateUtc $v) -eq $want) "($(ConvertTo-GateUtc $v))"
        Check "ConvertTo-WatchTime ($kind) = 10:00 UTC" ((ConvertTo-WatchTime $v) -eq $want) "($(ConvertTo-WatchTime $v))"
    }

    Write-Host '(2) Umgebungsvariable loeschen'
    $seen = { param($n) (& $pwsh -NoProfile -NonInteractive -Command "[Environment]::GetEnvironmentVariables().Contains('$n')").Trim() }
    # Die Falle als Wegwerf-Skript: ps_glue_lint sperrt den Aufruf in getrackten Dateien.
    $trap = Join-Path $dir 'trap.ps1'
    [System.IO.File]::WriteAllText($trap, "`$env:GIT_PWT_PROBE = 'x'; [Environment]::SetEnvironmentVariable('GIT_PWT_PROBE', `$null); & '$pwsh' -NoProfile -NonInteractive -Command `"[Environment]::GetEnvironmentVariables().Contains('GIT_PWT_PROBE')`"")
    $kept = (& $pwsh -NoProfile -NonInteractive -File $trap | Out-String).Trim()
    Check 'Falle: SetEnvironmentVariable($null) laesst eine leere Variable fuer Kindprozesse' ($kept -eq 'True') "($kept)"
    $keep = @{}
    foreach ($e in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'GIT_*' })) { $keep[$e.Name] = $e.Value }
    try {
        Set-Item Env:GIT_PWT_PROBE 'x'
        Clear-GitEnvironment
        Check 'Clear-GitEnvironment: der Kindprozess sieht die Variable nicht mehr' ((& $seen 'GIT_PWT_PROBE') -eq 'False')
    } finally {
        Set-Item Env:GIT_PWT_PROBE $null
        foreach ($k in $keep.Keys) { Set-Item "Env:$k" $keep[$k] }
    }

    Write-Host '(3) Native Argumente'
    $echoPs = Join-Path $dir 'echo.ps1'
    [System.IO.File]::WriteAllText($echoPs, '[Console]::Out.Write((ConvertTo-Json -Compress -InputObject @($args)))')
    $echoCmd = Join-Path $dir 'echo.cmd'
    [System.IO.File]::WriteAllText($echoCmd, "@echo [%1] [%2]`r`n")
    $argv = @('', 'a "b"', 'c\', 'd e')
    $wantJson = ConvertTo-Json -Compress -InputObject $argv
    $direct = & $pwsh -NoProfile -NonInteractive -File $echoPs @argv
    Check 'Programm: leeres und Anfuehrungszeichen-Argument kommen unveraendert an' ($direct -ceq $wantJson) "($direct)"
    $old = & $pwsh -NoProfile -NonInteractive -File $echoPs 'a \"b\"'
    Check 'Falle: ein fuer 5.1 maskiertes \" kommt mit Backslash an' ($old -ceq (ConvertTo-Json -Compress -InputObject @('a \"b\"'))) "($old)"
    $viaCmd = (& $echoCmd '' 'x' | Out-String).Trim()
    Check 'Falle: an eine .cmd-Datei faellt das leere Argument weg' ($viaCmd -ceq '[x] []') "($viaCmd)"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $pwsh
    $psi.Arguments = ConvertTo-NativeArgLine (@('-NoProfile', '-NonInteractive', '-File', $echoPs) + $argv)
    $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $viaLine = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    Check 'ConvertTo-NativeArgLine: dieselben Argumente wie der direkte Aufruf' ($viaLine -ceq $wantJson) "($viaLine)"
} finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }

if ($fails -eq 0) { Write-Host 'PASS pwsh_traps_test' -ForegroundColor Green } else { Write-Host "FAIL pwsh_traps_test ($fails)" -ForegroundColor Red }
exit $fails
