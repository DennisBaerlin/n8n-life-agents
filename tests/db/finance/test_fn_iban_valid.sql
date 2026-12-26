-- tests/db/finance/test_fn_iban_valid.sql
-- IBAN-Pruefziffer (ISO 13616, mod 97) als DB-Gesetz (eine verlesene IBAN darf nie als "neues Konto" durchgehen):
--   (1) finance.fn_iban_valid: gueltig / eine Ziffer falsch / keine IBAN-Form (Depotnummer, maskierte Karte) = TRUE.
--   (2) fn_create_account + fn_set_account lehnen eine IBAN mit falscher Pruefziffer ab ({ok:false}).
--   (3) CHECK finance_accounts_iban_chk haelt auch an fns vorbei.
--   (4) fn_statement_prepare: verlesene Kopf-IBAN -> code=unreadable (nicht account_unknown).
BEGIN;

DO $$
DECLARE v_r jsonb; v_a int;
BEGIN
  IF NOT finance.fn_iban_valid('DE89370400440532013000') OR NOT finance.fn_iban_valid('de89 3704 0044 0532 0130 00')
     OR finance.fn_iban_valid('DE89370400440532013001') OR finance.fn_iban_valid('DE88370400440532013000')
     OR NOT finance.fn_iban_valid('7712345') OR NOT finance.fn_iban_valid('DE89 **** **** 3000')
     OR NOT finance.fn_iban_valid('DE89XXXXXXXXXXXXXX3000') OR NOT finance.fn_iban_valid('ZZ70TEST12345678000001')
     OR NOT finance.fn_iban_valid(NULL) THEN
    RAISE EXCEPTION 'FAIL fn_iban_valid [gueltig/Ziffer falsch/keine IBAN-Form/NULL]'; END IF;

  v_r := finance.fn_create_account('{"name":"__iban_bad__","account_type":"cash","account_number":"DE89 3704 0044 0532 0130 01"}'::jsonb);
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'invalid_iban' THEN
    RAISE EXCEPTION 'FAIL create_account [IBAN falsche Pruefziffer]: %', v_r; END IF;

  v_a := (finance.fn_create_account('{"name":"__iban_ok__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_a, 'account_number', 'DE89370400440532013001'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'invalid_iban' THEN
    RAISE EXCEPTION 'FAIL set_account [IBAN falsche Pruefziffer]: %', v_r; END IF;

  BEGIN
    UPDATE finance.accounts SET account_number = 'DE89370400440532013001' WHERE id = v_a;
    RAISE EXCEPTION 'FAIL CHECK [IBAN falsche Pruefziffer am fn vorbei geschrieben]';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  v_r := finance.fn_statement_prepare(jsonb_build_object('account_number', 'DE89370400440532013001', 'currency', 'EUR',
           'period_start', CURRENT_DATE - 40, 'period_end', CURRENT_DATE - 10, 'opening_balance', 0, 'closing_balance', 0,
           'lines', '[]'::jsonb));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'unreadable' THEN
    RAISE EXCEPTION 'FAIL statement_prepare [verlesene IBAN -> unreadable]: %', v_r; END IF;

  RAISE NOTICE 'PASS IBAN-Pruefziffer [fn, create/set_account, CHECK, Monats-Check unreadable]';
END $$;

-- (5) verlesene Kopf-Nummer: das aehnliche Konto steht oben in der Auswahl, der genannte Kontoname gilt trotzdem, gelernt wird die Nummer nie.
DO $$
DECLARE v jsonb; v_a int; v_b int; v_n int; s jsonb; k text;
BEGIN
  UPDATE finance.accounts SET status = 'closed' WHERE account_number IS NOT NULL OR account_type = 'cash';
  v_n := (finance.fn_create_account('{"name":"__iban_n__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_a := (finance.fn_create_account('{"name":"__iban_a__","account_type":"cash","account_number":"DE02100100100006820101"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__iban_b__","account_type":"cash","account_number":"DE89370400440532013000"}'::jsonb)->>'account_id')::int;
  -- zwei Ziffern fehlen, eine zu viel, eine falsch
  FOREACH k IN ARRAY ARRAY['DE893704004405320130', 'DE893704004405320130009', 'DE89370400440532013001'] LOOP
    SELECT r.candidates INTO v FROM finance.fn_resolve_account_by_number(k) r;
    IF (v->0->>'id')::int IS DISTINCT FROM v_b OR (v->0->>'similar')::boolean IS DISTINCT FROM true
       OR (v->1->>'id')::int IS DISTINCT FROM v_n OR v->1 ? 'similar' OR jsonb_array_length(v) <> 2 THEN
      RAISE EXCEPTION 'FAIL [5a aehnliche Nummer zuerst, %]: %', k, v; END IF;
  END LOOP;
  -- lesbare fremde IBAN, maskierte Karte, kurze oder andere Nummer: kein aehnliches Konto
  FOREACH k IN ARRAY ARRAY['DE09000000000000000001', 'XXXX XXXX 9999', 'DE8937', 'DE11222233334444555566'] LOOP
    SELECT r.candidates INTO v FROM finance.fn_resolve_account_by_number(k) r;
    IF jsonb_array_length(v) <> 1 OR (v->0->>'id')::int IS DISTINCT FROM v_n THEN RAISE EXCEPTION 'FAIL [5b keine Aehnlichkeit, %]: %', k, v; END IF;
  END LOOP;

  s := jsonb_build_object('account_number', 'DE893704004405320130', 'currency', 'EUR', 'period_start', CURRENT_DATE - 40, 'period_end', CURRENT_DATE - 10,
         'opening_balance', 0, 'closing_balance', 0, 'lines', '[]'::jsonb);
  v := finance.fn_statement_prepare(s);
  IF v->>'code' IS DISTINCT FROM 'unreadable' OR (v->'candidates'->0->>'id')::int IS DISTINCT FROM v_b OR v->>'reason' NOT LIKE '%account_name%' THEN
    RAISE EXCEPTION 'FAIL [5c Auswahl statt Sackgasse]: %', v; END IF;
  v := finance.fn_statement_prepare(s || '{"account_name":"__iban_n__"}');
  IF (v->>'ok')::boolean IS DISTINCT FROM true OR (v->>'account_id')::int IS DISTINCT FROM v_n OR v->>'learned_account_number' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [5d Kontoname gilt, verlesene Nummer nicht gelernt]: %', v; END IF;
  v := finance.fn_statement_prepare(s || '{"account_name":"__iban_n__","account_number":"DE09000000000000000001"}');
  IF v->>'learned_account_number' IS DISTINCT FROM 'DE09000000000000000001' THEN RAISE EXCEPTION 'FAIL [5e lesbare Nummer wird gelernt]: %', v; END IF;
  RAISE NOTICE 'PASS [5 verlesene Kopf-Nummer]';
END $$;
ROLLBACK;
