#Requires -Version 7.6
# Fall-Tests von scripts/test_iban_lint.ps1 in Wegwerf-Baeumen: rot ist eine gueltige IBAN ausserhalb des Vorrats (am Stueck,
# in Vierergruppen, in JSON), gruen bleiben Vorrat, falsche Pruefziffer, Kleinbuchstaben und laengere Zeichenketten.
# Die Nummern rechnet der Test zur Laufzeit aus erfundenen Ziffernfolgen, damit hier keine gueltige IBAN als Text steht.
# gate: manual (test_iban_lint ist auf dem Baum rot, solange Testdaten gueltige IBAN ausserhalb des Vorrats tragen; mit deren Umstellung kommen Lint und dieser Test als Haken in .pre-commit-config.yaml und diese Zeile entfaellt)
# Kein Docker, kein git. Usage: .\scripts\dev\test_iban_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
$fails = 0
$Lint = Join-Path $PSScriptRoot '..\test_iban_lint.ps1'

function New-Iban([string]$Country, [string]$Bban, [int]$Offset = 0) {
    $rem = 0
    foreach ($ch in ($Bban + $Country + '00').ToCharArray()) {
        $v = if ($ch -ge '0' -and $ch -le '9') { [int]$ch - 48 } else { [int]$ch - 55 }
        $rem = if ($v -ge 10) { ($rem * 100 + $v) % 97 } else { ($rem * 10 + $v) % 97 }
    }
    $check = ((98 - $rem) + $Offset - 2) % 97 + 2
    return $Country + $check.ToString('00') + $Bban
}
function Split4([string]$s) { return ($s -replace '(.{4})(?=.)', '$1 ') }

$stock = New-Iban 'DE' '000000000000000011'
$other = New-Iban 'DE' '000000000000000022'
$wrong = New-Iban 'DE' '000000000000000022' 1
$foreign = New-Iban 'NL' 'TEST0000000033'
$readme = "| Art | Vorrat |`n|---|---|`n| IBAN | ``$(Split4 $stock)`` |`n"
function Case([string]$Name, [string]$Rel, [string]$Body, [bool]$Red, [string]$Text = '') {
    Test-LintCase -Lint $Lint -Name $Name -Files @{ 'tests\fixtures\README.md' = $readme; $Rel = $Body } -ExpectRed $Red -ExpectText $Text
}

Case 'gueltige IBAN ausserhalb des Vorrats: rot' 'tests\db\finance\test_x.sql' "SELECT 1;`nSELECT '$other';`n" $true 'test_x.sql:2'
Case 'in Vierergruppen: rot' 'tests\db\finance\test_x.sql' "SELECT '$(Split4 $other)';`n" $true 'test_x.sql:1'
Case 'in JSON, anderes Land: rot' 'tests\agent\finance\x_cases.json' "{`"iban`": `"$foreign`"}`n" $true 'x_cases.json:1'
Case 'die Meldung nennt die Nummer nicht' 'tests\db\finance\test_x.sql' "SELECT '$other';`n" $true 'gueltige IBAN ausserhalb des Vorrats (tests/fixtures/README.md) ->'
Case 'aus dem Vorrat, am Stueck und gruppiert: gruen' 'tests\db\finance\test_x.sql' "SELECT '$stock', '$(Split4 $stock)';`n" $false
Case 'falsche Pruefziffer: gruen' 'tests\db\finance\test_x.sql' "SELECT '$wrong';`n" $false
Case 'Kleinbuchstaben und laengere Kette: gruen' 'tests\db\finance\test_x.sql' "SELECT '$($other.ToLowerInvariant())', 'X${other}Y', 'AB12';`n" $false
Case 'Datei ausserhalb von tests/: gruen' 'scripts\x.sql' "SELECT '$other';`n" $false

if ($fails -eq 0) { Write-Host 'test_iban_lint_test: alle Faelle gruen' -ForegroundColor Green }
else { Write-Host "test_iban_lint_test: $fails Fall/Faelle rot" -ForegroundColor Red }
exit $fails
