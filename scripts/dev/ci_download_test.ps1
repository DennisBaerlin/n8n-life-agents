#Requires -Version 5.1
# ci_download_test.ps1 -- scripts/ci_download.ps1 am echten Weg gegen einen Server auf 127.0.0.1: ein HTTP 618 (GitHubs
# "jwt:expired") wird wiederholt, nach dem letzten Versuch wirft das Skript ohne Datei, eine vorhandene Datei wird nicht neu
# geladen. Kein Netz nach aussen, kein Docker.
# Usage: .\scripts\dev\ci_download_test.ps1   Exit-Code = Anzahl fehlgeschlagener Pruefungen.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Script = Join-Path $PSScriptRoot '..\ci_download.ps1'
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}

# Antwortet je Pfad mit der naechsten Zahl aus der Liste (die letzte gilt weiter) und zaehlt die Anfragen.
$plan = @{ '/flaky' = @(618, 618, 200); '/dead' = @(618); '/ok' = @(200) }
$hits = [hashtable]::Synchronized(@{})
$listener = $null
foreach ($port in (1..20 | ForEach-Object { Get-Random -Minimum 20000 -Maximum 60000 })) {
    try {
        $listener = New-Object System.Net.HttpListener
        $listener.Prefixes.Add("http://127.0.0.1:$port/")
        $listener.Start()
        break
    } catch { $listener = $null }
}
if (-not $listener) { throw 'ci_download_test: kein freier Port' }
$server = [powershell]::Create()
[void]$server.AddScript({
    param($listener, $plan, $hits)
    while ($listener.IsListening) {
        try { $ctx = $listener.GetContext() } catch { break }
        $p = $ctx.Request.Url.AbsolutePath
        $n = [int]$hits[$p]; $hits[$p] = $n + 1
        $codes = @($plan[$p]); $code = $codes[[math]::Min($n, $codes.Count - 1)]
        $ctx.Response.StatusCode = $code
        if ($code -eq 200) { $b = [System.Text.Encoding]::ASCII.GetBytes("inhalt $p"); $ctx.Response.OutputStream.Write($b, 0, $b.Length) }
        $ctx.Response.Close()
    }
}).AddArgument($listener).AddArgument($plan).AddArgument($hits)
$async = $server.BeginInvoke()

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('ci_download_test_' + [guid]::NewGuid().ToString('N'))
$base = "http://127.0.0.1:$port"
try {
    $f = Join-Path $tmp 'sub\a.bin'
    $err = ''; try { & $Script -Url "$base/flaky" -OutFile $f -DelaySec 0.1 *> $null } catch { $err = "$_" }
    Check 'HTTP 618 wird wiederholt, der dritte Versuch liefert die Datei' (-not $err -and (Test-Path $f) -and [System.IO.File]::ReadAllText($f) -eq 'inhalt /flaky') "err='$err'"
    Check 'drei Anfragen' ($hits['/flaky'] -eq 3) "$($hits['/flaky'])"
    Check 'keine .part-Datei bleibt liegen' (-not (Test-Path "$f.part")) ''

    $d = Join-Path $tmp 'b.bin'
    $threw = $false; try { & $Script -Url "$base/dead" -OutFile $d -Attempts 3 -DelaySec 0.1 *> $null } catch { $threw = $true }
    Check 'dauerhaft 618: wirft nach den Versuchen' ($threw -and $hits['/dead'] -eq 3) "threw=$threw hits=$($hits['/dead'])"
    Check 'dauerhaft 618: keine Zieldatei' (-not (Test-Path $d)) ''

    $c = Join-Path $tmp 'c.bin'
    [System.IO.File]::WriteAllText($c, 'alt')
    & $Script -Url "$base/ok" -OutFile $c *> $null
    Check 'vorhandene Datei wird nicht neu geladen' (-not $hits['/ok'] -and [System.IO.File]::ReadAllText($c) -eq 'alt') "hits=$($hits['/ok'])"
} finally {
    $listener.Stop(); $listener.Close()
    try { [void]$server.EndInvoke($async) } catch { Write-Host "  (Server-Ende: $_)" }
    $server.Dispose()
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($fails) { Write-Host "ci_download_test: $fails FAIL" -ForegroundColor Red } else { Write-Host 'ci_download_test: alles gruen' -ForegroundColor Green }
exit $fails
