#Requires -Version 5.1
# Test von scripts/lib/ps51_env.ps1: Startet pwsh ein Programm, das seinerseits Windows PowerShell 5.1 startet (git push -> prek ->
# Commit-Haken), erbt 5.1 den PSModulePath von pwsh und findet Autoload-Befehle wie Get-FileHash nicht. Nachgestellt wird genau diese
# Kette (pwsh -> cmd -> powershell): ohne die Bibliothek faellt der Befehl aus (Gegenprobe), mit ihr geht er, auch in einem 5.1-Kind.
# Aufruf: .\scripts\dev\ps51_env_test.ps1     Exit-Code = Anzahl roter Faelle. Nur Windows mit pwsh und powershell, kein Docker.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$fails = 0
$lib = Join-Path $PSScriptRoot '..\lib\ps51_env.ps1'
$pwsh = (Get-Command pwsh -CommandType Application | Select-Object -First 1).Source
$u8Bom = New-Object System.Text.UTF8Encoding($true)
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('ps51env_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $dir | Out-Null

# Probe in 5.1 hinter einem pwsh-Eltern mit cmd dazwischen (direkt aus pwsh gestartet raeumt pwsh den Pfad selbst auf).
function Invoke-Probe([string]$Body) {
    $probe = Join-Path $dir 'probe.ps1'
    [System.IO.File]::WriteAllText($probe, "`$ErrorActionPreference = 'Stop'`ntry {`n$Body`n} catch { Write-Output `"FEHLER: `$(`$_.Exception.Message)`"; exit 1 }`n", $u8Bom)
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $saved = $env:PSModulePath
    # Der aeussere pwsh setzt seinen eigenen PSModulePath selbst, gleich aus welcher PowerShell dieser Test laeuft.
    Remove-Item Env:PSModulePath
    try { $out = (& $pwsh -NoProfile -Command "cmd /c powershell -NoProfile -ExecutionPolicy Bypass -File `"$probe`"" 2>&1 | Out-String) }
    finally { $env:PSModulePath = $saved; $ErrorActionPreference = $prev }
    return @{ code = $LASTEXITCODE; out = $out.Trim() }
}
function Assert-Case([bool]$Ok, [string]$Name, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:fails++ }
}

try {
    $target = Join-Path $dir 'wert.txt'
    [System.IO.File]::WriteAllText($target, 'x')
    $hash = "Write-Output (Get-FileHash -LiteralPath '$target').Algorithm"
    $dot = ". '$((Resolve-Path -LiteralPath $lib -ErrorAction SilentlyContinue).Path)'"

    $r = Invoke-Probe $hash
    Assert-Case ($r.code -ne 0 -and $r.out -match 'Get-FileHash') 'Gegenprobe: ohne die Bibliothek fehlt Get-FileHash in 5.1 hinter pwsh' "(Exit $($r.code)): $($r.out)"
    $r = Invoke-Probe "$dot`n$hash"
    Assert-Case ($r.code -eq 0 -and $r.out -match 'SHA256') 'mit der Bibliothek geht Get-FileHash' "(Exit $($r.code)): $($r.out)"
    $child = Join-Path $dir 'kind.ps1'
    [System.IO.File]::WriteAllText($child, "$hash`n", $u8Bom)
    $r = Invoke-Probe "$dot`npowershell -NoProfile -ExecutionPolicy Bypass -File '$child'"
    Assert-Case ($r.code -eq 0 -and $r.out -match 'SHA256') 'ein 5.1-Kind erbt den bereinigten Pfad' "(Exit $($r.code)): $($r.out)"

    # Unter PowerShell 7 aendert die Bibliothek nichts.
    $r = & $pwsh -NoProfile -Command "`$a = `$env:PSModulePath; . '$((Resolve-Path -LiteralPath $lib -ErrorAction SilentlyContinue).Path)'; `$a -ceq `$env:PSModulePath"
    Assert-Case ("$r" -eq 'True') 'unter pwsh bleibt der PSModulePath unveraendert' "($r)"
} finally {
    Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
}

if ($fails -eq 0) { Write-Host 'PASS ps51_env_test' -ForegroundColor Green } else { Write-Host "ps51_env_test: $fails rot" -ForegroundColor Red }
exit $fails
