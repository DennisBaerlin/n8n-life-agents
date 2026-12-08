#Requires -Version 7.6
# pwsh_traps_test.ps1 -- die Fallen, die es nur unter pwsh gibt: je Falle ein Nachstellen (wird es gruen statt rot, hat pwsh
# sein Verhalten geaendert und der Umweg darf weg) und der Nachweis, dass der Helfer des Repos sie abfaengt.
#   (1) ConvertFrom-Json macht aus ISO-Zeiten DateTime; als Text ist das kulturabhaengig -> ConvertTo-GateUtc, ConvertTo-WatchTime.
#   (2) [Environment]::SetEnvironmentVariable(name, $null) legt eine leere Variable an (aus $null wird ''), ein Kindprozess sieht
#       sie -> Clear-GitEnvironment loescht per Set-Item.
#   (3) Native Argumente: an ein Programm (.exe) gehen leere und Anfuehrungszeichen-Argumente unveraendert, ein mit
#       Backslash maskiertes \" kommt mit Backslash an; an .cmd/.bat faellt pwsh auf die alte Uebergabe zurueck (leeres Argument fehlt).
#       Start-Process -ArgumentList haengt roh zusammen (aus "d e" werden zwei Argumente); ProcessStartInfo.ArgumentList und
#       ConvertTo-NativeArgLine (fuer Start-Process) liefern dieselben Argumente wie der direkte Aufruf.
#   (4) Invoke-RestMethod liest eine Antwort ohne charset im Content-Type als UTF-8 (so antwortet die Anthropic-API) und sendet
#       einen String-Body als UTF-8; der Fehler-Body steht in ErrorDetails.Message. Faellt es auf ISO-8859-1 zurueck, braucht
#       der Richter-Lauf (scripts/*_eval.ps1) und die Monitor-Probe wieder einen Byte-Weg.
#   (5) Native stderr bricht unter $ErrorActionPreference='Stop' nie ab (2>&1, 2>$null, ohne Umleitung): Invoke-Native und jedes
#       'Continue' um native Aufrufe sind unnoetig.
#   (6) Kulturabhaengige Vergleiche: String-StartsWith/IndexOf mit dem BOM-Zeichen, Sort-Object, Hashtable-Reihenfolge.
#   (7) [math]::Max(0, <Kommazahl>) waehlt Max(int,int) und rundet die Kommazahl -> 0.0 als Untergrenze (scripts/lib/auslastung.ps1).
# Aufruf: .\scripts\dev\pwsh_traps_test.ps1     Exit-Code = Anzahl roter Faelle. Nur Windows, kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\gate_timing.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_watch.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\native_process.ps1')
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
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
    Check 'Falle: ein mit Backslash maskiertes \" kommt mit dem Backslash an' ($old -ceq (ConvertTo-Json -Compress -InputObject @('a \"b\"'))) "($old)"
    $viaCmd = (& $echoCmd '' 'x' | Out-String).Trim()
    Check 'Falle: an eine .cmd-Datei faellt das leere Argument weg' ($viaCmd -ceq '[x] []') "($viaCmd)"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $pwsh
    foreach ($a in (@('-NoProfile', '-NonInteractive', '-File', $echoPs) + $argv)) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $viaList = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    Check 'ProcessStartInfo.ArgumentList: dieselben Argumente wie der direkte Aufruf' ($viaList -ceq $wantJson) "($viaList)"
    $spOut = Join-Path $dir 'sp.out'
    Start-Process $pwsh -ArgumentList (@('-NoProfile', '-NonInteractive', '-File', $echoPs) + $argv) -RedirectStandardOutput $spOut -NoNewWindow -Wait
    $viaRaw = [System.IO.File]::ReadAllText($spOut)
    Check 'Falle: Start-Process -ArgumentList haengt roh zusammen (aus "d e" werden zwei Argumente)' ($viaRaw -cne $wantJson) "($viaRaw)"
    Start-Process $pwsh -ArgumentList (ConvertTo-NativeArgLine (@('-NoProfile', '-NonInteractive', '-File', $echoPs) + $argv)) -RedirectStandardOutput $spOut -NoNewWindow -Wait
    $viaLine = [System.IO.File]::ReadAllText($spOut)
    Check 'ConvertTo-NativeArgLine: Start-Process bekommt dieselben Argumente wie der direkte Aufruf' ($viaLine -ceq $wantJson) "($viaLine)"
    Write-Host '(4) Invoke-RestMethod ohne charset'
    $probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0); $probe.Start()
    $port = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port; $probe.Stop()
    $prefix = "http://127.0.0.1:$port/"
    $listener = New-Object System.Net.HttpListener; $listener.Prefixes.Add($prefix); $listener.Start()
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        param($l)
        for ($i = 0; $i -lt 2; $i++) {
            $ctx = $l.GetContext()
            $in = New-Object System.IO.MemoryStream; $ctx.Request.InputStream.CopyTo($in)
            $reason = [System.Text.Encoding]::UTF8.GetString($in.ToArray())
            if ($i -eq 1) { $ctx.Response.StatusCode = 500 }
            $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"reason":' + (ConvertTo-Json $reason -Compress) + '}')
            $ctx.Response.ContentType = 'application/json'
            $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $ctx.Response.Close()
        }
    }).AddArgument($listener)
    $async = $ps.BeginInvoke()
    try {
        $text = 'Pr' + [char]0x00FC + 'fung 5 ' + [char]0x20AC
        $r = Invoke-RestMethod -Uri $prefix -Method Post -ContentType 'application/json; charset=utf-8' -Body $text -TimeoutSec 10
        Check 'Antwort ohne charset kommt als UTF-8 an, der String-Body geht als UTF-8 raus' ($r.reason -ceq $text) "($($r.reason))"
        $detail = ''
        try { Invoke-RestMethod -Uri $prefix -Method Post -ContentType 'application/json; charset=utf-8' -Body $text -TimeoutSec 10 } catch { $detail = $_.ErrorDetails.Message }
        Check 'Fehler-Antwort: ErrorDetails.Message traegt den Body' ($detail -match 'reason') "($detail)"
    } finally {
        [void]$async.AsyncWaitHandle.WaitOne(5000)
        $listener.Stop(); $listener.Close(); $ps.Dispose()
    }
    Write-Host '(5) Native stderr unter ErrorActionPreference Stop'
    $bad = "[Console]::Error.WriteLine('boom'); exit 3"
    $threw = @{}
    foreach ($form in 'merge', 'null', 'plain', 'all') {
        $threw[$form] = $false
        try {
            switch ($form) {
                'merge' { $o = & $pwsh -NoProfile -NonInteractive -Command $bad 2>&1 }
                'null'  { & $pwsh -NoProfile -NonInteractive -Command $bad 2>$null }
                'plain' { & $pwsh -NoProfile -NonInteractive -Command $bad 2>&1 | Out-Null }
                'all'   { $o = & $pwsh -NoProfile -NonInteractive -Command $bad *>&1 | Out-String }
            }
        } catch { $threw[$form] = $true }
        Check "stderr bricht nicht ab ($form), Exit-Code 3 kommt an" (-not $threw[$form] -and $LASTEXITCODE -eq 3) "(Wurf: $($threw[$form]), Exit: $LASTEXITCODE)"
    }
    $r = Invoke-Native $pwsh @('-NoProfile', '-NonInteractive', '-Command', $bad)
    Check 'Invoke-Native: Code und stderr-Text kommen zurueck' ($r.Code -eq 3 -and ($r.Output -join '|') -match 'boom') "($($r.Code): $($r.Output -join '|'))"

    Write-Host '(6) Kulturabhaengige String-Vergleiche'
    $bomText = [string][char]0xFEFF
    Check 'Falle: StartsWith(BOM als String) ist fuer jeden Text wahr' ('abc'.StartsWith($bomText) -and 'abc'.IndexOf($bomText) -eq 0)
    Check 'ordinal ist es nicht' (-not 'abc'.StartsWith($bomText, [StringComparison]::Ordinal))
    $names = [string[]]@('b', 'a-b', 'ab', 'aB', 'A')
    $cultural = (@($names | Sort-Object) -join ' ')
    $ordinalCopy = [string[]]$names.Clone(); [Array]::Sort($ordinalCopy, [System.StringComparer]::Ordinal)
    Check 'Falle: Sort-Object ordnet kulturabhaengig, nicht ordinal' ($cultural -cne ($ordinalCopy -join ' ')) "($cultural | $($ordinalCopy -join ' '))"
    $map = @{ b = 1; a = 2; c = 3; zz = 4; k = 5; x = 6 }
    $orders = foreach ($i in 1..4) { (& $pwsh -NoProfile -NonInteractive -Command '(@{ b = 1; a = 2; c = 3; zz = 4; k = 5; x = 6 }).Keys -join ","') }
    Check 'Falle: Hashtable-Reihenfolge wechselt von Prozess zu Prozess' (@($orders | Select-Object -Unique).Count -gt 1) "($($orders -join ' ; '))"

    Write-Host '(7) [math]::Max mit ganzer Zahl vorn'
    $half = 7.5
    Check 'Falle: Max(0, 7.5) waehlt Max(int,int) und rundet' ([math]::Max(0, $half) -eq 8) "($([math]::Max(0, $half)))"
    Check 'Get-AuslastungLocal-Weg: Max(0.0, 7.5) bleibt 7.5' ([math]::Max(0.0, $half) -eq 7.5)
} finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }

if ($fails -eq 0) { Write-Host 'PASS pwsh_traps_test' -ForegroundColor Green } else { Write-Host "FAIL pwsh_traps_test ($fails)" -ForegroundColor Red }
exit $fails
