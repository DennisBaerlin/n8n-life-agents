-- tests/db/finance/test_fn_list_card_recurring.sql
-- finance.fn_list_card_recurring(p) — Liste „Dauerauftraege“ (Listen-Karte v1, §3.13), auf dem Fixture-Haushalt.
--   1) Bestand = jede Kette aus recurring_cashflow_classified, deren Quellkonto keinem Kind gehoert, + spaeter startende
--      (upcoming, nicht in der Monatsrechnung) + pausierte; Ketten von Kinder-Konten fehlen.
--   2) Gruppen nach der Einordnung: income · consumption · loan · saving (inkl. saving_internal) · transfer · paused;
--      Eltern -> Kind ist eine feste Ausgabe; Umbuchung auf ein eigenes Konto steht unter transfer mit dem Zeichen des
--      Ziel-Kontos; Versicherungs-Beitrag mit 🛡️, Einnahme 💶, sonst 💸.
--   3) Zeile: Wert = Betrag je Ausfuehrung (positiv, Kontowaehrung), Zusatz = Rhythmus; spaeter startend -> Einzelheit „ab“.
--   4) Summen: je Gruppe „zusammen“ im Monat (nicht transfer, nicht paused, nicht spaeter startend); Note = Ausgaben der
--      Monatsrechnung (finance.parent_cashflow_summary: Konsum + Tilgung + Sparen ohne internen Anteil).
--   5) Kind/Gast -> forbidden.
--   6) Einmal-Zahlung in der Zukunft fehlt; ein pausierter Auftrag mit zwei Gliedern steht genau einmal da.
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
\ir ../../util/util_app_household.sql
DO $$
DECLARE
  t date := CURRENT_DATE;
  v_owner text := (SELECT id FROM pg_temp.app_fx WHERE key = 'p_owner');
  v_giro int := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'acc_giro_jonas');
  v_spar int := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'acc_sparkonto');
  v_lea  int := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'acc_cash_lea');
  r jsonb; v_row jsonb; v_names text[]; v_want text[]; v_sum numeric; g jsonb; v_p1 int;
BEGIN
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, status)
    VALUES ('__lcr_pause__', v_giro, -20, 'month', 5, t + 5, t - 30, 'paused');
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('__lcr_umbuchung__', v_giro, v_spar, -75, 'month', 6, t + 6, t - 30);
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('__lcr_kindabo__', v_lea, -4.99, 'month', 7, t + 7, t - 30);
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_interval, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('__lcr_spaeter__', v_giro, -240, 1, 'year', 1, t + 400, t + 400);
  -- Einmal-Zahlung weit in der Zukunft (keine Kette) und ein pausierter Auftrag mit zwei Gliedern (Teilung).
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, valid_to)
    VALUES ('__lcr_einmal__', v_giro, -500, 'month', NULL, t + 400, t + 400, t + 401);
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, valid_to, status)
    VALUES ('__lcr_pause2__', v_giro, -30, 'month', 9, t + 9, t - 30, t + 60, 'paused') RETURNING id INTO v_p1;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, status, predecessor_id)
    VALUES ('__lcr_pause2__', v_giro, -35, 'month', 9, t + 9, t + 60, 'paused', v_p1);  r := finance.fn_create_insurance(jsonb_build_object('name', '__lcr_haftpflicht__', 'insurance_type', 'liability',
            'premium_amount', 7.50, 'schedule_unit', 'month', 'first_payment_date', (t + 8)::text, 'debit_account_id', v_giro));
  IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [0] Anlage: %', r; END IF;

  r := finance.fn_list_card_recurring(jsonb_build_object('person_id', v_owner));
  IF (r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [0] %', r; END IF;

  SELECT array_agg(COALESCE(x->'name'->'params'->>'name', x->'name'->>'value') ORDER BY COALESCE(x->'name'->'params'->>'name', x->'name'->>'value')) INTO v_names
    FROM jsonb_array_elements(r->'card'->'groups') g2, jsonb_array_elements(g2->'rows') x;
  SELECT array_agg(n ORDER BY n) INTO v_want FROM (
      SELECT rc.name AS n FROM finance.recurring_cashflow_classified rc
        LEFT JOIN core.fn_household_persons() hp ON hp.person_id = rc.account_owner_person_id
       WHERE hp.role IS DISTINCT FROM 'child'
      UNION ALL SELECT '__lcr_pause__' UNION ALL SELECT '__lcr_pause2__' UNION ALL SELECT '__lcr_spaeter__') x;
  IF v_names IS DISTINCT FROM v_want THEN RAISE EXCEPTION 'FAIL [1] Bestand % <> %', v_names, v_want; END IF;
  IF '__lcr_kindabo__' = ANY (v_names) THEN RAISE EXCEPTION 'FAIL [1] Kinder-Konto gezeigt'; END IF;
  IF '__lcr_einmal__' = ANY (v_names) OR (SELECT count(*) FROM unnest(v_names) n WHERE n = '__lcr_pause2__') <> 1 THEN
    RAISE EXCEPTION 'FAIL [6] Einmal-Zahlung gezeigt oder pausierte Kette doppelt: %', v_names;
  END IF;
  IF (r->>'count')::int <> cardinality(v_want) THEN RAISE EXCEPTION 'FAIL [1] count %', r->>'count'; END IF;
  RAISE NOTICE 'PASS [1] Bestand';

  SELECT gg INTO g FROM jsonb_array_elements(r->'card'->'groups') gg WHERE gg->>'key' = 'paused';
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(g->'rows') x WHERE COALESCE(x->'name'->'params'->>'name', x->'name'->>'value') = '__lcr_pause__') OR g->'sum' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [2] paused: %', g; END IF;
  SELECT gg INTO g FROM jsonb_array_elements(r->'card'->'groups') gg WHERE gg->>'key' = 'transfer';
  SELECT x INTO v_row FROM jsonb_array_elements(g->'rows') x WHERE COALESCE(x->'name'->'params'->>'name', x->'name'->>'value') = '__lcr_umbuchung__';
  IF v_row IS NULL OR v_row->>'symbol' IS DISTINCT FROM (SELECT finance.fn_account_emoji(emoji, account_type) FROM finance.accounts WHERE id = v_spar)
     OR g->'sum' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [2] transfer: %', g;
  END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') gg, jsonb_array_elements(gg->'rows') x WHERE COALESCE(x->'name'->'params'->>'name', x->'name'->>'value') LIKE '%lcr_haftpflicht%';
  IF v_row->>'symbol' IS DISTINCT FROM finance.fn_list_symbol('recurring', 'insurance') THEN RAISE EXCEPTION 'FAIL [2] Versicherung: %', v_row; END IF;
  -- Zeilen-Name einer Besitzer-Kette: Art + Bezugsname, gerendert je Leser
  IF v_row->'name' IS DISTINCT FROM core.fn_ui_tpl('finance.recurring_name.insurance', jsonb_build_object('name', '__lcr_haftpflicht__')) THEN
    RAISE EXCEPTION 'FAIL [2] Versicherung Name: %', v_row->'name'; END IF;
  -- Eltern -> Kind (Fixture: Dauerauftrag Girokonto Jonas -> Taschengeld Lea) steht unter consumption
  SELECT gg INTO g FROM jsonb_array_elements(r->'card'->'groups') gg WHERE gg->>'key' = 'consumption';
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(g->'rows') x
                   JOIN finance.recurring_payments rp ON rp.name = COALESCE(x->'name'->'params'->>'name', x->'name'->>'value') AND rp.target_account_id = v_lea) THEN
    RAISE EXCEPTION 'FAIL [2] Eltern->Kind nicht unter consumption: %', g;
  END IF;
  SELECT gg INTO g FROM jsonb_array_elements(r->'card'->'groups') gg WHERE gg->>'key' = 'income';
  IF g->'rows'->0->>'symbol' IS DISTINCT FROM finance.fn_list_symbol('recurring', 'income') THEN RAISE EXCEPTION 'FAIL [2] income: %', g; END IF;
  RAISE NOTICE 'PASS [2] Gruppen + Zeichen';

  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') gg, jsonb_array_elements(gg->'rows') x WHERE COALESCE(x->'name'->'params'->>'name', x->'name'->>'value') = '__lcr_umbuchung__';
  IF (v_row->'value'->>'value')::numeric <> 75 OR v_row->'note'->>'value' IS DISTINCT FROM 'finance.app.goals.rhythm_month_day' THEN
    RAISE EXCEPTION 'FAIL [3] Zeile: %', v_row;
  END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') gg, jsonb_array_elements(gg->'rows') x WHERE COALESCE(x->'name'->'params'->>'name', x->'name'->>'value') = '__lcr_spaeter__';
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_row->'detail') d WHERE d->>'value' = 'core.list.from') THEN
    RAISE EXCEPTION 'FAIL [3] spaeter ohne „ab“: %', v_row;
  END IF;
  RAISE NOTICE 'PASS [3] Zeilen';

  -- Note = Ausgaben der Monatsrechnung (Konsum + Tilgung + Sparen, Eltern-Sicht, Sparen ohne internen Anteil)
  SELECT abs(monthly_consumption) + abs(monthly_principal) + abs(monthly_saving) INTO v_sum FROM finance.parent_cashflow_summary;
  IF (r->'card'->'headline_note'->'params'->'sum'->>'value')::numeric IS DISTINCT FROM v_sum THEN
    RAISE EXCEPTION 'FAIL [4] Note % (erwartet %)', r->'card'->'headline_note', v_sum;
  END IF;
  SELECT gg INTO g FROM jsonb_array_elements(r->'card'->'groups') gg WHERE gg->>'key' = 'consumption';
  IF g->'sum'->>'kind' IS DISTINCT FROM 'money' OR g->'sum_note'->>'value' IS DISTINCT FROM 'finance.list.sum.per_month' THEN
    RAISE EXCEPTION 'FAIL [4] Gruppen-Summe: %', g;
  END IF;
  RAISE NOTICE 'PASS [4] Summen';

  IF finance.fn_list_card_recurring(jsonb_build_object('person_id', (SELECT id FROM pg_temp.app_fx WHERE key = 'p_lea')))->>'code' IS DISTINCT FROM 'forbidden' THEN
    RAISE EXCEPTION 'FAIL [5] Kind';
  END IF;
  RAISE NOTICE 'PASS [5] Rolle';
END $$;
ROLLBACK;
