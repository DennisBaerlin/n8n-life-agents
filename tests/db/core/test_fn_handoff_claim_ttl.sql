-- tests/db/core/test_fn_handoff_claim_ttl.sql
-- core.fn_handoff_claim_ttl: die eine Lese-Adresse fuer advisor.handoff_claim_ttl_minutes (ohne Zeile -> config_missing, gesetzt -> Wert).
BEGIN;

DO $$
BEGIN
  DELETE FROM core.config WHERE category = 'advisor' AND key = 'handoff_claim_ttl_minutes';
  BEGIN
    PERFORM core.fn_handoff_claim_ttl();
    RAISE EXCEPTION 'FAIL [ohne Zeile -> kein Fehler]';
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;
  PERFORM core.fn_config_seed('{"category":"advisor","key":"handoff_claim_ttl_minutes","value":"45","type":"integer","minimum":"1","package":"core"}');
  IF core.fn_handoff_claim_ttl() IS DISTINCT FROM 45 THEN
    RAISE EXCEPTION 'FAIL [gesetzt -> 45]: %', core.fn_handoff_claim_ttl(); END IF;
  RAISE NOTICE 'PASS fn_handoff_claim_ttl [ohne Zeile laut, gesetzter Wert]';
END $$;

ROLLBACK;
