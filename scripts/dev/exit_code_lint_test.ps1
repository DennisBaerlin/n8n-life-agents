#Requires -Version 7.6
# Fall-Tests von scripts/exit_code_lint.ps1 in Wegwerf-Baeumen: rot ist ein Exit-Code aus einer Zaehlung ohne Deckel auf 255
# (PowerShell und bash), gruen bleiben gedeckelte Zaehlungen, Vergleiche, feste Zahlen und weitergereichte Exit-Codes.
# gate: manual (Bestand von exit_code_lint liegt in Dateien offener S11-Branches; Verdrahtung samt Bestand im Verdrahtungs-Schritt nach den Merges, dann entfaellt diese Zeile)
# Kein Docker, kein git. Usage: .\scripts\dev\exit_code_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle (hoechstens 255).
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
$fails = 0
$Lint = Join-Path $PSScriptRoot '..\exit_code_lint.ps1'
function Case([string]$Name, [string]$Body, [bool]$Red, [string]$Rel = 'scripts\a_lint.ps1', [string]$Text = '') {
    Test-LintCase -Lint $Lint -Name $Name -Files @{ $Rel = $Body } -ExpectRed $Red -ExpectText $Text
}

Case 'exit $fails: rot' "`$fails = 0`nexit `$fails`n" $true 'scripts\a_lint.ps1' 'a_lint.ps1:2'
Case 'exit $errors.Count: rot' "exit `$errors.Count`n" $true 'scripts\a_lint.ps1' 'ohne Deckel'
Case 'exit ($hits): rot' "exit (`$hits)`n" $true 'scripts\a_lint.ps1' 'ohne Deckel'
Case 'exit mit Min(.., 255): gruen' "exit ([Math]::Min(`$fails, 255))`n" $false
Case 'exit als Vergleich: gruen' "exit ([int](`$fails -gt 0))`n" $false
Case 'exit $LASTEXITCODE: gruen' "exit `$LASTEXITCODE`n" $false
Case 'exit 1: gruen' "exit 1`n" $false
Case 'exit $rc (keine Zaehlung): gruen' "exit `$rc`n" $false
Case 'Test-Datei unter tests: rot' "exit `$failed`n" $true 'tests\x\run.ps1' 'ohne Deckel'
Case 'bash exit "$fails": rot' "fails=0`nexit `"`$fails`"`n" $true 'tests\x\cases.sh' 'cases.sh:2'
Case 'bash exit $FAIL: rot' "exit `$FAIL`n" $true 'tests\x\cases.sh' 'ohne Deckel'
Case 'bash gedeckelt: gruen' "exit `$(( fails > 255 ? 255 : fails ))`n" $false 'tests\x\cases.sh'
Case 'bash Vergleich: gruen' "[ `"`$fails`" -eq 0 ]`n" $false 'tests\x\cases.sh'
Case 'bash exit im Kommentar: gruen' "# exit `$fails`n" $false 'tests\x\cases.sh'
Case 'Datei ausserhalb von scripts/tests: gruen' "exit `$fails`n" $false 'packages\x\build\a.ps1'

if ($fails -eq 0) { Write-Host 'exit_code_lint_test: alle Faelle gruen' -ForegroundColor Green }
else { Write-Host "exit_code_lint_test: $fails Fall/Faelle rot" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
