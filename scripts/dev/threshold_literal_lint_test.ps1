#Requires -Version 7.6
# Fehl- und Gutfaelle von scripts/threshold_literal_lint.ps1 in einem Wegwerf-Baum (-Root): eine neue feste Schwelle in einem
# Vergleich oder Intervall einer R__-fn muss rot werden; triviale Werte (0, 1, -1), Zahlen in Kommentaren, Texten und CHECK-
# Klauseln, JSON-Index (->, ->>) und benannte Argumente (=>) gruen; begruendeter Eintrag gruen; Eintrag ohne Fund, mit falscher
# Anzahl, ohne bekannten Grund oder doppelt rot. Kein Docker, kein git-Schreibzugriff.
# Usage: .\scripts\dev\threshold_literal_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = Join-Path $PSScriptRoot '..\threshold_literal_lint.ps1'
$fails = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')

$fnPath = 'packages\x\db\migrations\R__fn_x.sql'
function New-Fn([string]$Body) {
    return "CREATE OR REPLACE FUNCTION x.fn_x(p date) RETURNS boolean LANGUAGE plpgsql AS `$`$`nBEGIN`n$Body`nEND;`n`$`$;`n"
}
function New-Allow([string[]]$Entries) { return "{ `"allow`": [ $($Entries -join ', ') ] }" }
function Test-Case([string]$Name, [hashtable]$Files, [bool]$ExpectRed, [string]$ExpectText = '') {
    Test-LintCase -Lint $lint -Name $Name -Files $Files -ExpectRed $ExpectRed -ExpectText $ExpectText
}
$entry45 = '{ "file": "packages/x/db/migrations/R__fn_x.sql", "literal": "cmp 45", "count": 1, "reason": "law: Frist laut Gesetz" }'

Test-Case 'Neue Schwelle im Vergleich ist rot' @{ $fnPath = (New-Fn 'RETURN current_date - p > 45;') } $true 'cmp 45'
Test-Case 'Neue Schwelle links vom Vergleich ist rot' @{ $fnPath = (New-Fn 'RETURN 45 < current_date - p;') } $true 'cmp 45'
Test-Case 'Neues Intervall ist rot' @{ $fnPath = (New-Fn "RETURN p < now() - interval '14 days';") } $true "interval 14 days"
Test-Case 'Intervall per Cast ist rot' @{ $fnPath = (New-Fn "RETURN p < now() - '30 days'::interval;") } $true "interval 30 days"
Test-Case 'make_interval ist rot' @{ $fnPath = (New-Fn 'RETURN p < now() - make_interval(days => 7);') } $true 'interval 7 days'
Test-Case 'BETWEEN ist rot' @{ $fnPath = (New-Fn 'RETURN extract(hour FROM now()) BETWEEN 9 AND 20;') } $true 'cmp 20'
Test-Case 'Intervall mit zwei Einheiten ist rot' @{ $fnPath = (New-Fn "RETURN p < now() - interval '4 hours 30 minutes';") } $true 'interval 4 hours 30 minutes'
Test-Case 'Kurze Einheit mons ist rot' @{ $fnPath = (New-Fn "RETURN p < now() - interval '2 mons';") } $true 'interval 2 months'
Test-Case 'SQL-Standard-Form interval n day ist rot' @{ $fnPath = (New-Fn "RETURN p < now() - interval '3' day;") } $true 'interval 3 days'
Test-Case 'Multiplikation mit Intervall ist rot' @{ $fnPath = (New-Fn "RETURN p < now() - 14 * interval '1 day';") } $true 'interval 14 days'
Test-Case 'Intervall mal Zahl ist rot' @{ $fnPath = (New-Fn "RETURN p < now() - interval '1 hour' * 6;") } $true 'interval 6 hours'
Test-Case 'make_interval positionell ist rot' @{ $fnPath = (New-Fn 'RETURN p < now() - make_interval(0, 0, 0, 7);') } $true 'interval 7 days'
Test-Case 'Hochkomma im Dollar-Text verdeckt nichts' @{ $fnPath = (New-Fn "PERFORM `$q`$ it's `$q`$;`nRETURN current_date - p > 45;") } $true 'cmp 45'
Test-Case 'Hochkomma im Dollar-Text ist selbst rot' @{ $fnPath = (New-Fn "PERFORM `$q`$ it's `$q`$;`nRETURN true;") } $true 'offener'
Test-Case 'Dynamisches SQL im Dollar-Block wird gescannt' @{ $fnPath = (New-Fn "EXECUTE `$q`$ SELECT 1 WHERE now() - interval '9 days' > now() `$q`$;`nRETURN true;") } $true 'interval 9 days'
Test-Case 'E-Text mit Backslash-Hochkomma verdeckt nichts' @{ $fnPath = (New-Fn "PERFORM E'it\'s';`nRETURN current_date - p > 45;") } $true 'cmp 45'
Test-Case '1.0 ist trivial' @{ $fnPath = (New-Fn 'RETURN p::text::numeric > 1.0;') } $false
Test-Case 'Triviale Werte sind gruen' @{ $fnPath = (New-Fn "RETURN (current_date - p) > 0 AND p >= 1 AND 0 < 1 AND p - interval '1 day' > p - interval '0 days';") } $false
Test-Case 'Kommentar, Text und RAISE sind gruen' @{ $fnPath = (New-Fn "-- frueher > 45`n/* > 30 */`nRAISE NOTICE 'Wert > 99';`nRETURN true;") } $false
Test-Case 'CHECK-Klausel ist gruen' @{ 'packages\x\db\x.tables_init.sql' = "CREATE TABLE IF NOT EXISTS x.t (n text CHECK (length(n) <= 200), m int CHECK (m BETWEEN 2 AND 9));" } $false
Test-Case 'JSON-Index und benanntes Argument sind gruen' @{ $fnPath = (New-Fn "RETURN (p::text::jsonb ->> 2) IS NULL AND x.fn_y(p_days => 30) AND (p::text::jsonb -> 3) IS NULL;") } $false
Test-Case 'V__-Migration ist nicht im Umfang' @{ 'packages\x\db\migrations\V001__x.sql' = (New-Fn 'RETURN current_date - p > 45;') } $false
Test-Case 'Begruendeter Eintrag ist gruen' @{ $fnPath = (New-Fn 'RETURN current_date - p > 45;'); 'scripts\build\threshold_literal_allowlist.json' = (New-Allow @($entry45)) } $false
Test-Case 'Eintrag ohne Fund ist rot' @{ $fnPath = (New-Fn 'RETURN true;'); 'scripts\build\threshold_literal_allowlist.json' = (New-Allow @($entry45)) } $true 'ORPHAN'
Test-Case 'Falsche Anzahl ist rot' @{ $fnPath = (New-Fn 'RETURN current_date - p > 45 OR p - current_date > 45;'); 'scripts\build\threshold_literal_allowlist.json' = (New-Allow @($entry45)) } $true 'count'
Test-Case 'Eintrag ohne bekannten Grund ist rot' @{ $fnPath = (New-Fn 'RETURN current_date - p > 45;'); 'scripts\build\threshold_literal_allowlist.json' = (New-Allow @($entry45.Replace('law:', 'weil:'))) } $true 'reason'
Test-Case 'Doppelter Eintrag ist rot' @{ $fnPath = (New-Fn 'RETURN current_date - p > 45;'); 'scripts\build\threshold_literal_allowlist.json' = (New-Allow @($entry45, $entry45)) } $true 'doppelt'
Test-LintCase -Lint $lint -Name 'Baseline nennt den fehlenden Eintrag' -Files @{ $fnPath = (New-Fn 'RETURN current_date - p > 45;') } -ExpectRed $false -ExpectText '"literal": "cmp 45"' -LintArgs @('-Baseline')
Test-LintCase -Lint $lint -Name 'Baseline meldet ORPHAN und ist dann rot' -Files @{ $fnPath = (New-Fn 'RETURN true;'); 'scripts\build\threshold_literal_allowlist.json' = (New-Allow @($entry45)) } -ExpectRed $true -ExpectText 'ORPHAN' -LintArgs @('-Baseline')

if ($fails -eq 0) { Write-Host 'threshold_literal_lint_test: alle Faelle bestanden' }
exit $fails
