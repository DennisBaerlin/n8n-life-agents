#Requires -Version 7.6
# Fall-Tests von scripts/pipe_grep_lint.ps1 in Wegwerf-Baeumen: rot ist ein stilles grep am Ende einer Pipe (-q allein, mit
# weiteren Schaltern, als --quiet/--silent, auf einer Folgezeile), gruen bleiben grep aus Here-String oder Datei, ein lautes
# grep in der Pipe, ein Kommentar und Dateien ausserhalb von tests/.
# gate: manual (pipe_grep_lint ist auf dem Baum rot, solange tests/mock_github/update_cases.sh und tests/mock_runtime/cases.sh das Muster tragen; mit deren Umstellung kommen Lint und dieser Test als Haken in .pre-commit-config.yaml und diese Zeile entfaellt)
# Kein Docker, kein git. Usage: .\scripts\dev\pipe_grep_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
$fails = 0
$Lint = Join-Path $PSScriptRoot '..\pipe_grep_lint.ps1'
function Case([string]$Name, [string]$Body, [bool]$Red, [string]$Text = '', [string]$Rel = 'tests\mock_x\cases.sh') {
    Test-LintCase -Lint $Lint -Name $Name -Files @{ $Rel = "set -euo pipefail`n$Body`n" } -ExpectRed $Red -ExpectText $Text
}

Case 'printf | grep -q: rot' 'printf "%s" "$out" | grep -q treffer && pass a' $true 'cases.sh:2'
Case 'weitere Schalter vor und an -q: rot' 'tg_all | grep -E -iqF -- "$1"' $true 'cases.sh:2'
Case '--quiet und --silent: rot' "a | grep --quiet x`nb | grep --silent y" $true '2 Stelle(n)'
Case 'grep -q auf der Folgezeile der Pipe: rot' "jq -r .body `"`$LOG`" |`n  grep -q x" $true 'cases.sh:3'
Case 'in einem eval-Text: rot' "ok_if a 'printf `"%s`" `"`$out`" | grep -q x'" $true 'cases.sh:2'
Case 'grep -q aus Here-String: gruen' 'grep -qF -- "$1" <<<"$(tg_all)" && pass a' $false
Case 'grep -q auf einer Datei: gruen' 'grep -q x "$LOG" || fail a' $false
Case 'lautes grep in der Pipe, Laenge geprueft: gruen' '[ -n "$(a | grep x | grep -vxF y)" ]' $false
Case 'Kommentar nennt das Muster: gruen' '# nie: a | grep -q x' $false
Case 'ODER-Verknuepfung ist keine Pipe: gruen' 'a || grep -q x "$LOG"' $false
Case 'Datei ausserhalb von tests/: gruen' 'a | grep -q x' $false '' 'provisioning\x.sh'

if ($fails -eq 0) { Write-Host 'pipe_grep_lint_test: alle Faelle gruen' -ForegroundColor Green }
else { Write-Host "pipe_grep_lint_test: $fails Fall/Faelle rot" -ForegroundColor Red }
exit $fails
