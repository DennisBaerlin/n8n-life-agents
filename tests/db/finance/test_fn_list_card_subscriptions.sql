-- tests/db/finance/test_fn_list_card_subscriptions.sql
-- finance.fn_list_card_subscriptions(p) — Liste „Abos und Gebuehren“ (Listen-Karte v1), auf dem Fixture-Haushalt.
--   1) Bestand = genau die Zeilen aus finance.fn_subscription_overview (eine Adresse fuer die Einordnung), count gleich.
--   2) Gruppen abo · fee, je Summe = Jahreswert der Uebersicht mit „im Jahr“; Karten-Summe = total_year, Note „zusammen im Jahr“,
--      bei Kinder-Konten im Haushalt mit „(ohne Kinder)“.
--   3) Zeile: Wert = Betrag je Ausfuehrung in Kontowaehrung, Zusatz = Takt, Einzelheit = Konto; Gebuehren laut Kontoauszug mit 🧾.
--   4) Kind/Gast -> forbidden; ohne person_id -> bad_request.
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
\ir ../../util/util_app_household.sql
DO $$
DECLARE
  t date := CURRENT_DATE;
  v_owner text := (SELECT id FROM pg_temp.app_fx WHERE key = 'p_owner');
  v_giro int := (SELECT id::int FROM pg_temp.app_fx WHERE key = 'acc_giro_jonas');
  r jsonb; ov jsonb; v_names text[]; v_want text[]; g jsonb; v_row jsonb;
BEGIN
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('__lcs_streaming__', v_giro, -6.85, 'month', 3, t + 3, t - 90),
           ('__lcs_cloud__', v_giro, -3.15, 'month', 11, t + 11, t - 90),
           ('__lcs_kontofuehrung__', v_giro, -2.65, 'month', 1, t + 1, t - 90);
  INSERT INTO finance.transactions (account_id, amount, transaction_date, description, category)
    VALUES (v_giro, -1.95, t - 20, '__lcs_entgelt__', 'fee');

  ov := finance.fn_subscription_overview();
  r := finance.fn_list_card_subscriptions(jsonb_build_object('person_id', v_owner));
  IF (r->>'ok') IS DISTINCT FROM 'true' OR (r->>'v')::int <> 1 THEN RAISE EXCEPTION 'FAIL [0] %', r; END IF;

  -- (1) Bestand gleich der Uebersicht
  SELECT array_agg(n ORDER BY n) INTO v_names FROM (SELECT CASE jsonb_typeof(x->'name') WHEN 'string' THEN x->>'name' ELSE x->'name'->>'value' END AS n
    FROM jsonb_array_elements(r->'card'->'groups') g2, jsonb_array_elements(g2->'rows') x) q;
  SELECT array_agg(n ORDER BY n) INTO v_want FROM (SELECT COALESCE(e->>'name', 'finance.subscriptions.fee_booked_name') AS n
    FROM (SELECT e FROM jsonb_array_elements(ov->'abos') e UNION ALL SELECT e FROM jsonb_array_elements(ov->'fees') e) z) q;
  IF v_names IS DISTINCT FROM v_want THEN RAISE EXCEPTION 'FAIL [1] Bestand % <> %', v_names, v_want; END IF;
  IF (r->>'count')::int <> (ov->>'count')::int OR NOT ('__lcs_streaming__' = ANY (v_names)) OR NOT ('__lcs_kontofuehrung__' = ANY (v_names)) THEN
    RAISE EXCEPTION 'FAIL [1] count/Namen % / %', r->>'count', v_names; END IF;
  RAISE NOTICE 'PASS [1] Bestand';

  -- (2) Gruppen und Summen
  IF (SELECT array_agg(gg->>'key' ORDER BY o) FROM jsonb_array_elements(r->'card'->'groups') WITH ORDINALITY y(gg, o)) <> ARRAY['abo', 'fee'] THEN
    RAISE EXCEPTION 'FAIL [2] Gruppen %', r->'card'->'groups'; END IF;
  FOR g IN SELECT * FROM jsonb_array_elements(r->'card'->'groups') LOOP
    IF (g->'sum'->>'value')::numeric <> (ov->>(g->>'key' || '_year'))::numeric OR g->'sum'->>'currency' <> 'EUR'
       OR g->'sum_note'->>'value' <> 'finance.subscriptions.sum_note_year'
       OR g->'label'->>'value' <> (CASE g->>'key' WHEN 'abo' THEN 'finance.subscriptions.group_abos' ELSE 'finance.subscriptions.group_fees' END) THEN
      RAISE EXCEPTION 'FAIL [2] Gruppe %', g; END IF;
  END LOOP;
  IF (r->'card'->'sum'->>'value')::numeric <> (ov->>'total_year')::numeric
     OR r->'card'->'headline'->>'value' <> 'finance.subscriptions.count_both'
     OR r->'card'->'title'->>'value' <> 'finance.subscriptions.pic_title_fees'
     OR r->'card'->'sum_note'->>'value' <> 'core.list.without_kids'
     OR r->'card'->'sum_note'->'params'->'note'->>'value' <> 'finance.subscriptions.pic_note' THEN
    RAISE EXCEPTION 'FAIL [2] Kopf/Summe %', r->'card'; END IF;
  RAISE NOTICE 'PASS [2] Gruppen und Summen';

  -- (3) Zeilen
  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') g2, jsonb_array_elements(g2->'rows') x WHERE x->>'name' = '__lcs_streaming__';
  IF (v_row->'value'->>'value')::numeric <> 6.85 OR v_row->'value'->>'currency' <> 'EUR'
     OR v_row->'note'->>'value' <> 'finance.price_up.per_month' OR v_row->>'symbol' <> finance.fn_list_symbol('recurring', 'expense')
     OR v_row->>'detail' IS NULL THEN
    RAISE EXCEPTION 'FAIL [3] Abo-Zeile %', v_row; END IF;
  SELECT x INTO v_row FROM jsonb_array_elements(r->'card'->'groups') g2, jsonb_array_elements(g2->'rows') x
   WHERE x->'name'->>'value' = 'finance.subscriptions.fee_booked_name';
  IF v_row->>'symbol' <> finance.fn_list_symbol('transaction', 'fee') OR (v_row->'value'->>'value')::numeric < 1.95
     OR v_row->'note'->>'value' <> 'finance.subscriptions.per_window' THEN
    RAISE EXCEPTION 'FAIL [3] Gebuehren-Zeile %', v_row; END IF;
  RAISE NOTICE 'PASS [3] Zeilen';

  -- (4) Sichtbarkeit
  IF finance.fn_list_card_subscriptions(jsonb_build_object('person_id', (SELECT id FROM pg_temp.app_fx WHERE key = 'p_lea')))->>'code' IS DISTINCT FROM 'forbidden'
     OR finance.fn_list_card_subscriptions(jsonb_build_object('person_id', (SELECT id FROM pg_temp.app_fx WHERE key = 'p_guest')))->>'code' IS DISTINCT FROM 'forbidden'
     OR finance.fn_list_card_subscriptions('{}'::jsonb)->>'code' IS DISTINCT FROM 'bad_request' THEN
    RAISE EXCEPTION 'FAIL [4] Sichtbarkeit'; END IF;
  RAISE NOTICE 'PASS [4] Sichtbarkeit';
END $$;
ROLLBACK;
