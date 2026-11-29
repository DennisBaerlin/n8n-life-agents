-- tests/db/core/test_fn_config_require.sql
-- core.fn_config_require(package, category, key) -> text: Pflicht-Getter. Fehlende Zeile oder NULL-Wert bricht laut ab
-- (SQLSTATE P0002, Key im Text), statt dass der Aufrufer still mit einem Code-Standard weiterrechnet. '' ist ein Wert.
--   Muster: BEGIN…ROLLBACK, eigene Zeilen seeden. RAISE EXCEPTION 'FAIL …' = rot.
BEGIN;

DO $$
DECLARE v_msg text; v_state text; v_raised boolean;
BEGIN
  INSERT INTO core.config (category, key, value, package) VALUES
    ('general', '__req_val__',   '42', '__pkgR__'),
    ('general', '__req_empty__', '',   '__pkgR__');

  IF core.fn_config_require('__pkgR__','general','__req_val__') IS DISTINCT FROM '42' THEN
    RAISE EXCEPTION 'FAIL [vorhandene Zeile -> Wert]'; END IF;
  IF core.fn_config_require('__pkgR__','general','__req_empty__') IS DISTINCT FROM '' THEN
    RAISE EXCEPTION 'FAIL [leerer String ist ein gueltiger Wert]'; END IF;

  -- fehlende Zeile -> laut, mit Key im Text
  v_raised := false;
  BEGIN
    PERFORM core.fn_config_require('__pkgR__','general','__req_missing__');
  EXCEPTION WHEN OTHERS THEN
    v_raised := true; GET STACKED DIAGNOSTICS v_msg = MESSAGE_TEXT, v_state = RETURNED_SQLSTATE;
  END;
  IF NOT v_raised THEN RAISE EXCEPTION 'FAIL [fehlende Zeile -> kein Fehler]'; END IF;
  IF v_state <> 'P0002' THEN RAISE EXCEPTION 'FAIL [fehlende Zeile -> SQLSTATE % statt P0002]', v_state; END IF;
  IF v_msg NOT LIKE 'config_missing: __pkgR__/general/__req_missing__%' THEN
    RAISE EXCEPTION 'FAIL [Meldung ohne Key]: %', v_msg; END IF;

  -- falsches Paket -> ebenfalls fehlend
  v_raised := false;
  BEGIN
    PERFORM core.fn_config_require('__nope__','general','__req_val__');
  EXCEPTION WHEN SQLSTATE 'P0002' THEN v_raised := true;
  END;
  IF NOT v_raised THEN RAISE EXCEPTION 'FAIL [falsches Paket -> kein Fehler]'; END IF;

  RAISE NOTICE 'PASS core.fn_config_require [Wert, leer, fehlend -> P0002]';
END $$;

-- public nicht; die Paket-Rollen prueft tests/db/cross/test_role_permissions.sql (role_test_lint).
DO $$
BEGIN
  IF has_function_privilege('public', 'core.fn_config_require(text, text, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'FAIL [public darf fn_config_require ausfuehren]'; END IF;
  RAISE NOTICE 'PASS core.fn_config_require [public nein]';
END $$;

ROLLBACK;
