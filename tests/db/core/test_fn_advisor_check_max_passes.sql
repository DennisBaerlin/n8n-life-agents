-- tests/db/core/test_fn_advisor_check_max_passes.sql
-- core.fn_advisor_check_max_passes: die eine Lese-Adresse fuer advisor.check_max_passes (ohne Zeile -> config_missing, gesetzt -> Wert).
BEGIN;

DO $$
BEGIN
  DELETE FROM core.config WHERE category = 'advisor' AND key = 'check_max_passes';
  BEGIN
    PERFORM core.fn_advisor_check_max_passes();
    RAISE EXCEPTION 'FAIL [ohne Zeile -> kein Fehler]';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
  PERFORM core.fn_config_seed('{"category":"advisor","key":"check_max_passes","value":"3","type":"integer","minimum":"1","maximum":"5","package":"core"}');
  IF core.fn_advisor_check_max_passes() IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'FAIL [gesetzt -> 3]: %', core.fn_advisor_check_max_passes(); END IF;
  RAISE NOTICE 'PASS fn_advisor_check_max_passes [ohne Zeile laut, gesetzter Wert]';
END $$;

ROLLBACK;
