#Requires -Version 7.6
# register_sub_session_test.ps1 -- prueft scripts/register_sub_session.ps1 an einem Wegwerf-Haupt-Checkout: -Clear nur mit -Id oder
# -All, -Id nie still ignoriert, -Clear -Id traegt nur diese Session aus (die letzte gibt Unteragenten frei: no-starts), und die
# Anmelde-Zeit der Leitung bleibt bei Nachtraegen und erneuter Anmeldung derselben Session. Kein Docker, kein Netz.
# Usage: .\scripts\dev\register_sub_session_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
$failed = 0
function Assert-That($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name" } else { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:failed++ }
}
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('rss_' + [guid]::NewGuid().ToString('N').Substring(0, 8))

Write-Host 'register_sub_session -Clear:'
$fake = Join-Path $tmp 'main'; New-Item -ItemType Directory -Path (Join-Path $fake '.claude') | Out-Null
[System.IO.File]::WriteAllLines((Join-Path $fake '.claude\lead_session.txt'), [string[]]@('local_1ead'))
[System.IO.File]::WriteAllLines((Join-Path $fake '.claude\sub_sessions.txt'), [string[]]@('local_a1', 'local_b2'))
$reg = Join-Path $repo 'scripts\register_sub_session.ps1'
$subFile = Join-Path $fake '.claude\sub_sessions.txt'
$leadFile = Join-Path $fake '.claude\lead_session.txt'
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -MainRoot $fake
Assert-That '-Clear allein bricht ab (Exit 1) und laesst das Register unveraendert' ($LASTEXITCODE -eq 1 -and @([System.IO.File]::ReadAllLines($subFile)).Count -eq 2)
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -All -Id local_a1 -MainRoot $fake
Assert-That '-Clear -All -Id bricht ab (Exit 1), Register unveraendert' ($LASTEXITCODE -eq 1 -and @([System.IO.File]::ReadAllLines($subFile)).Count -eq 2)
foreach ($other in '-Lead', '-NoStarts', '-Handover') {
    $null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg $other -Id local_a1 -MainRoot $fake
    Assert-That "-Id mit $other wird nicht still ignoriert (Exit 1), Register unveraendert" ($LASTEXITCODE -eq 1 -and @([System.IO.File]::ReadAllLines($subFile)).Count -eq 2)
}
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -All -MainRoot $fake
Assert-That '-All ohne -Clear bricht ab (Exit 1)' ($LASTEXITCODE -eq 1 -and (Test-Path $subFile))
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -Id local_a1 -MainRoot $fake
Assert-That '-Clear -Id traegt nur diese Session aus: die andere bleibt' ($LASTEXITCODE -eq 0 -and (@([System.IO.File]::ReadAllLines($subFile)) -join ',') -eq 'local_b2')
Assert-That '-Clear -Id mit Rest im Register haengt kein no-starts an' (@([System.IO.File]::ReadAllLines($leadFile)) -notcontains 'no-starts')
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -Id local_c3 -MainRoot $fake
Assert-That '-Clear -Id einer nicht eingetragenen Session aendert nichts (Exit 0)' ($LASTEXITCODE -eq 0 -and (@([System.IO.File]::ReadAllLines($subFile)) -join ',') -eq 'local_b2')
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -Id local_b2 -MainRoot $fake
Assert-That '-Clear -Id der letzten Session loescht die Register-Datei und gibt Unteragenten frei (no-starts)' ($LASTEXITCODE -eq 0 -and -not (Test-Path $subFile) -and @([System.IO.File]::ReadAllLines($leadFile)) -contains 'no-starts')
[System.IO.File]::WriteAllLines($leadFile, [string[]]@('local_1ead'))
[System.IO.File]::WriteAllLines($subFile, [string[]]@('local_a1', 'local_b2'))
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -All -MainRoot $fake
Assert-That '-Clear -All loescht das Unter-Session-Register' (-not (Test-Path $subFile))
$leadLines = @([System.IO.File]::ReadAllLines($leadFile))
Assert-That '-Clear -All laesst die Leitungs-Datei stehen (Zeile 1 unveraendert) und gibt Unteragenten frei (no-starts)' ($leadLines[0] -eq 'local_1ead' -and $leadLines -contains 'no-starts')
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -All -MainRoot $fake
Assert-That '-Clear -All zweimal: no-starts nur einmal' (@([System.IO.File]::ReadAllLines($leadFile) | Where-Object { $_ -eq 'no-starts' }).Count -eq 1)

# Die Schreibzeit der Leitungs-Datei sagt, seit wann die Leitung angemeldet ist: Ein Nachtrag oder die erneute Anmeldung derselben
# Session darf die alte Leitung im Uebergabe-Fenster nicht zur neuen machen.
Write-Host 'register_sub_session behaelt die Anmelde-Zeit der Leitung:'
$since = (Get-Date).AddDays(-2)
function Reset-Lead { [System.IO.File]::WriteAllLines($leadFile, [string[]]@('local_1ead')); (Get-Item -LiteralPath $leadFile).LastWriteTime = $since }
function Test-SinceKept { [Math]::Abs(((Get-Item -LiteralPath $leadFile).LastWriteTime - $since).TotalSeconds) -lt 2 }
$savedId = $env:CLAUDE_CODE_HOST_SESSION_ID
Reset-Lead
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Clear -All -MainRoot $fake
Assert-That '-Clear -All haengt no-starts an, Anmelde-Zeit bleibt' ((Test-SinceKept) -and @([System.IO.File]::ReadAllLines($leadFile)) -contains 'no-starts')
Reset-Lead
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -NoStarts -MainRoot $fake
Assert-That '-NoStarts: Anmelde-Zeit bleibt' ((Test-SinceKept) -and @([System.IO.File]::ReadAllLines($leadFile)) -contains 'no-starts')
Reset-Lead
$env:CLAUDE_CODE_HOST_SESSION_ID = 'local_1ead'
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Lead -MainRoot $fake
Assert-That '-Lead derselben Session: Anmelde-Zeit bleibt' (Test-SinceKept)
$env:CLAUDE_CODE_HOST_SESSION_ID = 'local_2ead'
$null = & pwsh -NoProfile -ExecutionPolicy Bypass -File $reg -Lead -MainRoot $fake
Assert-That '-Lead einer anderen Session: neue Anmelde-Zeit' ((-not (Test-SinceKept)) -and @([System.IO.File]::ReadAllLines($leadFile))[0] -eq 'local_2ead')
$env:CLAUDE_CODE_HOST_SESSION_ID = $savedId

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($failed -eq 0) { Write-Host 'register_sub_session_test: alle Faelle gruen' -ForegroundColor Green } else { Write-Host "register_sub_session_test: $failed Fehler" -ForegroundColor Red }
exit $failed
