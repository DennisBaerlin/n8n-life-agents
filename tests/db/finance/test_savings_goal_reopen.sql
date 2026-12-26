-- tests/db/finance/test_savings_goal_reopen.sql
-- Abbrechen und wieder oeffnen (fn_close_savings_goal -> fn_set_savings_goal status active): das Ziel bekommt sein Geld
-- zurueck, gebuchtes wie zugeordnetes, aber nie mehr, als auf dem Konto noch frei ist; kein Betrag zaehlt doppelt.
BEGIN;
CREATE OR REPLACE FUNCTION pg_temp.acct(p_name text, p_bal numeric) RETURNS int LANGUAGE sql AS $$
  SELECT (finance.fn_create_account(jsonb_build_object('name', p_name, 'account_type', 'cash') || CASE WHEN p_bal IS NULL THEN '{}'::jsonb
          ELSE jsonb_build_object('opening_balance', p_bal, 'opening_balance_date', core.fn_today() - 60) END)->>'account_id')::int $$;
CREATE OR REPLACE FUNCTION pg_temp.ok(p_what text, p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN IF (p->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [%]: %', p_what, p; END IF; RETURN p; END $$;
CREATE OR REPLACE FUNCTION pg_temp.goal(p_name text, p_target numeric, p_giro int, p_pot int, p_saved numeric) RETURNS int LANGUAGE sql AS $$
  SELECT (pg_temp.ok('goal ' || p_name, finance.fn_create_savings_goal(jsonb_build_object('name', p_name, 'target_amount', p_target,
          'target_date', (date_trunc('month', core.fn_today()) + interval '13 months')::date, 'schedule_day_of_month', 1,
          'account_id', p_giro, 'reserve_account_id', p_pot, 'already_saved', p_saved)))->>'goal_id')::int $$;
CREATE OR REPLACE FUNCTION pg_temp.move(p_goal int, p_dir text, p_from int, p_to int, p_amt numeric) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.ok(p_dir, finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', p_goal, 'direction', p_dir,
          'from_account_id', p_from, 'to_account_id', p_to, 'amount', p_amt))) $$;
CREATE OR REPLACE FUNCTION pg_temp.cancel(p_name text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.ok('cancel', finance.fn_close_savings_goal(jsonb_build_object('savings_goal_name', p_name))) $$;
CREATE OR REPLACE FUNCTION pg_temp.reopen(p_goal int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT pg_temp.ok('reopen', finance.fn_set_savings_goal(jsonb_build_object('goal_id', p_goal, 'status', 'active'))) $$;
CREATE OR REPLACE FUNCTION pg_temp.cur(p_goal int) RETURNS numeric LANGUAGE sql AS $$
  SELECT round(COALESCE((SELECT current_amount FROM finance.savings_goal_progress WHERE id = p_goal), 0), 2) $$;

-- ===== W1 ohne anderen Anspruch: der volle Betrag, W2 mit: nur das freie Geld =====
DO $$
DECLARE v_giro INT := pg_temp.acct('__sgw_giro__', 9000); v_pot INT; v_g INT; v_h INT; r JSONB; v_rate NUMERIC;
BEGIN
  v_pot := pg_temp.acct('__sgw_pot__', 2650);
  v_g := pg_temp.goal('__sgw_a__', 6000, v_giro, v_pot, 2400);
  PERFORM pg_temp.move(v_g, 'deposit', v_giro, v_pot, 150);
  PERFORM pg_temp.cancel('__sgw_a__');
  IF (SELECT count(*) FROM finance.savings_goal_reserve_entries e JOIN finance.transactions t ON t.id = e.source_tx_id
       WHERE e.savings_goal_id = v_g AND e.kind = 'manual' AND e.account_id = v_pot AND e.delta_native = 150 AND e.currency = 'EUR'
         AND e.value_date = t.transaction_date AND t.amount = 150) <> 1 THEN
    RAISE EXCEPTION 'FAIL reopen [W1 je geloester Buchung eine Zeile]'; END IF;
  r := pg_temp.reopen(v_g);
  IF pg_temp.cur(v_g) <> 2550 OR finance.fn_account_free_balance(v_pot) <> 250 THEN
    RAISE EXCEPTION 'FAIL reopen [W1 voller Betrag]: % frei % / %', pg_temp.cur(v_g), finance.fn_account_free_balance(v_pot), r; END IF;
  IF r->'card_lines' @> '[{"value":"finance.note.goal_reopen_reduced"}]' OR r ? 'reopened_amount' THEN RAISE EXCEPTION 'FAIL reopen [W1 ohne Hinweis]: %', r; END IF;

  -- W2 dazwischen 1.800 fuer ein anderes Ziel: 2.800 - 1.800 = 1.000 sind noch frei
  PERFORM pg_temp.cancel('__sgw_a__');
  v_h := pg_temp.goal('__sgw_b__', 5000, v_giro, v_pot, 1800);
  r := pg_temp.reopen(v_g);
  IF pg_temp.cur(v_g) <> 1000 OR finance.fn_account_free_balance(v_pot) <> 0 THEN
    RAISE EXCEPTION 'FAIL reopen [W2 nur das Freie]: % frei % / %', pg_temp.cur(v_g), finance.fn_account_free_balance(v_pot), r; END IF;
  IF (r->>'reopened_amount')::numeric IS DISTINCT FROM 1000 OR (r->>'previous_amount')::numeric IS DISTINCT FROM 2550
     OR NOT r->'card_lines' @> '[{"kind":"note","value":"finance.note.goal_reopen_reduced"}]' THEN RAISE EXCEPTION 'FAIL reopen [W2 Karte nennt es]: %', r; END IF;
  -- die Rate bleibt, die noetige steht dabei: (6000 - 1000) / 13 Termine bzw. 14 am Monatsersten
  SELECT abs(rp.amount) INTO v_rate FROM finance.savings_goals g JOIN finance.recurring_payments rp ON rp.id = g.recurring_payment_id WHERE g.id = v_g;
  IF v_rate IS DISTINCT FROM CEIL(3600.0 / (13 + (extract(day FROM core.fn_today()) = 1)::int) * 100) / 100
     OR (r->>'required_monthly_rate')::numeric IS DISTINCT FROM CEIL(5000.0 / (13 + (extract(day FROM core.fn_today()) = 1)::int) * 100) / 100
     OR r->>'new_monthly_rate' IS NOT NULL OR NOT r->'card_lines' @> '[{"value":"finance.note.goal_rate_short"}]' THEN
    RAISE EXCEPTION 'FAIL reopen [W2 Rate bleibt %, noetige genannt]: %', v_rate, r; END IF;
  RAISE NOTICE 'PASS reopen [W1 voll, W2 gekuerzt auf das Freie]';

  -- W3 mit neuem Zielbetrag im selben Aufruf rechnet die Rate auf dem gekuerzten Stand
  PERFORM pg_temp.cancel('__sgw_a__');
  PERFORM pg_temp.move(v_h, 'deposit', v_giro, v_pot, 10);
  PERFORM pg_temp.ok('mehr fuer b', finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_h, 'account_id', v_pot, 'amount', 2110)));
  r := pg_temp.ok('reopen + Ziel', finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_g, 'status', 'active', 'target_amount', 5000)));
  IF pg_temp.cur(v_g) <> 700 OR (r->>'new_monthly_rate')::numeric IS DISTINCT FROM CEIL(4300.0 / (13 + (extract(day FROM core.fn_today()) = 1)::int) * 100) / 100 THEN
    RAISE EXCEPTION 'FAIL reopen [W3 Rate auf dem gekuerzten Stand]: % / %', pg_temp.cur(v_g), r; END IF;
  -- W4 ein laufendes Ziel noch einmal auf aktiv setzen aendert nichts, auch wenn das Konto inzwischen knapp ist
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_pot, -500, core.fn_today(), 'other');
  r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_g, 'status', 'active'));
  IF pg_temp.cur(v_g) <> 700 THEN RAISE EXCEPTION 'FAIL reopen [W4 schon aktiv]: % / %', pg_temp.cur(v_g), r; END IF;
  -- W5 Konto unter den Zuordnungen: 0 statt eines negativen Betrags
  PERFORM pg_temp.cancel('__sgw_a__');
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_pot, -900, core.fn_today(), 'other');
  r := pg_temp.reopen(v_g);
  IF pg_temp.cur(v_g) <> 0 THEN RAISE EXCEPTION 'FAIL reopen [W5 nichts frei]: %', pg_temp.cur(v_g); END IF;
  RAISE NOTICE 'PASS reopen [W3 mit neuem Ziel, W4 schon aktiv, W5 nichts frei]';
END $$;

-- ===== S1 abbrechen, oeffnen, Buchung stornieren: der Betrag geht mit; S2 Ein- und Auszahlung gleicher Hoehe =====
DO $$
DECLARE v_giro INT := pg_temp.acct('__sgs_giro__', 9000); v_pot INT := pg_temp.acct('__sgs_pot__', 1000); v_g INT; v_tx INT; v_tx2 INT; r JSONB;
BEGIN
  v_g := pg_temp.goal('__sgs_a__', 6000, v_giro, v_pot, 400);
  v_tx := (pg_temp.move(v_g, 'deposit', v_giro, v_pot, 150)->>'credit_tx_id')::int;
  PERFORM pg_temp.cancel('__sgs_a__'); PERFORM pg_temp.reopen(v_g);
  PERFORM pg_temp.ok('void', finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)));
  IF pg_temp.cur(v_g) <> 400 THEN RAISE EXCEPTION 'FAIL void nach reopen [S1]: % statt 400', pg_temp.cur(v_g); END IF;
  -- Storno waehrend das Ziel abgebrochen ist, danach oeffnen
  v_tx := (pg_temp.move(v_g, 'deposit', v_giro, v_pot, 70)->>'credit_tx_id')::int;
  PERFORM pg_temp.cancel('__sgs_a__');
  PERFORM pg_temp.ok('void', finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)));
  PERFORM pg_temp.reopen(v_g);
  IF pg_temp.cur(v_g) <> 400 THEN RAISE EXCEPTION 'FAIL void vor reopen [S1b]: % statt 400', pg_temp.cur(v_g); END IF;

  -- S2: 100 hin, 100 zurueck (Netto 0), abbrechen; die Einzahlung ist trotzdem stornierbar, der Anteil wird nie negativ
  v_g := pg_temp.goal('__sgs_b__', 6000, v_giro, v_pot, 0);
  v_tx  := (pg_temp.move(v_g, 'deposit', v_giro, v_pot, 100)->>'credit_tx_id')::int;
  v_tx2 := (pg_temp.move(v_g, 'withdrawal', v_pot, v_giro, 100)->>'debit_tx_id')::int;
  PERFORM pg_temp.cancel('__sgs_b__');
  IF (SELECT count(*) FROM finance.savings_goal_reserve_entries WHERE savings_goal_id = v_g AND source_tx_id IN (v_tx, v_tx2)) <> 2 THEN
    RAISE EXCEPTION 'FAIL cancel [S2 zwei Zeilen trotz Netto 0]'; END IF;
  PERFORM pg_temp.ok('void', finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)));
  r := pg_temp.reopen(v_g);
  IF pg_temp.cur(v_g) <> 0 THEN RAISE EXCEPTION 'FAIL reopen [S2 negativer Rest]: %', pg_temp.cur(v_g); END IF;
  IF r->'card_lines' @> '[{"value":"finance.note.goal_reopen_reduced"}]' THEN RAISE EXCEPTION 'FAIL reopen [S2 nichts gekuerzt]: %', r; END IF;
  RAISE NOTICE 'PASS void [S1 geht mit, S2 gleiche Hoehe]';
END $$;

-- ===== D1 zweiter Abbruch loescht nichts; D2 erwarteter Stand zaehlt die alten Raten nicht noch einmal =====
DO $$
DECLARE v_giro INT := pg_temp.acct('__sgd_giro__', NULL); v_pot INT := pg_temp.acct('__sgd_pot__', NULL); v_g INT; v_rp INT; r JSONB; d DATE; v_n INT := 0; v_exp NUMERIC;
        m DATE := date_trunc('month', core.fn_today())::date;
BEGIN
  v_g := pg_temp.goal('__sgd_a__', 6000, v_giro, v_pot, 0);
  PERFORM pg_temp.move(v_g, 'deposit', v_giro, v_pot, 90);
  r := pg_temp.cancel('__sgd_a__');
  IF r->>'action' <> 'closed' OR (r->>'tx_count')::int <> 1 THEN RAISE EXCEPTION 'FAIL cancel [D1 erster]: %', r; END IF;
  PERFORM pg_temp.reopen(v_g);
  r := pg_temp.cancel('__sgd_a__');
  IF r->>'action' <> 'closed' OR (r->>'tx_count')::int <> 1 OR NOT EXISTS (SELECT 1 FROM finance.savings_goals WHERE id = v_g) THEN
    RAISE EXCEPTION 'FAIL cancel [D1 zweiter loescht nicht]: %', r; END IF;
  PERFORM pg_temp.reopen(v_g);
  IF pg_temp.cur(v_g) <> 90 THEN RAISE EXCEPTION 'FAIL reopen [D1 nach dem zweiten]: %', pg_temp.cur(v_g); END IF;

  -- D2: 6 Raten zu 150, dann 2 zu 200 = 1.300 gebucht; nach Abbruch + Oeffnen ist der Soll-Stand 1.300, nicht mehr
  v_g := (pg_temp.ok('goal', finance.fn_create_savings_goal(jsonb_build_object('name', '__sgd_b__', 'target_amount', 3600, 'monthly_savings_rate', 150,
          'account_id', v_giro, 'reserve_account_id', v_pot, 'first_payment_date', (m - interval '8 months')::date)))->>'goal_id')::int;
  UPDATE finance.savings_goals SET created_at = m - interval '9 months' WHERE id = v_g;
  SELECT recurring_payment_id INTO v_rp FROM finance.savings_goals WHERE id = v_g;
  UPDATE finance.recurring_payments SET valid_to = (m - interval '2 months')::date WHERE id = v_rp;
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, first_payment_date, valid_from, predecessor_id)
    SELECT name, account_id, target_account_id, -200, 'month', first_payment_date, (m - interval '2 months')::date, id FROM finance.recurring_payments WHERE id = v_rp RETURNING id INTO v_rp;
  UPDATE finance.savings_goals SET recurring_payment_id = v_rp WHERE id = v_g;
  FOR d IN SELECT (m - make_interval(months => k))::date FROM generate_series(1, 8) k LOOP
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, savings_goal_id, group_id)
      SELECT v_pot, abs(rp.amount), d, 'transfer', rp.id, d, v_g, gen_random_uuid() FROM finance.recurring_payments rp
       WHERE rp.id IN (SELECT finance.fn_recurring_lineage(v_rp)) AND rp.valid_from <= d AND (rp.valid_to IS NULL OR rp.valid_to > d);
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n <> 1 THEN RAISE EXCEPTION 'SETUP FAIL [D2 Rate %]: %', d, v_n; END IF;
  END LOOP;
  IF pg_temp.cur(v_g) <> 1300 THEN RAISE EXCEPTION 'SETUP FAIL [D2]: %', pg_temp.cur(v_g); END IF;
  PERFORM pg_temp.cancel('__sgd_b__');
  IF EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp)) AND status = 'active') THEN
    RAISE EXCEPTION 'FAIL cancel [D2 kein Glied bleibt aktiv]'; END IF;
  PERFORM pg_temp.reopen(v_g);
  v_exp := finance.fn_savings_goal_expected(v_g);
  IF pg_temp.cur(v_g) <> 1300 OR v_exp IS DISTINCT FROM 1300 THEN RAISE EXCEPTION 'FAIL reopen [D2 Soll-Stand]: Stand %, erwartet %', pg_temp.cur(v_g), v_exp; END IF;
  RAISE NOTICE 'PASS cancel [D1 zweiter Abbruch, D2 Soll-Stand ohne Doppelzaehlung]';
END $$;

-- ===== K1 Topf inzwischen geschlossen: dort liegt nichts mehr =====
DO $$
DECLARE v_giro INT := pg_temp.acct('__sgk_giro__', 5000); v_pot INT := pg_temp.acct('__sgk_pot__', NULL); v_g INT;
BEGIN
  v_g := pg_temp.goal('__sgk_a__', 6000, v_giro, v_pot, 0);
  PERFORM pg_temp.move(v_g, 'deposit', v_giro, v_pot, 200);
  PERFORM pg_temp.cancel('__sgk_a__');
  UPDATE finance.accounts SET status = 'closed' WHERE id = v_pot;
  PERFORM pg_temp.reopen(v_g);
  IF pg_temp.cur(v_g) <> 0 THEN RAISE EXCEPTION 'FAIL reopen [K1 geschlossenes Konto]: %', pg_temp.cur(v_g); END IF;
  RAISE NOTICE 'PASS reopen [K1 geschlossenes Konto]';
END $$;

-- ===== P1 echt Gespartes zaehlt nach dem Oeffnen weiter zum Spartempo, P2 Storno nimmt es aus Tempo und Soll-Stand =====
DO $$
DECLARE v_giro INT := pg_temp.acct('__sgp_giro__', 9000); v_pot INT := pg_temp.acct('__sgp_pot__', 1000); v_g INT; v_tx INT; a RECORD; b RECORD; v_mon NUMERIC; v_exp NUMERIC;
BEGIN
  v_g := pg_temp.goal('__sgp_a__', 6000, v_giro, v_pot, 1000);
  UPDATE finance.savings_goals SET created_at = core.fn_today() - 300 WHERE id = v_g;
  v_mon := (current_date - (core.fn_today() - 300))::numeric / finance.fn_days_per_month();
  v_tx := (pg_temp.move(v_g, 'deposit', v_giro, v_pot, 100)->>'credit_tx_id')::int;
  PERFORM pg_temp.move(v_g, 'deposit', v_giro, v_pot, 200);
  SELECT observed_monthly_rate AS tempo, earmarked_amount AS hand INTO a FROM finance.savings_goal_progress WHERE id = v_g;
  IF a.tempo IS DISTINCT FROM round(300 / v_mon, 2) OR a.hand <> 1000 THEN RAISE EXCEPTION 'SETUP FAIL [P1]: %', a; END IF;
  PERFORM pg_temp.cancel('__sgp_a__'); PERFORM pg_temp.reopen(v_g);
  SELECT observed_monthly_rate AS tempo, earmarked_amount AS hand INTO b FROM finance.savings_goal_progress WHERE id = v_g;
  IF b IS DISTINCT FROM a THEN RAISE EXCEPTION 'FAIL reopen [P1 Spartempo bleibt]: % statt %', b, a; END IF;
  v_exp := finance.fn_savings_goal_expected(v_g);
  PERFORM pg_temp.ok('void', finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)));
  SELECT observed_monthly_rate AS tempo, earmarked_amount AS hand INTO b FROM finance.savings_goal_progress WHERE id = v_g;
  IF b.tempo IS DISTINCT FROM round(200 / v_mon, 2) OR b.hand <> 1000 THEN RAISE EXCEPTION 'FAIL reopen [P2 Tempo nach Storno]: % (vorher %)', b, a; END IF;
  IF finance.fn_savings_goal_expected(v_g) IS DISTINCT FROM v_exp - 100 THEN
    RAISE EXCEPTION 'FAIL reopen [P2 Soll-Stand nach Storno]: % statt %', finance.fn_savings_goal_expected(v_g), v_exp - 100; END IF;
  RAISE NOTICE 'PASS reopen [P1 Spartempo, P2 nach Storno]';
END $$;

-- ===== R1 Storno, wenn das Geld inzwischen einem anderen Ziel zugeordnet ist: der Grund nennt einen Weg, der bis zum Ende geht =====
DO $$
DECLARE v_giro INT := pg_temp.acct('__sgr_giro__', 9000); v_pot INT := pg_temp.acct('__sgr_pot__', 1000); v_g INT; v_h INT; v_k INT; v_tx INT; r JSONB;
BEGIN
  v_g  := pg_temp.goal('__sgr_a__', 6000, v_giro, v_pot, 0);
  v_tx := (pg_temp.move(v_g, 'deposit', v_giro, v_pot, 150)->>'credit_tx_id')::int;
  PERFORM pg_temp.cancel('__sgr_a__');
  v_h := pg_temp.goal('__sgr_b__', 5000, v_giro, v_pot, 1040);
  v_k := pg_temp.goal('__sgr_c__', 5000, v_giro, v_pot, 60);
  PERFORM pg_temp.reopen(v_g);
  IF pg_temp.cur(v_g) <> 50 THEN RAISE EXCEPTION 'SETUP FAIL [R1]: %', pg_temp.cur(v_g); END IF;
  r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT LIKE '%lower%"\_\_sgr\_b\_\_"%to 940.00%"\_\_sgr\_a\_\_"%to 150.00%' THEN RAISE EXCEPTION 'FAIL void [R1 Weg im Grund]: %', r; END IF;
  -- genau der genannte Weg: ohne den ersten Schritt scheitert der zweite
  IF (finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_g, 'account_id', v_pot, 'amount', 150))->>'ok')::boolean THEN RAISE EXCEPTION 'SETUP FAIL [R1 Geld ist frei]'; END IF;
  PERFORM pg_temp.ok('senken', finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_h, 'account_id', v_pot, 'amount', 940)));
  PERFORM pg_temp.ok('anheben', finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_g, 'account_id', v_pot, 'amount', 150)));
  PERFORM pg_temp.ok('void', finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)));
  IF pg_temp.cur(v_g) <> 0 OR pg_temp.cur(v_h) <> 940 OR pg_temp.cur(v_k) <> 60 OR finance.fn_account_free_balance(v_pot) <> 0 THEN
    RAISE EXCEPTION 'FAIL void [R1 am Ende]: % / % / % frei %', pg_temp.cur(v_g), pg_temp.cur(v_h), pg_temp.cur(v_k), finance.fn_account_free_balance(v_pot); END IF;

  -- R2 das Geld ist nur freigegeben, nicht vergeben: kein anderes Ziel im Grund, der eine Schritt genuegt
  v_tx := (pg_temp.move(v_g, 'deposit', v_giro, v_pot, 80)->>'credit_tx_id')::int;
  PERFORM pg_temp.cancel('__sgr_a__'); PERFORM pg_temp.reopen(v_g);
  PERFORM pg_temp.ok('freigeben', finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_g, 'account_id', v_pot, 'amount', 10)));
  r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' LIKE '%lower%' OR r->>'reason' NOT LIKE '%"\_\_sgr\_a\_\_"%to 80.00%' THEN RAISE EXCEPTION 'FAIL void [R2 Weg im Grund]: %', r; END IF;
  PERFORM pg_temp.ok('anheben', finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_g, 'account_id', v_pot, 'amount', 80)));
  PERFORM pg_temp.ok('void', finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)));
  RAISE NOTICE 'PASS void [R1 anderes Ziel zuerst senken, R2 nur freigegeben]';
END $$;
ROLLBACK;
