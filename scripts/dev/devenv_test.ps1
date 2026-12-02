#Requires -Version 7.6
# devenv_test.ps1 -- Test-PathListHasFolder (scripts/lib/devenv.ps1): setup_dev_env 5b erkennt, dass pwsh frisch von setup.cmd
# installiert ist (im gespeicherten PATH, im laufenden Prozess noch nicht). Die Entscheidung haengt allein an dieser Funktion.
# Kein Docker, kein Netz, nichts wird installiert.
# Aufruf: .\scripts\dev\devenv_test.ps1     Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\devenv.ps1')
$fails = 0
function Check([string]$Name, [bool]$Ok) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name" -ForegroundColor Red; $script:fails++ }
}
$pwshHome = 'C:\Program Files\PowerShell\7'
Check 'Ordner steht in der Liste' (Test-PathListHasFolder "C:\Windows;$pwshHome;C:\Tools" $pwshHome)
Check 'Backslash am Ende der Liste zaehlt nicht' (Test-PathListHasFolder "C:\Windows;$pwshHome\;C:\Tools" $pwshHome)
Check 'Backslash am Ende des Ordners zaehlt nicht' (Test-PathListHasFolder "C:\Windows;$pwshHome" "$pwshHome\")
Check 'Gross-/Kleinschreibung zaehlt nicht' (Test-PathListHasFolder "C:\Windows;C:\PROGRAM FILES\powershell\7" $pwshHome)
Check 'Ordner fehlt' (-not (Test-PathListHasFolder 'C:\Windows;C:\Tools' $pwshHome))
Check 'ein Ordner, der nur ein Anfang ist, zaehlt nicht' (-not (Test-PathListHasFolder 'C:\Program Files\PowerShell\7-preview;C:\Tools' $pwshHome))
Check 'leere Eintraege (zwei Strichpunkte) stoeren nicht' (Test-PathListHasFolder ";;$pwshHome;;" $pwshHome)
Check 'leere Liste' (-not (Test-PathListHasFolder '' $pwshHome))
Check 'leerer Ordner passt nie auf einen leeren Eintrag' (-not (Test-PathListHasFolder ';;' ''))
if ($fails -eq 0) { Write-Host 'PASS devenv_test' -ForegroundColor Green } else { Write-Host "FAIL devenv_test ($fails)" -ForegroundColor Red }
exit $fails
