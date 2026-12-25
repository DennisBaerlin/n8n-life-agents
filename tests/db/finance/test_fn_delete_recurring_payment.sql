-- tests/db/finance/test_fn_delete_recurring_payment.sql
-- Testet fn_delete_recurring_payment: Hard-DELETE (standalone), Guards (entitaets-besessen /
-- gebuchte Transaktion), not-found. Nur STANDALONE rp loeschbar.
BEGIN;

DO $$
DECLARE
  v_res   JSONB;
  v_acct  INT;
  v_rp    INT;
  v_rp_tx INT;
  v_cnt   INT;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__test_drp_acct__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_acct;

  -- Standalone rp -> loeschbar
  SELECT (finance.fn_create_recurring_payment(jsonb_build_object(
    'name','__test_drp_standalone__','account_id',v_acct,'direction','expense','amount','50',
    'schedule_unit','month','schedule_day_of_month','1','first_payment_date',CURRENT_DATE::text
  ))->>'recurring_payment_id')::int INTO v_rp;

  -- Entitaets-besessen: Versicherung legt rp 'Versicherung __test_drp_ins__' an
  PERFORM finance.fn_create_insurance(jsonb_build_object(
    'name','__test_drp_ins__','policyholder','T','annual_premium','120',
    'schedule_unit','month','schedule_day_of_month','1','valid_from',CURRENT_DATE::text,
    'debit_account_id',v_acct,'recurring_amount','-10'));

  -- Standalone rp mit gebuchter Transaktion -> Guard
  SELECT (finance.fn_create_recurring_payment(jsonb_build_object(
    'name','__test_drp_booked__','account_id',v_acct,'direction','expense','amount','30',
    'schedule_unit','month','schedule_day_of_month','1','first_payment_date',CURRENT_DATE::text
  ))->>'recurring_payment_id')::int INTO v_rp_tx;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id)
  VALUES (v_acct, -30, CURRENT_DATE, 'other', v_rp_tx);

  -- TEST 1: Hard-DELETE standalone
  SELECT finance.fn_delete_recurring_payment('{"recurring_payment_name":"__test_drp_standalone__"}'::jsonb) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'action' IS DISTINCT FROM 'deleted' THEN
    RAISE EXCEPTION 'FAIL delete_recurring_payment [hard-delete]: %', v_res; END IF;
  SELECT COUNT(*) INTO v_cnt FROM finance.recurring_payments WHERE id = v_rp;
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL delete_recurring_payment [rp noch da]'; END IF;
  RAISE NOTICE 'PASS delete_recurring_payment [Hard-DELETE standalone]';

  -- TEST 2: Guard entitaets-besessen -> {ok:false}, rp bleibt
  SELECT finance.fn_delete_recurring_payment('{"recurring_payment_name":"Versicherung __test_drp_ins__"}'::jsonb) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL delete_recurring_payment [owned-guard]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS delete_recurring_payment [owned-guard: ok=false]';

  -- TEST 3: Guard gebuchte Transaktion -> {ok:false}
  SELECT finance.fn_delete_recurring_payment('{"recurring_payment_name":"__test_drp_booked__"}'::jsonb) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL delete_recurring_payment [tx-guard]: erwartet ok=false, got %', v_res; END IF;
  SELECT COUNT(*) INTO v_cnt FROM finance.recurring_payments WHERE id = v_rp_tx;
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL delete_recurring_payment [rp mit tx faelschlich geloescht]'; END IF;
  RAISE NOTICE 'PASS delete_recurring_payment [tx-guard: ok=false]';

  -- TEST 4: not-found -> {ok:false, reason, candidates} als Daten (Probelauf vor der Karte)
  SELECT finance.fn_delete_recurring_payment('{"recurring_payment_name":"__test_drp_missing__"}'::jsonb) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%not found%' OR NOT (v_res ? 'candidates') THEN
    RAISE EXCEPTION 'FAIL delete_recurring_payment [not-found -> ok:false]: %', v_res; END IF;
  RAISE NOTICE 'PASS delete_recurring_payment [not-found -> ok:false]';
END $$;

-- Ein Uebertrag auf das Verrechnungskonto eines Sparplans darf nicht als
-- "Duplikat" einer Ziel-Rate geloescht werden. Zubringer (Sparplan-Verrechnungskonto, Ziel-Topf) -> feeds_savings ohne Bestaetigung.
DO $$
DECLARE
  v_r      JSONB;
  v_giro   INT; v_kid INT; v_pot INT; v_other INT;
  v_next1  DATE := (date_trunc('month', current_date) + interval '1 month')::date;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__drf_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_giro;
  SELECT (finance.fn_create_account('{"name":"__drf_kid_cash__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_kid;
  SELECT (finance.fn_create_account('{"name":"__drf_pot__","account_type":"cash","currency":"EUR","opening_balance":800}'::jsonb)->>'account_id')::int INTO v_pot;
  SELECT (finance.fn_create_account('{"name":"__drf_other__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_other;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
    VALUES ('__drf_depot__', 'stocks_depot', 'EUR', 'active', v_kid);
  PERFORM finance.fn_create_savings_plan(jsonb_build_object('name','__drf_plan__','depot_name','__drf_depot__',
    'isin','IE00B4L5Y983','symbol','IWDA','security_name','Beispiel World','amount',50,'schedule_unit','month',
    'first_payment_date',v_next1 + 1));
  PERFORM finance.fn_create_savings_goal(jsonb_build_object('name','__drf Ziel__','target_amount',800,
    'target_date',(v_next1 + 365)::text,'reserve_account_id',v_pot,'already_saved',800));
  PERFORM finance.fn_create_recurring_transfer(jsonb_build_object('name','__drf_zum_sparplan__','from_account_id',v_giro,
    'to_account_id',v_kid,'amount',150,'schedule_unit','month','schedule_day_of_month',1,'first_payment_date',v_next1));
  PERFORM finance.fn_create_recurring_transfer(jsonb_build_object('name','__drf_zum_topf__','from_account_id',v_giro,
    'to_account_id',v_pot,'amount',100,'schedule_unit','month','schedule_day_of_month',1,'first_payment_date',v_next1));
  PERFORM finance.fn_create_recurring_transfer(jsonb_build_object('name','__drf_sonst__','from_account_id',v_giro,
    'to_account_id',v_other,'amount',20,'schedule_unit','month','schedule_day_of_month',1,'first_payment_date',v_next1));

  v_r := finance.fn_delete_recurring_payment('{"recurring_payment_name":"__drf_zum_sparplan__"}'::jsonb);
  IF v_r->>'code' IS DISTINCT FROM 'feeds_savings' OR NOT EXISTS (SELECT 1 FROM finance.recurring_payments WHERE name = '__drf_zum_sparplan__') THEN
    RAISE EXCEPTION 'FAIL delete_recurring_payment [Zubringer Sparplan]: %', v_r; END IF;
  v_r := finance.fn_delete_recurring_payment('{"recurring_payment_name":"__drf_zum_topf__"}'::jsonb);
  IF v_r->>'code' IS DISTINCT FROM 'feeds_savings' THEN
    RAISE EXCEPTION 'FAIL delete_recurring_payment [Zubringer Ziel-Topf]: %', v_r; END IF;
  RAISE NOTICE 'PASS delete_recurring_payment [Zubringer (Sparplan-Konto, Ziel-Topf) -> feeds_savings, nichts geloescht]';

  v_r := finance.fn_delete_recurring_payment('{"recurring_payment_name":"__drf_zum_sparplan__","confirm_feeds_savings":"true"}'::jsonb);
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR EXISTS (SELECT 1 FROM finance.recurring_payments WHERE name = '__drf_zum_sparplan__') THEN
    RAISE EXCEPTION 'FAIL delete_recurring_payment [Zubringer bestaetigt]: %', v_r; END IF;
  v_r := finance.fn_delete_recurring_payment('{"recurring_payment_name":"__drf_sonst__"}'::jsonb);
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL delete_recurring_payment [normaler Transfer]: %', v_r; END IF;
  RAISE NOTICE 'PASS delete_recurring_payment [mit Bestaetigung geloescht; normaler Transfer unveraendert loeschbar]';
END $$;

-- ---------- Zahlung mit geplanter Aenderung: 50 am 5., ab dem 1. des vierten Folgemonats 55 (Monate relativ zu heute) ----------
CREATE FUNCTION pg_temp.m(p_off int) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date $$;
-- alle kommenden Termine der Folgemonate 1 bis 6 als „<Monat>/<Tag>=<Betrag>“
CREATE FUNCTION pg_temp.dues(p_name text) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg((date_part('year', age(date_trunc('month', u.due_date), pg_temp.m(0))) * 12
                                + date_part('month', age(date_trunc('month', u.due_date), pg_temp.m(0))))::int
                               || '/' || extract(day FROM u.due_date)::int || '=' || abs(u.amount)::int, ' ' ORDER BY u.due_date), '')
      FROM finance.fn_upcoming_payments(pg_temp.m(1), pg_temp.m(7) - 1) u
      JOIN finance.recurring_payments r ON r.id = u.recurring_payment_id WHERE r.name = p_name $$;
CREATE FUNCTION pg_temp.head(p_name text) RETURNS int LANGUAGE sql AS $$
    SELECT id FROM finance.recurring_payments r WHERE name = p_name
       AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments s WHERE s.predecessor_id = r.id) $$;
CREATE FUNCTION pg_temp.setrp(p_name text, p_args jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', pg_temp.head(p_name)) || p_args) $$;
CREATE FUNCTION pg_temp.del(p_name text) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_delete_recurring_payment(jsonb_build_object('recurring_payment_name', p_name)) $$;
CREATE FUNCTION pg_temp.planned(p_name text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_acc int; v_r jsonb;
BEGIN
    v_acc := (finance.fn_create_account(jsonb_build_object('name', p_name || 'konto', 'account_type', 'cash'))->>'account_id')::int;
    v_r := finance.fn_create_recurring_payment(jsonb_build_object('name', p_name, 'account_id', v_acc, 'direction', 'expense', 'amount', 50,
             'schedule_unit', 'month', 'schedule_day_of_month', 5, 'first_payment_date', pg_temp.m(1) + 4));
    v_r := pg_temp.setrp(p_name, jsonb_build_object('amount', 55, 'valid_from', pg_temp.m(4)));
    IF (v_r->>'split')::boolean IS DISTINCT FROM true OR pg_temp.dues(p_name) <> '1/5=50 2/5=50 3/5=50 4/5=55 5/5=55 6/5=55' THEN
        RAISE EXCEPTION 'FAIL [Aufbau %]: % %', p_name, v_r, pg_temp.dues(p_name); END IF;
END $$;


-- [P1] Loeschen nimmt nur die geplante Aenderung zurueck; Gebuehr, uebersprungener Termin und Schluessel ziehen mit; danach ganz loeschbar
DO $$
DECLARE v_r jsonb; v_old int; v_h int; v_acc int;
BEGIN
  PERFORM pg_temp.planned('__pd_a__');
  v_h := pg_temp.head('__pd_a__');
  SELECT predecessor_id, account_id INTO v_old, v_acc FROM finance.recurring_payments WHERE id = v_h;
  UPDATE finance.accounts SET fee_recurring_payment_id = v_h WHERE id = v_acc;
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date, paused) VALUES (v_h, pg_temp.m(5) + 4, true);
  INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (v_h, 'sepa_mandate', 'PDTESTMANDAT1', 'user');
  v_r := pg_temp.del('__pd_a__');
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_r->>'action' IS DISTINCT FROM 'planned_change_deleted'
     OR (v_r->>'recurring_payment_id')::int IS DISTINCT FROM v_old OR (v_r->>'planned_from')::date IS DISTINCT FROM pg_temp.m(4)
     OR (v_r->>'remaining_amount')::numeric IS DISTINCT FROM 50 OR v_r->>'currency' IS DISTINCT FROM 'EUR'
     OR v_r->>'status' IS DISTINCT FROM 'active' OR v_r->>'last_valid_day' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [P1 Rueckgabe]: %', v_r; END IF;
  IF pg_temp.dues('__pd_a__') <> '1/5=50 2/5=50 3/5=50 4/5=50 6/5=50' THEN RAISE EXCEPTION 'FAIL [P1 Termine]: %', pg_temp.dues('__pd_a__'); END IF;
  IF (SELECT fee_recurring_payment_id FROM finance.accounts WHERE id = v_acc) IS DISTINCT FROM v_old
     OR NOT EXISTS (SELECT 1 FROM finance.recurring_payment_keys WHERE recurring_payment_id = v_old AND key_value = 'PDTESTMANDAT1')
     OR (SELECT paused FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_old) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [P1 Umhaengen]'; END IF;
  v_r := pg_temp.del('__pd_a__');
  IF v_r->>'action' IS DISTINCT FROM 'deleted' OR EXISTS (SELECT 1 FROM finance.recurring_payments WHERE name = '__pd_a__') THEN
    RAISE EXCEPTION 'FAIL [P1 danach ganz]: %', v_r; END IF;
  RAISE NOTICE 'PASS [P1: nur die geplante Aenderung]';
END $$;

-- [P2] drei Glieder: nur die letzte Aenderung; pausiert bleibt pausiert; Ende bleibt; schon gekuendigt bleibt gekuendigt
DO $$
DECLARE v_r jsonb;
BEGIN
  PERFORM pg_temp.planned('__pd_b__');
  PERFORM pg_temp.setrp('__pd_b__', jsonb_build_object('amount', 60, 'valid_from', pg_temp.m(5)));
  v_r := pg_temp.del('__pd_b__');
  IF (v_r->>'remaining_amount')::numeric IS DISTINCT FROM 55 OR pg_temp.dues('__pd_b__') <> '1/5=50 2/5=50 3/5=50 4/5=55 5/5=55 6/5=55' THEN
    RAISE EXCEPTION 'FAIL [P2 drei Glieder]: % %', v_r, pg_temp.dues('__pd_b__'); END IF;
  PERFORM pg_temp.setrp('__pd_b__', jsonb_build_object('valid_to', pg_temp.m(6) - 1));
  PERFORM pg_temp.setrp('__pd_b__', '{"status":"paused"}');
  v_r := pg_temp.del('__pd_b__');
  IF v_r->>'status' IS DISTINCT FROM 'paused' OR (v_r->>'last_valid_day')::date IS DISTINCT FROM pg_temp.m(6) - 1 OR pg_temp.dues('__pd_b__') <> '' THEN
    RAISE EXCEPTION 'FAIL [P2 pausiert mit Ende]: %', v_r; END IF;
  PERFORM pg_temp.setrp('__pd_b__', '{"status":"active"}');
  IF pg_temp.dues('__pd_b__') <> '1/5=50 2/5=50 3/5=50 4/5=50 5/5=50' THEN RAISE EXCEPTION 'FAIL [P2 Ende bleibt]: %', pg_temp.dues('__pd_b__'); END IF;

  PERFORM pg_temp.planned('__pd_c__');
  PERFORM pg_temp.setrp('__pd_c__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  v_r := pg_temp.del('__pd_c__');
  IF (v_r->>'last_valid_day')::date IS DISTINCT FROM pg_temp.m(3) - 1 OR pg_temp.dues('__pd_c__') <> '1/5=50 2/5=50' THEN
    RAISE EXCEPTION 'FAIL [P2 gekuendigt]: % %', v_r, pg_temp.dues('__pd_c__'); END IF;
  RAISE NOTICE 'PASS [P2: drei Glieder, pausiert, Ende, gekuendigt]';
END $$;

-- [P3] Aenderung mit neuem Tag und Ende: nach dem Loeschen dieselben Monate am alten Tag (Tag spaeter und frueher)
DO $$
DECLARE v_r jsonb; v_day int; v_end date; v_n text;
BEGIN
  FOREACH v_day IN ARRAY ARRAY[20, 2] LOOP
    FOREACH v_end IN ARRAY ARRAY[pg_temp.m(5) + 9, pg_temp.m(6) - 1] LOOP
      v_n := format('__pd_d_%s_%s__', v_day, v_end);
      PERFORM pg_temp.planned(v_n);
      PERFORM pg_temp.del(v_n);
      PERFORM pg_temp.setrp(v_n, jsonb_build_object('valid_to', v_end));
      PERFORM pg_temp.setrp(v_n, jsonb_build_object('amount', 55, 'valid_from', pg_temp.m(4), 'schedule_day_of_month', v_day));
      IF pg_temp.dues(v_n) <> format('1/5=50 2/5=50 3/5=50 4/%s=55 5/%s=55', v_day, v_day) THEN
        RAISE EXCEPTION 'FAIL [P3 Aufbau % %]: %', v_day, v_end, pg_temp.dues(v_n); END IF;
      v_r := pg_temp.del(v_n);
      IF pg_temp.dues(v_n) <> '1/5=50 2/5=50 3/5=50 4/5=50 5/5=50' THEN
        RAISE EXCEPTION 'FAIL [P3 % %]: % %', v_day, v_end, v_r, pg_temp.dues(v_n); END IF;
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PASS [P3: neuer Tag und Ende]';
END $$;

-- [P4] Zubringer eines Sparplans: die Aenderung laesst sich ohne confirm_feeds_savings zuruecknehmen, der Auftrag selbst nicht;
--      Bank-Punkt haengt danach am alten Glied; an der Aenderung gebucht -> wie bisher abgelehnt
DO $$
DECLARE v_r jsonb; v_giro int; v_kid int; v_h int; v_old int;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__pd_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_kid  := (finance.fn_create_account('{"name":"__pd_kid__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('__pd_depot__', 'stocks_depot', 'EUR', 'active', v_kid);
  PERFORM finance.fn_create_savings_plan(jsonb_build_object('name', '__pd_plan__', 'depot_name', '__pd_depot__', 'isin', 'IE00B4L5Y983', 'symbol', 'IWDA',
    'security_name', 'Beispiel World', 'amount', 50, 'schedule_unit', 'month', 'first_payment_date', pg_temp.m(1) + 9));
  PERFORM finance.fn_create_recurring_transfer(jsonb_build_object('name', '__pd_t__', 'from_account_id', v_giro, 'to_account_id', v_kid, 'amount', 50,
    'schedule_unit', 'month', 'schedule_day_of_month', 5, 'first_payment_date', pg_temp.m(1) + 4));
  PERFORM pg_temp.setrp('__pd_t__', jsonb_build_object('amount', 55, 'valid_from', pg_temp.m(4)));
  v_h := pg_temp.head('__pd_t__');
  SELECT predecessor_id INTO v_old FROM finance.recurring_payments WHERE id = v_h;
  v_r := pg_temp.del('__pd_t__');
  IF v_r->>'action' IS DISTINCT FROM 'planned_change_deleted' OR v_r->'card_lines'->0->>'value' IS DISTINCT FROM 'finance.note.bank_change_standing_order_generic'
     OR (SELECT count(*) FROM finance.bank_todos WHERE head_id = v_old AND status = 'open') <> 1 THEN
    RAISE EXCEPTION 'FAIL [P4 Zubringer]: %', v_r; END IF;
  IF pg_temp.del('__pd_t__')->>'code' IS DISTINCT FROM 'feeds_savings' THEN RAISE EXCEPTION 'FAIL [P4 Auftrag selbst]'; END IF;

  PERFORM pg_temp.planned('__pd_e__');
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date)
    SELECT account_id, amount, core.fn_today(), 'other', id, pg_temp.m(4) + 4 FROM finance.recurring_payments WHERE id = pg_temp.head('__pd_e__');
  v_r := pg_temp.del('__pd_e__');
  IF (v_r->>'transaction_count')::int IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'FAIL [P4 gebucht]: %', v_r; END IF;
  RAISE NOTICE 'PASS [P4: Zubringer, Bank-Punkt, gebucht]';
END $$;

-- [P5] Der Write tut nur, was die Karte gezeigt hat (effective aus dem Probelauf): Stichtag inzwischen vorbei, inzwischen eine
--      (weitere) Aenderung geplant oder schon geloescht -> changed_since_card, nichts geschrieben
CREATE FUNCTION pg_temp.del_card(p_name text) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object('recurring_payment_name', p_name)
        || (core.fn_dry_run('finance.fn_delete_recurring_payment(jsonb)'::regprocedure, jsonb_build_object('recurring_payment_name', p_name))->'effective') $$;
DO $$
DECLARE v_r jsonb; v_card jsonb; v_id int; v_acc int;
BEGIN
  PERFORM pg_temp.planned('__pd_f__');
  v_card := pg_temp.del_card('__pd_f__');
  IF v_card IS NULL THEN RAISE EXCEPTION 'FAIL [P5 effective fehlt]'; END IF;
  -- nach Mitternacht: die Aenderung gilt seit gestern
  UPDATE finance.recurring_payments SET valid_from = core.fn_today() - 40, valid_to = core.fn_today() - 1 WHERE name = '__pd_f__' AND predecessor_id IS NULL;
  UPDATE finance.recurring_payments SET valid_from = core.fn_today() - 1 WHERE name = '__pd_f__' AND predecessor_id IS NOT NULL;
  v_r := finance.fn_delete_recurring_payment(v_card);
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'changed_since_card'
     OR (SELECT count(*) FROM finance.recurring_payments WHERE name = '__pd_f__') <> 2 THEN
    RAISE EXCEPTION 'FAIL [P5 Stichtag vorbei]: %', v_r; END IF;
  -- andere Richtung: Karte zeigte die ganze Zahlung, inzwischen ist eine Aenderung geplant
  v_acc := (finance.fn_create_account('{"name":"__pd_g_konto__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_create_recurring_payment(jsonb_build_object('name', '__pd_g__', 'account_id', v_acc, 'direction', 'expense', 'amount', 50,
             'schedule_unit', 'month', 'schedule_day_of_month', 5, 'first_payment_date', pg_temp.m(1) + 4));
  v_card := pg_temp.del_card('__pd_g__');
  PERFORM pg_temp.setrp('__pd_g__', jsonb_build_object('amount', 55, 'valid_from', pg_temp.m(4)));
  v_r := finance.fn_delete_recurring_payment(v_card);
  IF v_r->>'code' IS DISTINCT FROM 'changed_since_card' OR pg_temp.dues('__pd_g__') <> '1/5=50 2/5=50 3/5=50 4/5=55 5/5=55 6/5=55' THEN
    RAISE EXCEPTION 'FAIL [P5 neue Aenderung]: % %', v_r, pg_temp.dues('__pd_g__'); END IF;
  -- zwei Aenderungen, dieselbe Karte zweimal bestaetigt: nur eine geht weg
  PERFORM pg_temp.setrp('__pd_g__', jsonb_build_object('amount', 60, 'valid_from', pg_temp.m(5)));
  v_card := pg_temp.del_card('__pd_g__');
  v_r := finance.fn_delete_recurring_payment(v_card);
  IF v_r->>'action' IS DISTINCT FROM 'planned_change_deleted' THEN RAISE EXCEPTION 'FAIL [P5 wie gezeigt]: %', v_r; END IF;
  v_r := finance.fn_delete_recurring_payment(v_card);
  IF v_r->>'code' IS DISTINCT FROM 'changed_since_card' OR pg_temp.dues('__pd_g__') <> '1/5=50 2/5=50 3/5=50 4/5=55 5/5=55 6/5=55' THEN
    RAISE EXCEPTION 'FAIL [P5 zweimal bestaetigt]: % %', v_r, pg_temp.dues('__pd_g__'); END IF;
  -- dasselbe Glied, aber die Karte zeigte noch das Loeschen der ganzen Zahlung
  SELECT id INTO v_id FROM finance.recurring_payments WHERE id = pg_temp.head('__pd_g__');
  v_r := finance.fn_delete_recurring_payment(pg_temp.del_card('__pd_g__') || '{"card_action":"deleted"}');
  IF v_r->>'code' IS DISTINCT FROM 'changed_since_card' OR pg_temp.head('__pd_g__') IS DISTINCT FROM v_id THEN
    RAISE EXCEPTION 'FAIL [P5 andere Aktion]: %', v_r; END IF;
  RAISE NOTICE 'PASS [P5: Write = Karte]';
END $$;

-- [P6] drei Glieder, dann vor beiden Stichtagen beendet: genannt werden Betrag und Ende, die wirklich gelten
DO $$
DECLARE v_r jsonb;
BEGIN
  PERFORM pg_temp.planned('__pd_h__');
  PERFORM pg_temp.setrp('__pd_h__', jsonb_build_object('amount', 60, 'valid_from', pg_temp.m(5)));
  PERFORM pg_temp.setrp('__pd_h__', jsonb_build_object('valid_to', pg_temp.m(3) - 1));
  v_r := pg_temp.del('__pd_h__');
  IF (v_r->>'remaining_amount')::numeric IS DISTINCT FROM 50 OR (v_r->>'last_valid_day')::date IS DISTINCT FROM pg_temp.m(3) - 1
     OR v_r->>'status' IS DISTINCT FROM 'active' OR pg_temp.dues('__pd_h__') <> '1/5=50 2/5=50' THEN
    RAISE EXCEPTION 'FAIL [P6]: % %', v_r, pg_temp.dues('__pd_h__'); END IF;
  RAISE NOTICE 'PASS [P6: drei Glieder, vorher beendet]';
END $$;

-- [P7] Tag, der ohne die Aenderung wieder gilt: nur bei Monats-Rhythmus und nur, wenn er sich unterscheidet; Monatsletzter als -1,
--      auch wenn er nur am Anker (31.) steht
DO $$
DECLARE v_r jsonb; v_c record; v_n text; v_k int := 0;
BEGIN
  FOR v_c IN SELECT * FROM (VALUES (5, 20, 5), (5, -1, 5), (-1, 5, -1), (NULL, 20, -1), (5, NULL, NULL), (5, 5, NULL)) c(alt, neu, soll) LOOP
    v_k := v_k + 1; v_n := '__pd_t' || v_k || '__';
    PERFORM pg_temp.planned(v_n);
    PERFORM pg_temp.del(v_n);
    UPDATE finance.recurring_payments SET schedule_day_of_month = v_c.alt,
           first_payment_date = CASE WHEN v_c.alt IS NULL THEN '2026-01-31' ELSE first_payment_date END WHERE name = v_n;
    PERFORM pg_temp.setrp(v_n, jsonb_strip_nulls(jsonb_build_object('amount', 55, 'valid_from', pg_temp.m(4), 'schedule_day_of_month', v_c.neu)));
    v_r := pg_temp.del(v_n);
    IF v_r->>'action' IS DISTINCT FROM 'planned_change_deleted' OR NOT v_r ? 'remaining_day' OR (v_r->>'remaining_day')::int IS DISTINCT FROM v_c.soll THEN
      RAISE EXCEPTION 'FAIL [P7 %]: %', v_c, v_r; END IF;
  END LOOP;
  -- Jahreszahlung: das Raster kennt keinen Tag im Monat
  PERFORM pg_temp.planned('__pd_ty__');
  UPDATE finance.recurring_payments SET schedule_unit = 'year', schedule_day_of_month = CASE WHEN predecessor_id IS NULL THEN 5 ELSE 20 END WHERE name = '__pd_ty__';
  v_r := pg_temp.del('__pd_ty__');
  IF v_r->>'action' IS DISTINCT FROM 'planned_change_deleted' OR v_r->>'remaining_day' IS NOT NULL THEN RAISE EXCEPTION 'FAIL [P7 Jahr]: %', v_r; END IF;
  RAISE NOTICE 'PASS [P7: Tag, der wieder gilt]';
END $$;

ROLLBACK;
