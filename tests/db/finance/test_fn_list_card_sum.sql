-- tests/db/finance/test_fn_list_card_sum.sql
-- Kopf-Summe der Listen-Karte v1 (§3.13) fuer die Bild-Karte: card.sum (Geld) + card.sum_note (Katalog-Verweis)
-- getrennt vom Satz headline_note, in allen fuenf Finanz-Listen.
--   1) sum steht genau dann, wenn der Satz eine Summe nennt, und ist derselbe Betrag (Waehrung EUR).
--   2) sum_note = finance.list.sum_note.<art> (balance, saved, premiums, debt, spending); mit Kinder-Gruppe in core.list.without_kids gehuellt wie der Satz.
--   3) leere Liste -> sum und sum_note NULL.
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
\ir ../../util/util_app_household.sql
DO $$
DECLARE
  v_owner text := (SELECT id FROM pg_temp.app_fx WHERE key = 'p_owner');
  r jsonb; v_note jsonb; v_inner jsonb; v_sn jsonb; v_kids boolean;
  v_list text; v_key text;
BEGIN
  FOR v_list, v_key IN VALUES ('accounts', 'balance'), ('goals', 'saved'), ('insurances', 'premiums'),
                              ('loans', 'debt'), ('recurring', 'spending') LOOP
    EXECUTE format('SELECT finance.fn_list_card_%s($1)', v_list) INTO r USING jsonb_build_object('person_id', v_owner);
    IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [0] % %', v_list, r; END IF;
    v_kids := EXISTS (SELECT 1 FROM jsonb_array_elements(r->'card'->'groups') g WHERE (g->>'kid')::boolean);
    v_note := r->'card'->'headline_note';
    v_inner := CASE WHEN v_note->>'value' = 'core.list.without_kids' THEN v_note->'params'->'note' ELSE v_note END;
    IF jsonb_typeof(v_note) IS DISTINCT FROM 'object' THEN
      IF r->'card'->'sum' IS DISTINCT FROM 'null'::jsonb OR r->'card'->'sum_note' IS DISTINCT FROM 'null'::jsonb THEN
        RAISE EXCEPTION 'FAIL [1] % Summe ohne Satz: %', v_list, r->'card';
      END IF;
      CONTINUE;
    END IF;
    IF r->'card'->'sum' IS DISTINCT FROM v_inner->'params'->'sum' OR r->'card'->'sum'->>'currency' IS DISTINCT FROM 'EUR' THEN
      RAISE EXCEPTION 'FAIL [1] % sum % (Satz %)', v_list, r->'card'->'sum', v_inner->'params'->'sum';
    END IF;
    v_sn := r->'card'->'sum_note';
    IF v_kids THEN
      IF v_sn->>'value' IS DISTINCT FROM 'core.list.without_kids'
         OR v_sn->'params'->'note'->>'value' IS DISTINCT FROM 'finance.list.sum_note.' || v_key THEN
        RAISE EXCEPTION 'FAIL [2] % sum_note mit Kindern %', v_list, v_sn;
      END IF;
    ELSIF v_sn->>'value' IS DISTINCT FROM 'finance.list.sum_note.' || v_key THEN
      RAISE EXCEPTION 'FAIL [2] % sum_note %', v_list, v_sn;
    END IF;
  END LOOP;
  -- Kinder-Zweig von [2] erzwungen: der Fixture-Haushalt hat Kinder-Konten
  r := finance.fn_list_card_accounts(jsonb_build_object('person_id', v_owner));
  IF r->'card'->'sum_note'->>'value' IS DISTINCT FROM 'core.list.without_kids' THEN
    RAISE EXCEPTION 'FAIL [2] Konten ohne Kinder-Huelle: %', r->'card'->'sum_note';
  END IF;
  RAISE NOTICE 'PASS [1][2] Kopf-Summe je Liste';

  UPDATE finance.savings_goals SET status = 'cancelled' WHERE status = 'active';
  r := finance.fn_list_card_goals(jsonb_build_object('person_id', v_owner));
  IF (r->>'count')::int <> 0 OR r->'card'->'sum' IS DISTINCT FROM 'null'::jsonb OR r->'card'->'sum_note' IS DISTINCT FROM 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [3] leere Liste: %', r->'card';
  END IF;
  r := core.fn_list_card_result(0, '{}'::jsonb, core.fn_ui_tpl('finance.list.title.insurances'), NULL, NULL, ARRAY[]::jsonb[]);
  IF r->'card'->'sum' IS DISTINCT FROM 'null'::jsonb OR r->'card'->'sum_note' IS DISTINCT FROM 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [3] Huelle ohne Summe: %', r->'card';
  END IF;
  RAISE NOTICE 'PASS [3] leer';
END $$;
ROLLBACK;
