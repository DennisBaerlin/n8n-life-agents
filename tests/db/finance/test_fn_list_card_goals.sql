-- tests/db/finance/test_fn_list_card_goals.sql
-- finance.fn_list_card_goals(p) — Liste „Sparziele“ (Listen-Karte v1, §3.13), auf dem Fixture-Haushalt.
--   1) aktive Ziele aus savings_goal_progress; Gruppen reserves (Instandhaltung, Notreserve) · goals · kids
--      (Beguenstigte role child); abgebrochene/erfuellte fehlen.
--   2) Zeile: Zeichen nach kind, Wert = gespart (EUR), Zusatz „von {Ziel}“ nur mit Zielbetrag; Sparrate als Einzelheit.
--   3) Kopfzeile „{n} Sparziele“, Note „zusammen {sum} gespart (ohne Kinder)“ ohne Kurs-Luecke.
--   4) Kind -> forbidden.
--   5) Notreserve: Betrag = Deckung, Zusatz = Ziel aus fn_emergency_reserve_status (wie die Uebersicht).
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
\ir ../../util/util_app_household.sql
DO $$
DECLARE
  v_owner text := (SELECT id FROM pg_temp.app_fx WHERE key = 'p_owner');
  r jsonb; g jsonb; v_row jsonb; v_names text[]; v_sum numeric; v_gap boolean;
  v_bike int := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_bike');
BEGIN
  UPDATE finance.savings_goals SET status = 'cancelled' WHERE id = (SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_washer');
  r := finance.fn_list_card_goals(jsonb_build_object('person_id', v_owner));
  IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [0] %', r; END IF;

  SELECT gg INTO g FROM jsonb_array_elements(r->'card'->'groups') gg WHERE gg->>'key' = 'kids';
  SELECT array_agg(x->>'name' ORDER BY x->>'name') INTO v_names FROM jsonb_array_elements(g->'rows') x;
  IF v_names IS DISTINCT FROM (SELECT array_agg(name::text ORDER BY name) FROM finance.savings_goals
                                WHERE id IN (SELECT id::int FROM pg_temp.app_fx WHERE key IN ('goal_lea', 'goal_tom'))) THEN
    RAISE EXCEPTION 'FAIL [1] Kinder %', v_names;
  END IF;
  SELECT gg INTO g FROM jsonb_array_elements(r->'card'->'groups') gg WHERE gg->>'key' = 'reserves';
  SELECT array_agg(x->>'name' ORDER BY x->>'name') INTO v_names FROM jsonb_array_elements(g->'rows') x;
  IF v_names IS DISTINCT FROM (SELECT array_agg(name::text ORDER BY name) FROM finance.savings_goals
                                WHERE id IN (SELECT id::int FROM pg_temp.app_fx WHERE key IN ('goal_maint', 'goal_emergency'))) THEN
    RAISE EXCEPTION 'FAIL [1] Ruecklagen %', v_names;
  END IF;
  IF r::text LIKE '%' || (SELECT name FROM finance.savings_goals WHERE id = (SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_washer')) || '%' THEN
    RAISE EXCEPTION 'FAIL [1] abgebrochenes Ziel gezeigt';
  END IF;
  RAISE NOTICE 'PASS [1] Gruppen';

  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') gg, jsonb_array_elements(gg->'rows') x
   WHERE x->>'name' = (SELECT name FROM finance.savings_goals WHERE id = v_bike);
  IF v_row->>'symbol' IS DISTINCT FROM finance.fn_list_symbol('goal', 'goal')
     OR (v_row->'value'->>'value')::numeric IS DISTINCT FROM (SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_bike)
     OR v_row->'note'->>'value' IS DISTINCT FROM 'finance.list.value.goal_target'
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_row->'detail') d WHERE d->>'value' = 'finance.list.detail.goal_rate' AND d->'params'->'amount'->>'kind' = 'money') THEN
    RAISE EXCEPTION 'FAIL [2] Zeile: %', v_row;
  END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') gg, jsonb_array_elements(gg->'rows') x
   WHERE x->>'name' = (SELECT name FROM finance.savings_goals WHERE id = (SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_maint'));
  IF v_row->>'symbol' IS DISTINCT FROM finance.fn_list_symbol('goal', 'maintenance_reserve') THEN RAISE EXCEPTION 'FAIL [2] Instandhaltung: %', v_row; END IF;
  RAISE NOTICE 'PASS [2] Zeilen';

  -- Notreserve zaehlt mit ihrer Deckung (fn_emergency_reserve_status), wie in der Uebersicht
  SELECT sum(sp.current_amount) + (finance.fn_emergency_reserve_status()->>'covered_eur')::numeric,
         bool_or(sp.has_fx_gap) OR (finance.fn_emergency_reserve_status()->>'has_fx_gap')::boolean INTO v_sum, v_gap
    FROM finance.savings_goal_progress sp
    JOIN finance.savings_goals sg ON sg.id = sp.id AND sg.kind <> 'emergency_reserve'
    LEFT JOIN core.fn_household_persons() hp ON hp.person_id = sp.beneficiary_person_id
   WHERE sp.status = 'active' AND hp.role IS DISTINCT FROM 'child';
  IF v_gap THEN
    IF r->'card'->'headline_note' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [3] Summe trotz Luecke'; END IF;
  ELSIF (r->'card'->'headline_note'->'params'->'note'->'params'->'sum'->>'value')::numeric IS DISTINCT FROM v_sum THEN
    RAISE EXCEPTION 'FAIL [3] Note % (erwartet %)', r->'card'->'headline_note', v_sum;
  END IF;
  -- Kopfzeile nennt Ruecklagen und Sparziele getrennt (Fixture: Instandhaltung + Notreserve = 2 Ruecklagen)
  IF r->'card'->'headline'->>'value' IS DISTINCT FROM 'core.list.pair'
     OR r->'card'->'headline'->'params'->'a'->>'value' IS DISTINCT FROM 'finance.list.count.reserve_other'
     OR (r->'card'->'headline'->'params'->'a'->'params'->'n'->>'value')::int <> 2
     OR (r->'card'->'headline'->'params'->'b'->'params'->'n'->>'value')::int <> (r->>'count')::int - 2 THEN
    RAISE EXCEPTION 'FAIL [3] Kopfzeile: %', r->'card'->'headline';
  END IF;
  RAISE NOTICE 'PASS [3] Kopfzeile';

  IF finance.fn_list_card_goals(jsonb_build_object('person_id', (SELECT id FROM pg_temp.app_fx WHERE key = 'p_tom')))->>'code' IS DISTINCT FROM 'forbidden' THEN
    RAISE EXCEPTION 'FAIL [4] Kind';
  END IF;
  RAISE NOTICE 'PASS [4] Rolle';

  -- 5) Notreserve: Betrag und Ziel wie in der Uebersicht (Deckung und Ziel aus fn_emergency_reserve_status), auch
  --    wenn das Ziel in Monaten steht und die gebuchte Zuordnung von der Deckung abweicht.
  UPDATE finance.savings_goals SET target_amount = NULL, target_months = 3
   WHERE id = (SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_emergency');
  INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind)
  SELECT (SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_emergency'), account_id, 999999, 'manual'
    FROM finance.savings_goal_reserve_entries WHERE savings_goal_id = (SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_emergency') LIMIT 1;
  r := finance.fn_list_card_goals(jsonb_build_object('person_id', v_owner));
  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') gg, jsonb_array_elements(gg->'rows') x
   WHERE x->>'name' = (SELECT name FROM finance.savings_goals WHERE id = (SELECT id::int FROM pg_temp.app_fx WHERE key = 'goal_emergency'));
  IF (v_row->'value'->>'value')::numeric IS DISTINCT FROM (finance.fn_emergency_reserve_status()->>'covered_eur')::numeric THEN
    RAISE EXCEPTION 'FAIL [5] Notreserve-Betrag % (erwartet Deckung %)', v_row->'value', finance.fn_emergency_reserve_status()->'covered_eur';
  END IF;
  IF (finance.fn_emergency_reserve_status()->>'target_eur') IS NOT NULL
     AND (v_row->'note'->'params'->'target'->>'value')::numeric IS DISTINCT FROM (finance.fn_emergency_reserve_status()->>'target_eur')::numeric THEN
    RAISE EXCEPTION 'FAIL [5] Notreserve-Ziel % (erwartet %)', v_row->'note', finance.fn_emergency_reserve_status()->'target_eur';
  END IF;
  IF (finance.fn_emergency_reserve_status()->>'target_eur') IS NULL AND v_row->'note' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [5] Notreserve ohne bestimmbares Ziel traegt Zusatz %', v_row->'note';
  END IF;
  RAISE NOTICE 'PASS [5] Notreserve wie Uebersicht';
END $$;
ROLLBACK;
