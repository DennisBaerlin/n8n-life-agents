#Requires -Version 7.6
# Fall-Tests von scripts/ps_trap_lint.ps1 in Wegwerf-Baeumen, je Regel ein roter und ein gruener Fall.
# gate: manual (Bestand von ps_trap_lint liegt in Dateien offener S11-Branches; Verdrahtung samt Bestand im Verdrahtungs-Schritt nach den Merges, dann entfaellt diese Zeile)
# Kein Docker, kein git. Usage: .\scripts\dev\ps_trap_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle (hoechstens 255).
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
$fails = 0
$Lint = Join-Path $PSScriptRoot '..\ps_trap_lint.ps1'
function Case([string]$Name, [hashtable]$Files, [bool]$Red, [string]$Text = '') {
    Test-LintCase -Lint $Lint -Name $Name -Files $Files -ExpectRed $Red -ExpectText $Text
}
$enc = "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8`n"

# (O) Sort-Object ohne Ordinal im Build
Case 'O Sort-Object im Build: rot' @{ 'packages\x\build\a.ps1' = "`$n | Sort-Object Name`n" } $true '(O)'
Case 'O Sort-Object in scripts/build: rot' @{ 'scripts\build\lib\a.ps1' = "`$n | Sort-Object`n" } $true '(O)'
Case 'O Ordinal-Sortierung: gruen' @{ 'packages\x\build\a.ps1' = "[Array]::Sort(`$k, [StringComparer]::Ordinal)`n" } $false
Case 'O Sort-Object ausserhalb des Builds: gruen' @{ 'scripts\a.ps1' = $enc + "`$n | Sort-Object Name`n" } $false

# (P) pwsh-Aufruf ohne -NoProfile
Case 'P pwsh ohne -NoProfile: rot' @{ 'scripts\a.ps1' = $enc + "pwsh -File x.ps1`n" } $true '(P)'
Case 'P pwsh.exe ohne -NoProfile: rot' @{ 'scripts\dev\a_test.ps1' = $enc + "& pwsh.exe -c 'exit 1'`n" } $true '(P)'
Case 'P pwsh mit -NoProfile: gruen' @{ 'scripts\a.ps1' = $enc + "pwsh -NoProfile -File x.ps1`n" } $false

# (E) natives Programm ohne OutputEncoding am Skript-Anfang
Case 'E git ohne OutputEncoding: rot' @{ 'scripts\a.ps1' = "git status`n" } $true '(E)'
Case 'E psql in Test ohne OutputEncoding: rot' @{ 'scripts\dev\a_test.ps1' = "& psql -c 'select 1'`n" } $true '(E)'
Case 'E mit OutputEncoding: gruen' @{ 'scripts\a.ps1' = $enc + "git status`n" } $false
Case 'E eingebundene Datei ausserhalb von lib: gruen' @{ 'scripts\dev\state.ps1' = "function Get-S { git status }`n"; 'scripts\dev\a_test.ps1' = $enc + ". (Join-Path `$PSScriptRoot 'state.ps1')`nGet-S`n" } $false
Case 'E Bibliothek (lib) wird eingebunden: gruen' @{ 'scripts\lib\a.ps1' = "function Get-F { git status }`n"; 'scripts\b.ps1' = $enc + "Get-F`n" } $false

# (A) Start-Process -ArgumentList verbindet roh
Case 'A Start-Process -ArgumentList: rot' @{ 'scripts\a.ps1' = $enc + "Start-Process x.exe -ArgumentList @('a b', 'c')`n" } $true '(A)'
Case 'A ueber ConvertTo-NativeArgLine: gruen' @{ 'scripts\a.ps1' = $enc + "Start-Process x.exe -ArgumentList (ConvertTo-NativeArgLine @('a b'))`n" } $false
Case 'A Start-Process ohne Argumente: gruen' @{ 'scripts\a.ps1' = $enc + "Start-Process x.exe`n" } $false

# (T) tote Funktion / Helper-Schalter ohne Aufrufer im ganzen Baum
$lib = "function Get-Used { param([switch]`$Fast) 1 }`nfunction Get-Unused { 2 }`n"
Case 'T Funktion ohne Aufrufer: rot' @{ 'scripts\lib\a.ps1' = $lib; 'scripts\b.ps1' = $enc + ". ./lib/a.ps1`nGet-Used -Fast`n" } $true 'Get-Unused'
Case 'T Schalter, den niemand setzt: rot' @{ 'scripts\lib\a.ps1' = "function Get-Used { param([switch]`$Fast) 1 }`n"; 'scripts\b.ps1' = $enc + "Get-Used`n" } $true '-Fast'
Case 'T alles benutzt: gruen' @{ 'scripts\lib\a.ps1' = "function Get-Used { param([switch]`$Fast) 1 }`n"; 'scripts\b.ps1' = $enc + "Get-Used -Fast`n" } $false
Case 'T Aufruf aus einer yml-Datei zaehlt: gruen' @{ 'scripts\lib\a.ps1' = "function Get-Used { 1 }`n"; '.github\workflows\x.yml' = "run: pwsh -NoProfile -c '. ./scripts/lib/a.ps1; Get-Used'`n" } $false
Case 'T Build-Funktion einer Build-Def (Entdeckung per Syntaxbaum): gruen' @{ 'packages\x\build\workflows\tools\a.ps1' = "function Build-A { 1 }`n" } $false
Case 'T Hilfsfunktion in einer Build-Def ohne Aufrufer: rot' @{ 'packages\x\build\workflows\tools\a.ps1' = "function Build-A { 1 }`nfunction Get-Hilfe { 2 }`n" } $true 'Get-Hilfe'
Case 'T Aufruf nur in derselben Datei zaehlt: gruen' @{ 'packages\x\build\a.ps1' = "function Get-Inner { 1 }`nfunction Get-Outer { Get-Inner }`n"; 'scripts\b.ps1' = $enc + "Get-Outer`n" } $false

if ($fails -eq 0) { Write-Host 'ps_trap_lint_test: alle Faelle gruen' -ForegroundColor Green }
else { Write-Host "ps_trap_lint_test: $fails Fall/Faelle rot" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
