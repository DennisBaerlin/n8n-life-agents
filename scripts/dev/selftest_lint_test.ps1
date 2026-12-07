#Requires -Version 7.6
# Fall-Tests von scripts/selftest_lint.ps1 in Wegwerf-Baeumen, je Regel mindestens ein roter und ein gruener Fall.
# gate: manual (Bestand von selftest_lint ist auf main noch rot; Verdrahtung samt Bestand im Verdrahtungs-Schritt nach den S11-Merges, dann entfaellt diese Zeile)
# Kein Docker, kein git. Usage: .\scripts\dev\selftest_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle (hoechstens 255).
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
$fails = 0
$Lint = Join-Path $PSScriptRoot '..\selftest_lint.ps1'
function Case([string]$Name, [hashtable]$Files, [bool]$Red, [string]$Text = '') {
    Test-LintCase -Lint $Lint -Name $Name -Files $Files -ExpectRed $Red -ExpectText $Text
}
$db = 'tests\db\x\test_fn_a.sql'
$pass = "BEGIN;`nDO `$`$ BEGIN`n  IF (SELECT 1) <> 1 THEN RAISE EXCEPTION 'FAIL a'; END IF;`n  RAISE NOTICE 'PASS a';`nEND `$`$;`nROLLBACK;`n"

# (D1) Testdatei ohne bedingte Pruefung
Case 'D1 nur Notice, keine Pruefung: rot' @{ $db = "DO `$`$ BEGIN PERFORM 1; RAISE NOTICE 'PASS a'; END `$`$;" } $true 'keine Pruefung'
Case 'D1 Pruefung im Kommentar zaehlt nicht: rot' @{ $db = "-- RAISE EXCEPTION 'FAIL'`nDO `$`$ BEGIN RAISE NOTICE 'PASS a'; END `$`$;" } $true 'keine Pruefung'
Case 'D1 ASSERT zaehlt als Pruefung: gruen' @{ $db = "DO `$`$ BEGIN ASSERT 1 = 1, 'FAIL a'; RAISE NOTICE 'PASS a'; END `$`$;" } $false
# (D2) Testdatei ohne PASS-Notice
Case 'D2 ohne PASS-Notice: rot' @{ $db = "DO `$`$ BEGIN IF 1 <> 1 THEN RAISE EXCEPTION 'FAIL a'; END IF; END `$`$;" } $true 'PASS-Notice'
Case 'D2 normale Datei: gruen' @{ $db = $pass } $false
# (D3) alle Pruefungen eines Blocks in einer Schleife ueber eine Abfrage (leere Menge = gruen)
$loop = "DO `$`$ DECLARE r record; BEGIN`n  FOR r IN SELECT * FROM finance.accounts LOOP`n    IF r.x < 0 THEN RAISE EXCEPTION 'FAIL %', r.id; END IF;`n  END LOOP;`n  RAISE NOTICE 'PASS a';`nEND `$`$;"
Case 'D3 Pruefung nur in Abfrage-Schleife: rot' @{ $db = $loop } $true 'Schleife'
$guard = $loop.Replace("BEGIN`n  FOR", "BEGIN`n  IF NOT EXISTS (SELECT 1 FROM finance.accounts) THEN RAISE EXCEPTION 'FAIL leer'; END IF;`n  FOR")
Case 'D3 mit Nicht-leer-Pruefung davor: gruen' @{ $db = $guard } $false
$intLoop = "DO `$`$ BEGIN FOR i IN 1..3 LOOP IF i < 0 THEN RAISE EXCEPTION 'FAIL'; END IF; END LOOP; RAISE NOTICE 'PASS a'; END `$`$;"
Case 'D3 Zahlen-Schleife ist keine Bestands-Schleife: gruen' @{ $db = $intLoop } $false
# (D4) PASS-Notice in einem Block ohne jede Pruefung
$d4 = $pass + "DO `$`$ BEGIN PERFORM 1; RAISE NOTICE 'PASS b'; END `$`$;`n"
Case 'D4 PASS ohne Pruefung im selben Block: rot' @{ $db = $d4 } $true 'ohne Pruefung'
Case 'D4 Datei ausserhalb tests/db: gruen' @{ 'tests\util\x.sql' = "DO `$`$ BEGIN RAISE NOTICE 'PASS'; END `$`$;" } $false

# (K) konstante Pruefung in PowerShell-Tests
$at = "function Assert-That(`$name, [bool]`$ok) { if (`$ok) { 'PASS' } else { `$script:f++ } }`n"
Case 'K Assert-That mit $true: rot' @{ 'scripts\dev\a_test.ps1' = $at + "Assert-That 'geht' `$true" } $true 'konstante Pruefung'
Case 'K benannt -ok $true: rot' @{ 'scripts\dev\a_test.ps1' = $at + "Assert-That -name 'geht' -ok `$true" } $true 'konstante Pruefung'
Case 'K if ($true): rot' @{ 'scripts\dev\a_test.ps1' = "if (`$true) { Write-Host PASS }" } $true 'konstante Pruefung'
Case 'K Assert-That mit Ausdruck: gruen' @{ 'scripts\dev\a_test.ps1' = $at + "Assert-That 'geht' (`$LASTEXITCODE -eq 0)" } $false
$ac = "function Assert-Case(`$name, [bool]`$expectBlocked) { `$got = Invoke-X; if (`$got -ne `$expectBlocked) { `$script:f++ } }`n"
Case 'K $true als erwarteter Wert: gruen' @{ 'scripts\dev\a_test.ps1' = $ac + "Assert-Case 'x' `$true" } $false

# (L) Lint ohne Selbsttest / Selbsttest ohne roten oder gruenen Fall
$lintBody = "param([string]`$Root)`nexit 0`n"
Case 'L Lint ohne Selbsttest: rot' @{ 'scripts\foo_lint.ps1' = $lintBody } $true 'kein Selbsttest'
Case 'L eingebauter Selbst-Assert zaehlt: gruen' @{ 'scripts\foo_lint.ps1' = "`$e.Add('FOO SELBST-ASSERT a: erwartet 1')`n" } $false
$tBoth = "function Case(`$n, `$f, [bool]`$Red) { Test-LintCase -Lint x -Name `$n -Files `$f -ExpectRed `$Red }`nCase 'a' @{} `$true`nCase 'b' @{} `$false`n"
Case 'L Selbsttest mit rot und gruen: gruen' @{ 'scripts\foo_lint.ps1' = $lintBody; 'scripts\dev\foo_lint_test.ps1' = $tBoth } $false
$tRedOnly = "function Case(`$n, `$f, [bool]`$Red) { Test-LintCase -Lint x -Name `$n -Files `$f -ExpectRed `$Red }`nCase 'a' @{} `$true`n"
Case 'L Selbsttest nur mit roten Faellen: rot' @{ 'scripts\foo_lint.ps1' = $lintBody; 'scripts\dev\foo_lint_test.ps1' = $tRedOnly } $true 'gruenen Fall'
$tDirect = "Test-LintCase -Lint x -Name a -ExpectRed `$false`n"
Case 'L direkter Aufruf nur gruen: rot' @{ 'scripts\foo_lint.ps1' = $lintBody; 'scripts\dev\foo_lint_test.ps1' = $tDirect } $true 'roten Fall'

# (A) Ausnahmeliste nur gelesen, wenn vorhanden (fehlende Datei = still leer)
$al = "`$allowPath = Join-Path `$RepoRoot 'scripts/build/foo_allowlist.json'`nif (Test-Path `$allowPath) { `$a = Get-Content `$allowPath }`n"
Case 'A Test-Path vor Ausnahmeliste: rot' @{ 'scripts\foo.ps1' = $al } $true 'Ausnahmeliste'
Case 'A fehlende Liste bricht ab: gruen' @{ 'scripts\foo.ps1' = $al.Replace('if (Test-Path $allowPath)', 'if (-not (Test-Path $allowPath)) { throw "fehlt" }; if ($true)') } $false
Case 'A Test-Path auf andere Datei: gruen' @{ 'scripts\foo.ps1' = "`$p = Join-Path `$R 'x.json'`nif (Test-Path `$p) { 1 }`n" } $false

# (W) fester Sleep in Tests statt Warten auf eine Bedingung
Case 'W sleep in Shell-Test: rot' @{ 'tests\mock_x\cases.sh' = "start_x`nsleep 3`ncheck_x`n" } $true 'fester Sleep'
Case 'W sleep in Warte-Schleife: gruen' @{ 'tests\mock_x\cases.sh' = "until ready; do`n  sleep 0.2`ndone`n" } $false
Case 'W sleep im Kommentar: gruen' @{ 'tests\mock_x\cases.sh' = "# sleep 3 waere falsch`n" } $false
Case 'W Start-Sleep in PowerShell-Test: rot' @{ 'scripts\dev\a_test.ps1' = "Start-Sleep -Seconds 2`n" } $true 'fester Sleep'
Case 'W Start-Sleep in while: gruen' @{ 'scripts\dev\a_test.ps1' = "while (-not (Test-Path x)) { Start-Sleep -Milliseconds 100 }`n" } $false
Case 'W Start-Sleep ausserhalb der Tests: gruen' @{ 'scripts\a.ps1' = "Start-Sleep -Seconds 2`n" } $false

# (S) Skip-Ausgabe ohne Baustein Skip-TestCase
Case 'S SKIP per Write-Host: rot' @{ 'scripts\dev\a_test.ps1' = "Write-Host 'SKIP kein Docker'; exit 0`n" } $true 'Skip-TestCase'
Case 'S Skip ueber den Baustein: gruen' @{ 'scripts\dev\a_test.ps1' = "Skip-TestCase -Reason Docker-Verbund 'kein Docker'`n" } $false
Case 'S SKIP nur im Kommentar: gruen' @{ 'scripts\dev\a_test.ps1' = "# SKIP gibt es hier nicht`n" } $false

if ($fails -eq 0) { Write-Host 'selftest_lint_test: alle Faelle gruen' -ForegroundColor Green }
else { Write-Host "selftest_lint_test: $fails Fall/Faelle rot" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
