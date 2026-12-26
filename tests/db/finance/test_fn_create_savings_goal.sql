-- tests/db/finance/test_fn_create_savings_goal.sql
-- Testet fn_create_savings_goal: Ziel + recurring_payment + FK-Link.
-- Rate/Zieldatum rechnet die DB (fn_savings_rate_schedule), nicht das LLM:
-- target_amount + genau eines von {target_date, monthly_savings_rate}.
BEGIN;

DO $$
DECLARE
  v_result   JSONB;
  v_acct_id  INT;
  v_pot_id   INT;   -- Sparkonto (Reserve-Topf) ist Pflicht
  v_goal_id  INT;
  v_rp_id    INT;
  v_dom      SMALLINT := 15;
  v_rp_amount  NUMERIC;
  v_rp_account INT;
  v_rp_unit    TEXT;
  v_linked_rp  INT;
  v_goal_date  DATE;
BEGIN

  -- Setup: Abbuchungskonto
  SELECT finance.fn_create_account(
    '{"name":"__test_saving_acct__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_acct_id := (v_result->>'account_id')::int;
  SELECT finance.fn_create_account(
    '{"name":"__test_saving_pot__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_pot_id := (v_result->>'account_id')::int;

  -- TEST 1: ziel-getrieben — 12000 EUR, first 2027-01-01 .. target 2028-01-01 -> 12 Monate -> Rate 1000 (DB-berechnet)
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name',                '__test_saving_goal__',
    'goal_type',           'vacation',
    'target_amount',       12000,
    'target_date',         '2028-01-01',
    'account_id',          v_acct_id,
    'reserve_account_id',  v_pot_id,
    'schedule_day_of_month', v_dom,
    'first_payment_date',  '2027-01-01',
    'notes',               'Urlaub 2027'
  )) INTO v_result;

  IF NOT (v_result ? 'goal_id') OR NOT (v_result ? 'recurring_payment_id') THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal: fehlende IDs im Result, got %', v_result;
  END IF;
  v_goal_id := (v_result->>'goal_id')::int;
  v_rp_id   := (v_result->>'recurring_payment_id')::int;

  -- Assert: Post-State — Rate DB-berechnet (1000), target_date durchgereicht
  IF (v_result->>'monthly_rate')::numeric IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [return monthly_rate]: erwartet 1000, got %', v_result->>'monthly_rate';
  END IF;
  IF (v_result->>'target_date')::date IS DISTINCT FROM '2028-01-01'::date THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [return target_date]: erwartet 2028-01-01, got %', v_result->>'target_date';
  END IF;
  -- Post-State-Vertrag: kein Echo der Eingabe reserve_account_id
  IF v_result ? 'reserve_account_id' THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [reserve echo]: Input-Echo im Return, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [target-driven]: rate=%, goal_id=%, rp_id=%', v_result->>'monthly_rate', v_goal_id, v_rp_id;

  -- Assert: Sparziel korrekt gespeichert (target_date = aufgeloest)
  SELECT target_date INTO v_goal_date FROM finance.savings_goals
  WHERE id = v_goal_id AND target_amount = 12000 AND status = 'active' AND recurring_payment_id = v_rp_id;
  IF v_goal_date IS DISTINCT FROM '2028-01-01'::date THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal: Sparziel nicht korrekt in DB (target_date=%)', v_goal_date;
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [Sparziel in DB]';

  -- Assert: recurring_payment korrekt (Rate = -1000, monatlich, richtiges Konto)
  SELECT amount, account_id, schedule_unit::text
  INTO v_rp_amount, v_rp_account, v_rp_unit
  FROM finance.recurring_payments WHERE id = v_rp_id;

  IF v_rp_amount IS DISTINCT FROM -1000 THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [rp_amount]: erwartet -1000, got %', v_rp_amount;
  END IF;
  IF v_rp_account IS DISTINCT FROM v_acct_id THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [rp_account]: erwartet %, got %', v_acct_id, v_rp_account;
  END IF;
  IF v_rp_unit IS DISTINCT FROM 'month' THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [rp_unit]: erwartet month, got %', v_rp_unit;
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [recurring_payment: amount=%, account=%, unit=%]',
    v_rp_amount, v_rp_account, v_rp_unit;

  -- Assert: FK-Link goal -> rp gesetzt
  SELECT recurring_payment_id INTO v_linked_rp
  FROM finance.savings_goals WHERE id = v_goal_id;
  IF v_linked_rp IS DISTINCT FROM v_rp_id THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [FK-Link]: erwartet %, got %', v_rp_id, v_linked_rp;
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [FK-Link gesetzt]';

  -- Assert: schedule_day_of_month korrekt
  IF NOT EXISTS (
    SELECT 1 FROM finance.recurring_payments
    WHERE id = v_rp_id AND schedule_day_of_month = v_dom
  ) THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal: schedule_day_of_month % nicht gespeichert', v_dom;
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [schedule_day_of_month=%]', v_dom;

  -- TEST 2: raten-getrieben — 50000 EUR bei 200/Monat (kein target_date) -> DB berechnet target_date (first + 250 Monate)
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name', '__test_saving_goal_ratedriven__', 'target_amount', 50000,
    'monthly_savings_rate', 200,
    'account_id', v_acct_id, 'reserve_account_id', v_pot_id,'schedule_day_of_month', 1, 'first_payment_date', '2027-01-01'
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [rate-driven]: erwartet ok=true, got %', v_result;
  END IF;
  IF (v_result->>'monthly_rate')::numeric IS DISTINCT FROM 200 THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [rate-driven rate]: erwartet 200, got %', v_result->>'monthly_rate';
  END IF;
  -- 250 Raten ab 01.01.2027: Zieldatum = Tag der 250. (letzten) Rate = erste Rate + 249 Monate
  IF (v_result->>'target_date')::date IS DISTINCT FROM ('2027-01-01'::date + INTERVAL '249 months')::date THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [rate-driven date]: erwartet %, got %',
      ('2027-01-01'::date + INTERVAL '249 months')::date, v_result->>'target_date';
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [rate-driven]: date=%', v_result->>'target_date';

  -- TEST 3: weder Datum noch Rate -> {ok:false} (korrigierbar, kein RAISE)
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name', '__test_saving_goal_neither__', 'target_amount', 5000,
    'account_id', v_acct_id, 'reserve_account_id', v_pot_id,'schedule_day_of_month', 15, 'first_payment_date', '2027-01-01'
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [neither]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [neither date nor rate -> ok:false]';

  -- TEST 4: Rate <= 0 (raten-getrieben, kein Datum) -> {ok:false}
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name', '__test_saving_goal_bad_rate__', 'target_amount', 5000,
    'monthly_savings_rate', 0,
    'account_id', v_acct_id, 'reserve_account_id', v_pot_id,'schedule_day_of_month', 15, 'first_payment_date', '2027-01-01'
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [rate<=0]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [rate<=0 -> ok:false]';

  -- TEST 5: Zielbetrag <= 0 -> {ok:false}
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name', '__test_saving_goal_bad_target__', 'target_amount', 0,
    'target_date', '2028-01-01',
    'account_id', v_acct_id, 'reserve_account_id', v_pot_id,'schedule_day_of_month', 15, 'first_payment_date', '2027-01-01'
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [target<=0]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [target<=0 -> ok:false]';

  -- TEST 6: beneficiary_person_id (beguenstigte Person, z. B. Kind-Sparziel) gesetzt + NULL=Haushalt.
  INSERT INTO agent.persons (person_id, full_name, role)
  VALUES ('__test_sg_kid', 'Test Kind', 'child') ON CONFLICT (person_id) DO NOTHING;
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name', '__test_saving_goal_kid__', 'target_amount', 6000, 'target_date', '2030-01-01',
    'account_id', v_acct_id, 'reserve_account_id', v_pot_id,'schedule_day_of_month', 1, 'first_payment_date', '2027-01-01',
    'beneficiary_person_id', '__test_sg_kid'
  )) INTO v_result;
  v_goal_id := (v_result->>'goal_id')::int;
  IF NOT EXISTS (SELECT 1 FROM finance.savings_goals WHERE id = v_goal_id AND beneficiary_person_id = '__test_sg_kid') THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [6]: beneficiary_person_id nicht gesetzt (id=%)', v_goal_id;
  END IF;
  -- Das Ziel aus TEST 1 (ohne beneficiary) -> NULL = Haushalt.
  IF NOT EXISTS (SELECT 1 FROM finance.savings_goals WHERE name = '__test_saving_goal__' AND beneficiary_person_id IS NULL) THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [6b]: ohne beneficiary muss NULL=Haushalt sein';
  END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [6 beneficiary_person_id gesetzt + NULL=Haushalt]';

  -- TEST 6c: ohne genannte Person erbt das Ziel den Inhaber des Spartopfs (Topf einer Person, fn_default_beneficiary)
  DECLARE v_pot_p INT; BEGIN
    INSERT INTO agent.persons (person_id, full_name, role)
    VALUES ('__test_sg_owner', 'Test Inhaber', 'owner') ON CONFLICT (person_id) DO NOTHING;
    INSERT INTO finance.accounts (name, account_type, currency, status, owner_person_id)
      VALUES ('__test_sg_pot_owned__', 'cash', 'EUR', 'active', '__test_sg_owner') RETURNING id INTO v_pot_p;
    SELECT finance.fn_create_savings_goal(jsonb_build_object(
      'name', '__test_saving_goal_owned__', 'target_amount', 6000, 'target_date', '2030-01-01',
      'account_id', v_acct_id, 'reserve_account_id', v_pot_p, 'schedule_day_of_month', 1, 'first_payment_date', '2027-01-01'
    )) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true
       OR (SELECT beneficiary_person_id FROM finance.savings_goals WHERE id = (v_result->>'goal_id')::int) IS DISTINCT FROM '__test_sg_owner'
       OR v_result->>'beneficiary_person_id' IS DISTINCT FROM '__test_sg_owner'
       OR v_result->'effective'->>'beneficiary_person_id' IS DISTINCT FROM '__test_sg_owner' THEN
      RAISE EXCEPTION 'FAIL fn_create_savings_goal [6c Topf-Inhaber]: %', v_result; END IF;
    RAISE NOTICE 'PASS fn_create_savings_goal [6c ohne Person -> Inhaber des Spartopfs]';
  END;

  -- TEST 7: priority gesetzt -> persistiert; ohne priority -> NULL (unpriorisiert).
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name', '__test_saving_goal_prio__', 'target_amount', 6000, 'target_date', '2030-01-01',
    'account_id', v_acct_id, 'reserve_account_id', v_pot_id,'schedule_day_of_month', 1, 'first_payment_date', '2027-01-01',
    'priority', 1
  )) INTO v_result;
  v_goal_id := (v_result->>'goal_id')::int;
  IF (SELECT priority FROM finance.savings_goals WHERE id = v_goal_id) IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [7 priority]: erwartet 1, got %', (SELECT priority FROM finance.savings_goals WHERE id = v_goal_id); END IF;
  -- TEST 1-Ziel ohne priority -> NULL (unpriorisiert)
  IF (SELECT priority FROM finance.savings_goals WHERE name = '__test_saving_goal__') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL fn_create_savings_goal [7b priority]: ohne Eingabe muss priority NULL sein'; END IF;
  RAISE NOTICE 'PASS fn_create_savings_goal [7 priority=1 gesetzt + ohne Eingabe NULL]';

  -- TEST 9: ein Sparziel braucht ein Sparkonto -> ohne/ungeeignetes Konto {ok:false}, kein Write.
  DECLARE v_cnt0 int; v_depot int; v_closed int; v_loan int; BEGIN
    SELECT count(*) INTO v_cnt0 FROM finance.savings_goals;
    -- (9a) ohne reserve_account_id
    SELECT finance.fn_create_savings_goal(jsonb_build_object(
      'name', '__test_sg_no_pot__', 'target_amount', 3000, 'target_date', '2030-01-01',
      'account_id', v_acct_id, 'schedule_day_of_month', 1, 'first_payment_date', '2027-01-01')) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR COALESCE(v_result->>'reason','') NOT ILIKE '%savings account%' THEN
      RAISE EXCEPTION 'FAIL [9a]: ohne Sparkonto erwartet ok:false mit Grund, got %', v_result; END IF;
    -- (9b) Depot als Topf (Saldo strukturell 0) -> abgelehnt
    INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
      VALUES ('__test_sg_depot__','stocks_depot','EUR','active', v_acct_id) RETURNING id INTO v_depot;
    SELECT finance.fn_create_savings_goal(jsonb_build_object(
      'name', '__test_sg_depot_pot__', 'target_amount', 3000, 'target_date', '2030-01-01',
      'account_id', v_acct_id, 'reserve_account_id', v_depot,
      'schedule_day_of_month', 1, 'first_payment_date', '2027-01-01')) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL [9b]: Depot als Sparkonto erwartet ok:false, got %', v_result; END IF;
    -- (9c) geschlossenes Konto als Topf -> abgelehnt
    INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__test_sg_closed__','cash','EUR','closed') RETURNING id INTO v_closed;
    SELECT finance.fn_create_savings_goal(jsonb_build_object(
      'name', '__test_sg_closed_pot__', 'target_amount', 3000, 'target_date', '2030-01-01',
      'account_id', v_acct_id, 'reserve_account_id', v_closed,
      'schedule_day_of_month', 1, 'first_payment_date', '2027-01-01')) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL [9c]: geschlossenes Sparkonto erwartet ok:false, got %', v_result; END IF;
    -- (9d) Topf = Abbuchungskonto -> abgelehnt (bestehende Regel)
    SELECT finance.fn_create_savings_goal(jsonb_build_object(
      'name', '__test_sg_same__', 'target_amount', 3000, 'target_date', '2030-01-01',
      'account_id', v_acct_id, 'reserve_account_id', v_acct_id,
      'schedule_day_of_month', 1, 'first_payment_date', '2027-01-01')) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL [9d]: Topf = Abbuchungskonto erwartet ok:false, got %', v_result; END IF;
    -- (9e) Festgeld als Topf ist erlaubt
    INSERT INTO finance.accounts (name, account_type, currency, status, fixed_deposit_maturity_date) VALUES ('__test_sg_fd__','fixed_deposit','EUR','active','2030-12-31') RETURNING id INTO v_loan;
    SELECT finance.fn_create_savings_goal(jsonb_build_object(
      'name', '__test_sg_fd_pot__', 'target_amount', 3000, 'target_date', '2030-01-01',
      'account_id', v_acct_id, 'reserve_account_id', v_loan,
      'schedule_day_of_month', 1, 'first_payment_date', '2027-01-01')) INTO v_result;
    IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'FAIL [9e]: Festgeld als Sparkonto erwartet ok:true, got %', v_result; END IF;
    IF (SELECT count(*) FROM finance.savings_goals) <> v_cnt0 + 1 THEN
      RAISE EXCEPTION 'FAIL [9]: abgelehnte Anlagen duerfen nichts schreiben (Delta %)', (SELECT count(*) FROM finance.savings_goals) - v_cnt0; END IF;
    -- Post-State: die neue Rate ist ein Transfer in den Topf (Fortschritt messbar)
    IF NOT EXISTS (SELECT 1 FROM finance.savings_goal_progress WHERE id = (v_result->>'goal_id')::int AND progress_measurable) THEN
      RAISE EXCEPTION 'FAIL [9e]: neues Ziel mit Topf muss progress_measurable sein'; END IF;
    RAISE NOTICE 'PASS fn_create_savings_goal [9 Sparkonto Pflicht: fehlt/Depot/geschlossen/gleich -> ok:false; Festgeld ok]';
  END;

END $$;

-- TEST 8: Ueber-Spar-Sofort-Hinweis (Event-Fold). Die Fold-fn liest monthly_cashflow_summary
-- (globale Single-Row-View; monthly_free>=0 + monthly_account_change<0) -> SAVEPOINT + bestehende rp
-- der TESTs 1-7 neutralisieren, kontrollierten Cashflow setzen, danach ROLLBACK TO SAVEPOINT. (8a) Reserve-Rate
-- kippt die Kontoveraenderung <0 -> savings_squeeze-Note im {ok:true}-Return. (8b) gesunde Rate -> keine Note.
SAVEPOINT sg_fold;
UPDATE finance.recurring_payments SET status='paused';
DO $$
DECLARE
  v_result jsonb; v_fund int; v_res int; v_rp8a int;
BEGIN
  SELECT finance.fn_create_account('{"name":"__pl_fund__","account_type":"cash","currency":"EUR"}'::jsonb) INTO v_result;
  v_fund := (v_result->>'account_id')::int;
  SELECT finance.fn_create_account('{"name":"__pl_resv__","account_type":"cash","currency":"EUR"}'::jsonb) INTO v_result;
  v_res := (v_result->>'account_id')::int;
  -- kleines Einkommen +1000/Monat (aktiv, non-transfer)
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
  VALUES ('__pl_fold_inc__', v_fund, 1000, 'month', current_date, current_date);

  -- (8a) Reserve-Topf + Rate 1500/Monat (Transfer) -> monthly_net +1000, liquidity_net -500 -> Fold
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name','__pl_fold_goal__','target_amount', 90000, 'monthly_savings_rate', 1500,
    'account_id', v_fund, 'reserve_account_id', v_res,
    'schedule_day_of_month', 1, 'first_payment_date', current_date::text
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [8a setup]: Ziel-Anlage scheiterte: %', v_result; END IF;
  IF NOT (v_result ? 'savings_squeeze') OR COALESCE(v_result->'savings_squeeze'->>'note','') = '' THEN
    RAISE EXCEPTION 'FAIL [8a]: kein savings_squeeze-Fold mit note bei Kontoveraenderung <0, got %', v_result; END IF;
  IF (v_result->'savings_squeeze'->>'account_change')::numeric IS DISTINCT FROM -500.00 THEN
    RAISE EXCEPTION 'FAIL [8a]: account_change -500 erwartet (frei 1000 - Sparen 1500), got %', v_result->'savings_squeeze'; END IF;
  RAISE NOTICE 'PASS [8a: Reserve-Rate kippt die Kontoveraenderung <0 -> savings_squeeze-Fold im Return]';

  -- 8a-Rate raus, damit 8b sauber misst
  v_rp8a := (v_result->>'recurring_payment_id')::int;
  UPDATE finance.recurring_payments SET status='paused' WHERE id = v_rp8a;

  -- (8b) gesunde Rate 200/Monat -> monthly_net +1000, liquidity_net +800 -> keine Note
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name','__pl_fold_goal_ok__','target_amount', 90000, 'monthly_savings_rate', 200,
    'account_id', v_fund, 'reserve_account_id', v_res,
    'schedule_day_of_month', 1, 'first_payment_date', current_date::text
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [8b setup]: Ziel-Anlage scheiterte: %', v_result; END IF;
  IF v_result ? 'savings_squeeze' THEN
    RAISE EXCEPTION 'FAIL [8b]: savings_squeeze-Fold trotz gesundem liquidity_net (+800), got %', v_result; END IF;
  RAISE NOTICE 'PASS [8b: gesunde Rate -> kein Fold]';

  -- (8c) schon bestehendes Pflicht-Defizit: Ausgabe 1200 > Einnahmen 1000 -> neues Ziel warnt trotzdem
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = (v_result->>'recurring_payment_id')::int;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
  VALUES ('__pl_fold_rent__', v_fund, -1200, 'month', current_date, current_date);
  PERFORM core.fn_notify_resolve('finance', 'savings_squeeze');   -- Latch aus 8a zuruecksetzen (sonst 24h-TTL)
  SELECT finance.fn_create_savings_goal(jsonb_build_object(
    'name','__pl_fold_goal_deficit__','target_amount', 9000, 'monthly_savings_rate', 100,
    'account_id', v_fund, 'reserve_account_id', v_res,
    'schedule_day_of_month', 1, 'first_payment_date', current_date::text
  )) INTO v_result;
  IF COALESCE(v_result->'savings_squeeze'->>'note','') NOT ILIKE '%already exceed%' THEN
    RAISE EXCEPTION 'FAIL [8c]: im Pflicht-Defizit muss die Anlage warnen (already exceed), got %', v_result; END IF;
  RAISE NOTICE 'PASS [8c: Sparziel im bestehenden Defizit -> Hinweis]';
END $$;
ROLLBACK TO SAVEPOINT sg_fold;

-- Sparziel-Zweckbindung (Anlegen ohne Rate / mit Startbestand / mit Sparplan):
--  (C1) Fall: Geld liegt schon auf einem P2P-Konto, already_saved = Ziel, kein Abbuchungskonto -> ok, keine rp,
--       monthly_rate 0, current_amount = Ziel, 100 %, eine manual-Journal-Zeile, Karten-Hinweis "gedeckt"
--  (C2) teilweise gedeckt: Rate auf dem Rest, rp in den Topf, Startbestand im Journal
--  (C3) keine Quelle (kein Startbestand, keine Rate/kein Abbuchungskonto, kein Sparplan) -> ok:false, kein Write
--  (C4) Startbestand groesser als der freie Saldo -> ok:false insufficient_free_balance, kein Write
--  (C5) Depot als Topf, voll gedeckt durch Depot-Zuordnung (EUR) -> ok, keine rp, Warnkarte (Ziel kurz vor dem Termin)
--  (C6) Depot als Topf, nicht gedeckt, ohne Sparplan -> ok:false
--  (C7) Sparplan bei Anlage verknuepfen: keine eigene rp, required_monthly_rate + plan_monthly_amount, Plan gebunden
--  (C8) Sparplan, der schon an ein anderes Ziel gebunden ist -> ok:false
DO $$
DECLARE
  v_giro int; v_p2p int; v_p2p2 int; v_settle int; v_depot int; v_r jsonb; v_goal int; v_cnt int; v_cnt0 int; v_plan int;
  v_exp numeric;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__sgc_giro__","account_type":"cash","opening_balance":9000}'::jsonb)->>'account_id')::int;
  v_p2p  := (finance.fn_create_account('{"name":"__sgc_p2p__","account_type":"p2p","opening_balance":4000}'::jsonb)->>'account_id')::int;
  v_p2p2 := (finance.fn_create_account('{"name":"__sgc_p2p2__","account_type":"p2p","opening_balance":1000}'::jsonb)->>'account_id')::int;

  -- (C1)
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgc Reise__','target_amount',3000,
           'target_date',(core.fn_today() + 70)::text,'reserve_account_id',v_p2p,'already_saved',3000));
  v_goal := (v_r->>'goal_id')::int;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_r->>'recurring_payment_id' IS NOT NULL
     OR (v_r->>'monthly_rate')::numeric IS DISTINCT FROM 0 OR (v_r->>'current_amount')::numeric IS DISTINCT FROM 3000
     OR NOT (v_r->'card_lines' @> '[{"value":"finance.note.goal_covered"}]'::jsonb) THEN
    RAISE EXCEPTION 'FAIL create [C1 Fall]: %', v_r; END IF;
  IF (SELECT progress_percent FROM finance.savings_goal_progress WHERE id = v_goal) IS DISTINCT FROM 100.00
     OR (SELECT recurring_payment_id FROM finance.savings_goals WHERE id = v_goal) IS NOT NULL
     OR (SELECT count(*) FROM finance.savings_goal_reserve_entries WHERE savings_goal_id = v_goal AND kind = 'manual'
                                                                   AND account_id = v_p2p AND delta_native = 3000) <> 1 THEN
    RAISE EXCEPTION 'FAIL create [C1 Zustand]'; END IF;
  RAISE NOTICE 'PASS create [C1: Startbestand = Ziel auf P2P -> keine Rate, 100 %%, Hinweis gedeckt]';

  -- (C2) 2000 Ziel, 500 schon auf p2p2, Rest 1500 ueber eine Rate vom Giro; erste Rate am naechsten Monatsersten (Termine
  -- vor dem heute genannten Kontostand zaehlten nicht)
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgc Rad__','target_amount',2000,
           'target_date',(date_trunc('month', core.fn_today()) + interval '13 months' - interval '1 day')::date::text,
           'first_payment_date',(date_trunc('month', core.fn_today()) + interval '1 month')::date::text,'account_id',v_giro,
           'reserve_account_id',v_p2p2,'already_saved',500));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'monthly_rate')::numeric IS DISTINCT FROM 125
     OR (SELECT target_account_id FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int) IS DISTINCT FROM v_p2p2
     OR (v_r->>'current_amount')::numeric IS DISTINCT FROM 500 OR (v_r->>'months')::int IS DISTINCT FROM 12
     OR v_r->'effective'->>'reserve_currency' IS DISTINCT FROM 'EUR' THEN
    RAISE EXCEPTION 'FAIL create [C2 teilweise]: % (12 Termine ab dem naechsten Monatsersten: 1500/12 = 125)', v_r; END IF;
  RAISE NOTICE 'PASS create [C2: Rate auf dem Rest 1500/12, rp in den Topf]';

  SELECT count(*) INTO v_cnt0 FROM finance.savings_goals;
  -- (C3)
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgc Nix__','target_amount',1000,
           'target_date',(core.fn_today() + 200)::text,'reserve_account_id',v_p2p));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL create [C3 keine Quelle]: %', v_r; END IF;
  -- (C4) auf v_p2p sind 3000 von 4000 zugeordnet -> 1500 passen nicht
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgc Zuviel__','target_amount',1500,
           'target_date',(core.fn_today() + 200)::text,'reserve_account_id',v_p2p,'already_saved',1500));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'insufficient_free_balance'
     OR (v_r->>'free')::numeric IS DISTINCT FROM 1000 OR v_r->>'reason' NOT LIKE 'Only 1000.00 %' THEN
    RAISE EXCEPTION 'FAIL create [C4 freier Saldo]: %', v_r; END IF;
  IF (SELECT count(*) FROM finance.savings_goals) <> v_cnt0 THEN RAISE EXCEPTION 'FAIL create [C3/C4 kein Write]'; END IF;
  RAISE NOTICE 'PASS create [C3 keine Quelle, C4 mehr als frei -> ok:false ohne Write]';

  -- (C5)/(C6) Depot als Topf
  v_settle := (finance.fn_create_account('{"name":"__sgc_settle__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_depot  := (finance.fn_create_account(jsonb_build_object('name','__sgc_depot__','account_type','stocks_depot','settlement_id',v_settle))->>'account_id')::int;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgc Auto__','target_amount',4000,
           'target_date',(core.fn_today() + 900)::text,'reserve_account_id',v_depot,'already_saved',5000));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_r->>'recurring_payment_id' IS NOT NULL
     OR (SELECT currency FROM finance.savings_goal_reserve_entries WHERE savings_goal_id = (v_r->>'goal_id')::int) IS DISTINCT FROM 'EUR'
     -- Startbestand 5000 im Depot liegt ueber dem Pfad (Ziel 4000 in ~30 Monaten) -> Warnkarte mit Knopf
     -- "Risiko eingehen" statt des weichen Hinweises; ohne gezeigte Lage kein Stempel
     OR NOT (v_r->'card_lines' @> '[{"value":"finance.note.goal_depot_risk"}]'::jsonb)
     OR v_r->>'card_approve_key' IS DISTINCT FROM 'finance.hitl.accept_depot_risk'
     OR (v_r->'effective'->'depot_risk_shown'->>'limit_eur')::numeric IS DISTINCT FROM 5000
     OR EXISTS (SELECT 1 FROM finance.savings_goal_risk_decisions WHERE savings_goal_id = (v_r->>'goal_id')::int) THEN
    RAISE EXCEPTION 'FAIL create [C5 Depot gedeckt + Warnkarte im Fenster]: %', v_r; END IF;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgc Haus__','target_amount',40000,
           'target_date',(core.fn_today() + 900)::text,'account_id',v_giro,'reserve_account_id',v_depot,'already_saved',1000));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL create [C6 Depot ohne Sparplan]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [C5 Depot gedeckt ohne Rate, C6 Depot ungedeckt ohne Sparplan abgelehnt]';

  -- (C7) Sparplan 50/Monat bei Anlage verknuepfen
  v_r := finance.fn_create_savings_plan(jsonb_build_object('name','__sgc_plan__','depot_name','__sgc_depot__',
           'isin','IE00B4L5Y983','symbol','IUSQ','security_name','iShares MSCI World','amount',50,
           'schedule_interval',1,'schedule_unit','month','first_payment_date',core.fn_today()::text));
  v_plan := (v_r->>'savings_plan_id')::int;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgc Rente__','target_amount',12000,
           'target_date','2036-12-31','first_payment_date','2026-12-01','reserve_account_id',v_depot,'savings_plan','__sgc_plan__'));
  v_exp := CEIL(12000.0 / 121 * 100) / 100;   -- 01.12.2026 .. 01.12.2036 = 121 Termine
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_r->>'recurring_payment_id' IS NOT NULL
     OR (v_r->>'required_monthly_rate')::numeric IS DISTINCT FROM v_exp OR (v_r->>'plan_monthly_amount')::numeric IS DISTINCT FROM 50
     OR (v_r->>'savings_plan_id')::int IS DISTINCT FROM v_plan
     OR (SELECT savings_goal_id FROM finance.savings_plans WHERE id = v_plan) IS DISTINCT FROM (v_r->>'goal_id')::int
     OR NOT (v_r->'card_lines' @> '[{"value":"finance.note.goal_plan_rate"}]'::jsonb)
     OR v_r->'card_lines' @> '[{"value":"finance.note.goal_derisk_window"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL create [C7 Sparplan]: % (erwartet required %)', v_r, v_exp; END IF;
  RAISE NOTICE 'PASS create [C7: Sparplan verknuepft, keine eigene Rate, Plan 50 vs noetig %]', v_exp;

  -- (C8)
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgc Zweit__','target_amount',5000,
           'target_date','2036-12-31','reserve_account_id',v_depot,'savings_plan','__sgc_plan__'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL create [C8 Plan schon gebunden]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [C8: schon gebundener Sparplan -> ok:false]';

  -- (C9) Startbestand auf einem Fremdwaehrungs-Topf ohne Kurs -> ok:false (nie den nativen Betrag still als EUR nehmen)
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('CHF', 2) ON CONFLICT (code) DO NOTHING;
  DELETE FROM finance.fx_rates WHERE quote_currency = 'CHF' OR base_currency = 'CHF';
  PERFORM finance.fn_create_account('{"name":"__sgc_chf__","account_type":"cash","currency":"CHF","opening_balance":1000}'::jsonb);
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgc Franken__','target_amount',800,
           'target_date',(core.fn_today() + 200)::text,'reserve_account_id',(SELECT id FROM finance.accounts WHERE name = '__sgc_chf__'),
           'already_saved',500));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT ILIKE '%exchange rate%' THEN
    RAISE EXCEPTION 'FAIL create [C9 kein Kurs]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [C9: Fremdwaehrungs-Startbestand ohne Kurs -> ok:false]';
END $$;

-- (a) ein bestehender Dauerauftrag in den Topf darf nicht geloescht und als Ziel-Rate ohne Tag neu
-- angelegt werden -> Guard existing_transfer + Fortfuehren (replace_transfer); (b) ein Depot-Ziel mit Sparplaenen
-- braucht weder Datum noch Rate -> mehrere Plaene, Datum aus ihrem Monatsbetrag.
DO $$
DECLARE
  v_r      JSONB;
  v_from   INT; v_from2 INT;
  v_pot1   INT; v_pot2 INT; v_pot3 INT; v_pot4 INT; v_pot5 INT;
  v_depot  INT;
  v_next1  DATE := (date_trunc('month', current_date) + interval '1 month')::date;   -- der 1. des Folgemonats
  v_old    INT;
  v_rp     finance.recurring_payments%ROWTYPE;
  v_p1 INT; v_p2 INT; v_p3 INT; v_p4 INT; v_pk INT;
  v_due    DATE;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__sgr_from__","account_type":"cash","currency":"EUR","opening_balance":5000}'::jsonb)->>'account_id')::int INTO v_from;
  SELECT (finance.fn_create_account('{"name":"__sgr_from2__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_from2;
  SELECT (finance.fn_create_account('{"name":"__sgr_pot1__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_pot1;
  SELECT (finance.fn_create_account('{"name":"__sgr_pot2__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_pot2;
  SELECT (finance.fn_create_account('{"name":"__sgr_pot3__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_pot3;
  SELECT (finance.fn_create_account('{"name":"__sgr_pot4__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_pot4;
  SELECT (finance.fn_create_account('{"name":"__sgr_pot5__","account_type":"p2p","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_pot5;

  -- (R1) freistehender Dauerauftrag (Start kuenftig) in pot1 -> Ziel mit Rate: existing_transfer vor dem Konto-Check
  v_r := finance.fn_create_recurring_transfer(jsonb_build_object('name','__sgr_uebertrag1__','from_account_id',v_from,
           'to_account_id',v_pot1,'amount',150,'schedule_unit','month','schedule_day_of_month',1,'first_payment_date',v_next1));
  v_old := (v_r->>'recurring_payment_id')::int;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr Ziel1__','target_amount',3000,
           'monthly_savings_rate',150,'reserve_account_id',v_pot1));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'existing_transfer'
     OR jsonb_array_length(v_r->'transfers') <> 1 OR (v_r->'transfers'->0->>'id')::int <> v_old
     OR EXISTS (SELECT 1 FROM finance.savings_goals WHERE name = '__sgr Ziel1__') THEN
    RAISE EXCEPTION 'FAIL create [R1 existing_transfer]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [R1: bestehender Dauerauftrag -> existing_transfer vor dem Konto-Check, kein Write]';

  -- (R2) replace_transfer=true ohne Datum/Rate/Konto: Ziel-Rate fuehrt ihn fort (Konto, Tag 1, erster Termin = sein
  --      naechster), Rate = sein Monatsbetrag, Datum daraus; er hat nie gegolten und keine Buchung -> geloescht.
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr Ziel1__','target_amount',3000,
           'reserve_account_id',v_pot1,'replace_transfer','true'));
  SELECT * INTO v_rp FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'monthly_rate')::numeric <> 150
     OR (v_r->>'replaced_transfer_id')::int IS DISTINCT FROM v_old
     OR v_rp.account_id <> v_from OR v_rp.target_account_id <> v_pot1 OR v_rp.amount <> -150
     OR v_rp.schedule_day_of_month IS DISTINCT FROM 1::smallint OR v_rp.first_payment_date <> v_next1
     OR (v_r->>'target_date')::date <> (v_next1 + interval '19 months')::date   -- 20 Raten, Zieldatum = Tag der 20. Rate
     OR EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id = v_old)
     OR NOT (v_r->'card_lines' @> '[{"value":"finance.note.goal_replaces_transfer"}]'::jsonb) THEN
    RAISE EXCEPTION 'FAIL create [R2 replace]: % rp=%', v_r, row_to_json(v_rp); END IF;
  RAISE NOTICE 'PASS create [R2: replace -> gleiches Konto/Tag/erster Termin, Rate = Dauerauftrag, Alt geloescht]';

  -- (R3) laufender Dauerauftrag (Start in der Vergangenheit) + Datum genannt: er endet am naechsten Termin (bleibt als
  --      Historie), die Rate bleibt sein Betrag, die Karte zeigt die noetige Rate.
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_interval, schedule_unit,
         schedule_day_of_month, first_payment_date, valid_from, status)
  VALUES ('__sgr_uebertrag2__', v_from, v_pot2, -100, 1, 'month', 1,
          (date_trunc('month', current_date) - interval '2 months')::date,
          (date_trunc('month', current_date) - interval '2 months')::date, 'active') RETURNING id INTO v_old;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr Ziel2__','target_amount',6000,
           'target_date',(v_next1 + interval '24 months')::date::text,'reserve_account_id',v_pot2,'replace_transfer','true'));
  SELECT * INTO v_rp FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int;
  v_due := v_rp.first_payment_date;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_rp.amount <> -100 OR v_rp.schedule_day_of_month IS DISTINCT FROM 1::smallint
     OR EXTRACT(DAY FROM v_due) <> 1 OR v_due < current_date
     OR (SELECT valid_to FROM finance.recurring_payments WHERE id = v_old) IS DISTINCT FROM v_due
     OR (SELECT status FROM finance.recurring_payments WHERE id = v_old) IS DISTINCT FROM 'active'
     OR NOT (v_r->'card_lines' @> '[{"value":"finance.note.goal_transfer_rate"}]'::jsonb) THEN
    RAISE EXCEPTION 'FAIL create [R3 laufender Dauerauftrag]: % rp=%', v_r, row_to_json(v_rp); END IF;
  -- noch nicht gebuchte, ueberfaellige Termine des alten Dauerauftrags bleiben offen
  IF NOT EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(current_date) o
                 WHERE o.recurring_payment_id = v_old AND o.due_date < v_due) THEN
    RAISE EXCEPTION 'FAIL create [R3 offene Termine]: ueberfaellige Termine des alten Dauerauftrags verschwunden'; END IF;
  RAISE NOTICE 'PASS create [R3: laufender Dauerauftrag endet am ersten Ziel-Termin, offene Termine bleiben, Rate = sein Betrag]';

  -- (R4) replace_transfer=false -> zusaetzliche Rate, der Dauerauftrag bleibt unberuehrt
  v_r := finance.fn_create_recurring_transfer(jsonb_build_object('name','__sgr_uebertrag3__','from_account_id',v_from,
           'to_account_id',v_pot3,'amount',80,'schedule_unit','month','schedule_day_of_month',5,'first_payment_date',v_next1 + 4));
  v_old := (v_r->>'recurring_payment_id')::int;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr Ziel3__','target_amount',2000,
           'monthly_savings_rate',50,'account_id',v_from2,'reserve_account_id',v_pot3,'replace_transfer','false'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'monthly_rate')::numeric <> 50
     OR (SELECT valid_to FROM finance.recurring_payments WHERE id = v_old) IS NOT NULL
     OR (SELECT status FROM finance.recurring_payments WHERE id = v_old) IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL create [R4 zusaetzlich]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [R4: replace_transfer=false -> zusaetzliche Rate, Dauerauftrag unberuehrt]';

  -- (R5) quartalsweiser Dauerauftrag -> nicht fortfuehrbar
  PERFORM finance.fn_create_recurring_transfer(jsonb_build_object('name','__sgr_quartal__','from_account_id',v_from,
           'to_account_id',v_pot4,'amount',300,'schedule_unit','month','schedule_interval',3,'schedule_day_of_month',1,
           'first_payment_date',v_next1));
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr Ziel4__','target_amount',2000,
           'monthly_savings_rate',100,'reserve_account_id',v_pot4,'replace_transfer','true'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'transfer_not_monthly' THEN
    RAISE EXCEPTION 'FAIL create [R5 quartalsweise]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [R5: quartalsweiser Dauerauftrag -> transfer_not_monthly]';

  -- (R6) P2P-Topf mit Dauerauftrag: Guard greift auch dort (Ziel mit Datum, Rest > 0)
  PERFORM finance.fn_create_recurring_transfer(jsonb_build_object('name','__sgr_p2p__','from_account_id',v_from,
           'to_account_id',v_pot5,'amount',40,'schedule_unit','month','schedule_day_of_month',10,'first_payment_date',v_next1 + 9));
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr Ziel5__','target_amount',500,
           'target_date',(v_next1 + 300)::text,'reserve_account_id',v_pot5));
  IF v_r->>'code' IS DISTINCT FROM 'existing_transfer' THEN
    RAISE EXCEPTION 'FAIL create [R6 Guard p2p-Topf]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [R6: Guard auch auf einem P2P-Topf]';

  -- (P1) Kinder-Depot: zwei Sparplaene als Liste, Startbestand, ohne Datum/Rate -> Datum aus der Summe (50 + 30)
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
    VALUES ('__sgr_depot__', 'stocks_depot', 'EUR', 'active', v_from) RETURNING id INTO v_depot;
  SELECT (finance.fn_create_savings_plan(jsonb_build_object('name','__sgr_plan_a__','depot_name','__sgr_depot__',
    'isin','IE00B4L5Y983','symbol','IWDA','security_name','Beispiel World','amount',50,'schedule_unit','month',
    'first_payment_date',v_next1 + 14))->>'savings_plan_id')::int INTO v_p1;
  SELECT (finance.fn_create_savings_plan(jsonb_build_object('name','__sgr_plan_b__','depot_name','__sgr_depot__',
    'isin','IE00B5BMR087','symbol','CSPX','security_name','Beispiel S&P','amount',30,'schedule_unit','month',
    'first_payment_date',v_next1 + 14))->>'savings_plan_id')::int INTO v_p2;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr Kinderdepot__','target_amount',9000,
           'reserve_account_id',v_depot,'already_saved',1000,'savings_plan','__sgr_plan_a__, __sgr_plan_b__, __sgr_plan_a__'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_r->>'recurring_payment_id' IS NOT NULL
     OR jsonb_array_length(v_r->'savings_plan_ids') <> 2 OR (v_r->>'plan_monthly_amount')::numeric <> 80
     OR (v_r->>'current_amount')::numeric <> 1000
     OR (v_r->>'target_date')::date <> (core.fn_today() + interval '99 months')::date   -- 100 Raten ab heute, Zieldatum = 100. Rate
     OR (SELECT count(*) FROM finance.savings_plans WHERE savings_goal_id = (v_r->>'goal_id')::int) <> 2
     OR v_r->'card_lines' @> '[{"value":"finance.note.goal_plan_rate"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL create [P1 zwei Plaene]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [P1: zwei Plaene (dedupliziert) verknuepft, Datum aus 80/Monat, kein Vergleichshinweis]';

  -- (P2) Name mit Komma bleibt ein Name; pausierter Plan zaehlt nicht zum Monatsbetrag
  SELECT (finance.fn_create_savings_plan(jsonb_build_object('name','__sgr Plan, mit Komma__','depot_name','__sgr_depot__',
    'isin','IE00B3RBWM25','symbol','VWCE','security_name','Beispiel All-World','amount',40,'schedule_unit','month',
    'first_payment_date',v_next1 + 14))->>'savings_plan_id')::int INTO v_pk;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr Komma__','target_amount',4000,
           'reserve_account_id',v_depot,'savings_plan','__sgr Plan, mit Komma__'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'savings_plan_id')::int IS DISTINCT FROM v_pk
     OR (v_r->>'plan_monthly_amount')::numeric <> 40 THEN
    RAISE EXCEPTION 'FAIL create [P2 Name mit Komma]: %', v_r; END IF;
  SELECT (finance.fn_create_savings_plan(jsonb_build_object('name','__sgr_plan_c__','depot_name','__sgr_depot__',
    'isin','IE00BK5BQT80','symbol','VWRA','security_name','Beispiel Acc','amount',25,'schedule_unit','month',
    'first_payment_date',v_next1 + 14))->>'savings_plan_id')::int INTO v_p3;
  SELECT (finance.fn_create_savings_plan(jsonb_build_object('name','__sgr_plan_d__','depot_name','__sgr_depot__',
    'isin','IE00BFY0GT14','symbol','SPPW','security_name','Beispiel Swap','amount',60,'schedule_unit','month',
    'first_payment_date',v_next1 + 14))->>'savings_plan_id')::int INTO v_p4;
  PERFORM finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name','__sgr_plan_c__','status','paused'));
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr Pausiert__','target_amount',6000,
           'reserve_account_id',v_depot,'savings_plan','__sgr_plan_c__,__sgr_plan_d__'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'plan_monthly_amount')::numeric <> 60
     OR jsonb_array_length(v_r->'savings_plan_ids') <> 2 THEN
    RAISE EXCEPTION 'FAIL create [P2 pausiert]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [P2: Name mit Komma = ein Plan; pausierter Plan zaehlt nicht zum Monatsbetrag]';

  -- (P3) Plan mit Fremdwaehrungs-Verrechnungskonto ohne Kurs -> ok:false (faellt nie still aus der Summe)
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('NOK', 2) ON CONFLICT (code) DO NOTHING;
  DELETE FROM finance.fx_rates WHERE quote_currency = 'NOK' OR base_currency = 'NOK';
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__sgr_nok_cash__', 'cash', 'NOK', 'active');
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
    VALUES ('__sgr_nok_depot__', 'stocks_depot', 'NOK', 'active', (SELECT id FROM finance.accounts WHERE name = '__sgr_nok_cash__'));
  PERFORM finance.fn_create_savings_plan(jsonb_build_object('name','__sgr_plan_nok__','depot_name','__sgr_nok_depot__',
    'isin','NO0010096985','symbol','EQNR','security_name','Beispiel NOK','amount',500,'schedule_unit','month',
    'first_payment_date',v_next1 + 14));
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgr NOK__','target_amount',3000,
           'reserve_account_id',(SELECT id FROM finance.accounts WHERE name = '__sgr_nok_depot__'),'savings_plan','__sgr_plan_nok__'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT ILIKE '%exchange rate%' THEN
    RAISE EXCEPTION 'FAIL create [P3 Plan ohne Kurs]: %', v_r; END IF;
  RAISE NOTICE 'PASS create [P3: Sparplan ohne Wechselkurs -> ok:false statt still aus der Summe]';
END $$;

-- ---------- Sparziel-Rate mit spaeter eroeffnetem Topf: valid_from ueber beide Konten ----------
DO $$
DECLARE
  T DATE := core.fn_today();
  v_giro INT; v_pot INT; v_r JSONB; v_vf DATE;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__sgo_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_pot  := (finance.fn_create_account(jsonb_build_object('name','__sgo_pot__','account_type','cash','currency','EUR','opening_balance',300,'opening_balance_date',(T-5)::text))->>'account_id')::int;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__sgo_goal__','target_amount',5000,'target_date',(T+700)::text,
           'account_id',v_giro,'reserve_account_id',v_pot,'schedule_day_of_month',1,'first_payment_date',(T-40)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP goal: %', v_r; END IF;
  SELECT valid_from INTO v_vf FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int;
  IF v_vf IS DISTINCT FROM T - 4 THEN RAISE EXCEPTION 'FAIL create [Rate ab Topf-Stichtag+1]: valid_from %', v_vf; END IF;
  RAISE NOTICE 'PASS create [Rate zaehlt erst nach dem Startbetrag des Topfs]';
END $$;

-- ---------- Rate in EUR: Abbuchungskonto in Fremdwaehrung wird abgelehnt; Termine vor dem genannten Kontostand zaehlen nicht ----------
DO $$
DECLARE
  T DATE := core.fn_today();
  m DATE := date_trunc('month', core.fn_today())::date;
  v_chf INT; v_giro INT; v_pot INT; v_r JSONB; v_n INT; v_rate NUMERIC; v_g INT; v_goals INT; v_rps INT;
BEGIN
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('CHF', 2) ON CONFLICT (code) DO NOTHING;
  INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of) VALUES ('EUR', 'CHF', 0.80, T) ON CONFLICT DO NOTHING;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__srq_chf__', 'cash', 'CHF', 'active') RETURNING id INTO v_chf;
  v_giro := (finance.fn_create_account(jsonb_build_object('name','__srq_giro__','account_type','cash','opening_balance',9000,'opening_balance_date',T))->>'account_id')::int;
  v_pot  := (finance.fn_create_account(jsonb_build_object('name','__srq_pot__','account_type','cash','opening_balance',3000,'opening_balance_date',T))->>'account_id')::int;
  SELECT count(*) INTO v_goals FROM finance.savings_goals;
  SELECT count(*) INTO v_rps FROM finance.recurring_payments;

  -- W1 Rate von einem CHF-Konto: 200 EUR stuenden dort als 200 CHF
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__srq_w1__','target_amount',2400,'target_date',(m + interval '12 months')::date,
           'account_id',v_chf,'reserve_account_id',v_pot));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'rate_currency' THEN RAISE EXCEPTION 'FAIL create [W1 CHF-Konto]: %', v_r; END IF;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__srq_w1b__','kind','emergency_reserve','target_amount',2400,'monthly_savings_rate',100,
           'account_id',v_chf,'reserve_account_id',v_pot));
  IF v_r->>'code' IS DISTINCT FROM 'rate_currency' THEN RAISE EXCEPTION 'FAIL create [W1 Notreserve]: %', v_r; END IF;
  IF (SELECT count(*) FROM finance.savings_goals) <> v_goals OR (SELECT count(*) FROM finance.recurring_payments) <> v_rps THEN
    RAISE EXCEPTION 'FAIL create [W1 schreibt nichts]'; END IF;
  -- W2 ohne eigene Rate (gedeckt) stoert die Waehrung des Abbuchungskontos nicht
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__srq_w2__','target_amount',100,'already_saved',100,'target_date',(m + interval '12 months')::date,
           'account_id',v_chf,'reserve_account_id',v_pot));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL create [W2 gedeckt]: %', v_r; END IF;

  -- W3 erste Rate vor 5 Monaten, Kontostand von heute: geteilt wird durch die Termine, die noch kommen (nicht durch alle seit damals)
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__srq_w3__','target_amount',2000,'target_date',(m + interval '10 months')::date,
           'account_id',v_giro,'reserve_account_id',v_pot,'first_payment_date',(m - interval '5 months')::date));
  v_g := (v_r->>'goal_id')::int; v_rate := (v_r->>'monthly_rate')::numeric;
  SELECT count(*) INTO v_n FROM finance.fn_upcoming_payments(T, (m + interval '10 months')::date) u WHERE u.recurring_payment_id = (v_r->>'recurring_payment_id')::int;
  IF v_n NOT IN (10, 11) OR v_rate IS DISTINCT FROM CEIL(2000.0 / v_n * 100) / 100 OR (v_r->>'months')::int IS DISTINCT FROM v_n THEN
    RAISE EXCEPTION 'FAIL create [W3 kommende Termine]: % Termine, %', v_n, v_r - 'card_lines'; END IF;
  -- 1 EUR mehr Ziel aendert die Rate um 1 EUR / Termine, sie springt nicht
  v_r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_g, 'target_amount', 2001));
  IF abs((v_r->>'new_monthly_rate')::numeric - v_rate) > 0.11 THEN RAISE EXCEPTION 'FAIL create [W3 1 EUR mehr]: % statt etwa %', v_r->>'new_monthly_rate', v_rate; END IF;
  -- W4 andere Richtung: 200 im Monat genannt -> das Datum liegt am 10. kommenden Termin
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name','__srq_w4__','target_amount',2000,'monthly_savings_rate',200,
           'account_id',v_giro,'reserve_account_id',v_pot,'first_payment_date',(m - interval '5 months')::date));
  SELECT count(*) INTO v_n FROM finance.fn_upcoming_payments(T, (v_r->>'target_date')::date) u WHERE u.recurring_payment_id = (v_r->>'recurring_payment_id')::int;
  IF v_n <> 10 OR (v_r->>'months')::int IS DISTINCT FROM 10 THEN RAISE EXCEPTION 'FAIL create [W4 Datum aus Rate]: % Termine, %', v_n, v_r - 'card_lines'; END IF;
  RAISE NOTICE 'PASS create [Rate in EUR, nur kommende Termine]';
END $$;

ROLLBACK;
