#Requires -Version 7.6
# Fall-Tests von scripts/test_catch_lint.ps1 in Wegwerf-Baeumen: welcher Pruefpunkt gilt als tot (Faenger wirft nie, eigene
# Meldung passt auf das Muster des Faengers, RAISE aus einem inneren Block) und was bleibt gruen (Merker, enger Faenger,
# Faenger wirft anderes weiter, Weiterreich-Muster, CASE-Ausdruck, Kommentar und Text-Literal).
# Kein Docker, kein git. Usage: .\scripts\dev\test_catch_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
$fails = 0
$Lint = Join-Path $PSScriptRoot '..\test_catch_lint.ps1'
function Sql([string]$Body) { return "BEGIN;`nDO `$`$`nDECLARE v_hit BOOLEAN := false; v_r jsonb;`nBEGIN`n$Body`nEND `$`$;`nROLLBACK;`n" }
function Case([string]$Name, [string]$Body, [bool]$Red, [string]$Text = '') {
    Test-LintCase -Lint $Lint -Name $Name -Files @{ 'tests\db\core\test_x.sql' = (Sql $Body) } -ExpectRed $Red -ExpectText $Text
}

Case 'Faenger wirft nie (THEN NULL): rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [a]: haette werfen sollen';
  EXCEPTION WHEN OTHERS THEN NULL;
  END;
'@ $true 'test_x.sql:7'
Case 'Faenger setzt nur einen Merker, RAISE im Rumpf: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [a]: haette werfen sollen';
  EXCEPTION WHEN others THEN v_hit := true;
  END;
'@ $true 'der Faenger wirft nie'
Case 'eigene Meldung passt auf das LIKE-Muster des Faengers: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: Schreiben auf closed-Konto haette scheitern muessen';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE '%closed%' THEN RAISE NOTICE 'PASS';
    ELSE RAISE EXCEPTION 'FAIL [guard]: falscher Fehler: %', SQLERRM; END IF;
  END;
'@ $true "'%closed%'"
Case 'raise_exception faengt die eigene Meldung ebenso: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: Schreiben auf closed-Konto haette scheitern muessen';
  EXCEPTION WHEN raise_exception THEN NULL;
  END;
'@ $true "der Faenger wirft nie"
Case 'raise_exception in einer OR-Liste: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: Schreiben auf closed-Konto haette scheitern muessen';
  EXCEPTION WHEN check_violation OR raise_exception THEN v_hit := true;
  END;
'@ $true "der Faenger wirft nie"
Case 'SQLSTATE P0001: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: Schreiben auf closed-Konto haette scheitern muessen';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;
'@ $true "der Faenger wirft nie"
Case 'raise_exception geschluckt, erst der naechste Zweig wirft: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: haette scheitern muessen';
  EXCEPTION WHEN raise_exception THEN NULL;
    WHEN OTHERS THEN RAISE;
  END;
'@ $true "der Faenger wirft nie"
Case 'enger Zweig wirft, OTHERS schluckt: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: haette scheitern muessen';
  EXCEPTION WHEN check_violation THEN RAISE EXCEPTION 'FAIL [guard]: falscher Fehler';
    WHEN OTHERS THEN v_hit := true;
  END;
'@ $true "der Faenger wirft nie"
Case 'enger Zweig schluckt, OTHERS wirft weiter: gruen' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: haette scheitern muessen';
  EXCEPTION WHEN check_violation THEN NULL;
    WHEN OTHERS THEN RAISE;
  END;
'@ $false
Case 'enger Faenger mit eigenem inneren WHEN OTHERS: gruen' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: haette scheitern muessen';
  EXCEPTION WHEN check_violation THEN
    BEGIN PERFORM 2; EXCEPTION WHEN OTHERS THEN NULL; END;
  END;
'@ $false
Case 'CASE und EXIT WHEN im Faenger sind keine Zweige: gruen' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: haette scheitern muessen';
  EXCEPTION WHEN OTHERS THEN
    LOOP EXIT WHEN true; END LOOP;
    PERFORM CASE WHEN true THEN 1 ELSE 2 END;
    RAISE;
  END;
'@ $false
Case 'Meldung als E-Literal: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION E'FAIL [guard]:\n%', 1;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;
'@ $true "der Faenger wirft nie"
Case 'E-Literal passt auf das Muster des Faengers: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION E'FAIL [guard]: closed\n%', 1;
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE '%closed%' THEN NULL; ELSE RAISE; END IF;
  END;
'@ $true "'%closed%'"
Case 'ILIKE-Muster passt auf die eigene Meldung: rot' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [guard]: Schreiben auf closed-Konto haette scheitern muessen';
  EXCEPTION WHEN others THEN
    IF SQLERRM ILIKE '%CLOSED%' THEN RAISE NOTICE 'PASS';
    ELSE RAISE EXCEPTION 'FAIL [guard]: falscher Fehler: %', SQLERRM; END IF;
  END;
'@ $true "'%CLOSED%'"
Case 'RAISE aus innerem Block ohne Faenger faellt in den aeusseren: rot' @'
  BEGIN
    BEGIN
      RAISE EXCEPTION 'FAIL [innen]';
    END;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;
'@ $true
Case 'Merker im Faenger, Pruefung nach dem Block: gruen' @'
  BEGIN
    PERFORM 1;
  EXCEPTION WHEN OTHERS THEN v_hit := true;
  END;
  IF NOT v_hit THEN RAISE EXCEPTION 'FAIL [a]: haette werfen sollen'; END IF;
'@ $false
Case 'enger Faenger (check_violation): gruen' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [a]: CHECK haette ablehnen muessen';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
'@ $false
Case 'Faenger erkennt den erwarteten Fehler am Muster und wirft sonst: gruen' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [a]: haette RAISE werfen muessen';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE '%not found%' THEN RAISE NOTICE 'PASS';
    ELSE RAISE EXCEPTION 'FAIL [a]: falscher Fehler: %', SQLERRM; END IF;
  END;
'@ $false
Case 'Weiterreich-Muster (SQLERRM LIKE FAIL% -> RAISE): gruen' @'
  BEGIN
    PERFORM 1;
    RAISE EXCEPTION 'FAIL [a]: haette werfen sollen';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF;
  END;
'@ $false
Case 'Faenger wirft immer weiter (RESET ROLE; RAISE): gruen' @'
  BEGIN
    IF 1 = 2 THEN RAISE EXCEPTION 'FAIL [a]: %', v_r; END IF;
  EXCEPTION WHEN OTHERS THEN
    RESET ROLE;
    RAISE;
  END;
'@ $false
Case 'CASE-Ausdruck und END IF verschieben die Block-Zuordnung nicht: gruen' @'
  BEGIN
    PERFORM CASE WHEN 1 = 1 THEN 1 ELSE 2 END;
    IF 1 = 1 THEN PERFORM 1; END IF;
  EXCEPTION WHEN OTHERS THEN NULL;
  END;
  RAISE EXCEPTION 'FAIL [danach]: steht ausserhalb des Blocks';
'@ $false
Case 'Kommentar und Text-Literal zaehlen nicht: gruen' @'
  BEGIN
    -- RAISE EXCEPTION 'FAIL [kommentar]';
    PERFORM 'RAISE EXCEPTION ''FAIL [text]''';
  EXCEPTION WHEN OTHERS THEN NULL;
  END;
'@ $false

Test-LintCase -Lint $Lint -Name 'keine Testdatei gefunden: rot' -Files @{ 'tests\db\core\notiz.md' = 'x' } -ExpectRed $true

Write-Host ""
if ($fails -eq 0) { Write-Host "test_catch_lint_test: alles gruen." -ForegroundColor Green } else { Write-Host "test_catch_lint_test: $fails Fehler." -ForegroundColor Red }
exit $fails
