-- tests/db/finance/test_fn_balance_order_need.sql
-- finance.fn_balance_order_need: was ein Konto ab einem Stichtag regelmaessig braucht (Dauerauftrag zum Ausgleich). Von Hand gerechnet.
--   Die Zahlungen laufen seit 2020 und der Stichtag ist ein Parameter, darum gilt jede Zeile an jedem Tag. Nur der Kredit haengt an der heutigen
--   Restschuld und rechnet relativ zu heute. Aenderungen stehen als fertige Glieder da: fn_set_recurring_payment nimmt keine vergangenen Tage.
-- Werte erfunden.
BEGIN;
INSERT INTO finance.currencies (code, minor_unit) VALUES ('CHF', 2), ('USD', 2) ON CONFLICT (code) DO NOTHING;
CREATE FUNCTION pg_temp.acc(p_name text, p_cur text DEFAULT 'EUR') RETURNS int LANGUAGE sql AS $$
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES (p_name, 'cash', p_cur, 'active') RETURNING id $$;
CREATE FUNCTION pg_temp.pay(p_acc int, p_name text, p_amount numeric, p_dom int DEFAULT 1, p_from date DEFAULT '2020-01-01', p_to date DEFAULT NULL,
                            p_n int DEFAULT 1, p_unit text DEFAULT 'month', p_target int DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int;
BEGIN
  v_id := finance.fn_add_recurring_payment(p_acc, p_amount, p_name, p_n::smallint, p_unit::finance.schedule_unit, CASE WHEN p_unit = 'week' THEN NULL ELSE p_dom END::smallint,
            CASE WHEN p_unit = 'week' THEN p_from ELSE (date_trunc('month', p_from) + make_interval(days => p_dom - 1))::date END, p_from, p_to, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = p_target WHERE id = v_id AND p_target IS NOT NULL;
  RETURN v_id;
END $$;
-- neuer Betrag ab einem Tag: zweites Glied der Kette
CREATE FUNCTION pg_temp.change(p_rp int, p_on date, p_amount numeric) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int; r finance.recurring_payments%ROWTYPE;
BEGIN
  UPDATE finance.recurring_payments SET valid_to = p_on WHERE id = p_rp RETURNING * INTO r;
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_interval, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, predecessor_id)
  VALUES (r.name, r.account_id, r.target_account_id, p_amount, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.first_payment_date, p_on, r.id) RETURNING id INTO v_id;
  PERFORM finance.fn_repoint_recurring_owners(p_rp, v_id);
  RETURN v_id;
END $$;
-- Grundfall 1.465,98 im Monat
CREATE FUNCTION pg_temp.base(p_acc int) RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.pay(p_acc, 'Miete', -1180), pg_temp.pay(p_acc, 'Strom', -96, 5), pg_temp.pay(p_acc, 'Kfz', -1020, 10, '2020-09-01', NULL, 1, 'year'),
         pg_temp.pay(p_acc, 'Sportverein', -39.90, 15), pg_temp.pay(p_acc, 'Internet', -39.10, 20), pg_temp.pay(p_acc, 'Streaming', -14.99, 12),
         pg_temp.pay(p_acc, 'Musik', -10.99, 28) $$;
-- 'Name monat/jahr, ...' in der Reihenfolge der Zeilen
CREATE FUNCTION pg_temp.txt(p jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(COALESCE(e->>'name', e->>'kind') || ' ' || (e->>'monthly') || COALESCE('/' || (e->>'yearly'), ' ab ' || (e->>'from')), ', ' ORDER BY o), '')
    FROM jsonb_array_elements(p) WITH ORDINALITY x(e, o) $$;
CREATE FUNCTION pg_temp.eq(p_case text, p_got anyelement, p_want anyelement) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: % statt %', p_case, p_got, p_want; END IF; END $$;

-- [1] Grundfall, Summen, Alltag
DO $$
DECLARE v_a int := pg_temp.acc('__bon_haus__'); v_g int := pg_temp.acc('__bon_giro__'); r jsonb; v_rp int; v_root int;
BEGIN
  PERFORM pg_temp.base(v_a);
  v_rp := pg_temp.pay(v_g, 'Ausgleich', -1400, 1, '2020-01-01', NULL, 1, 'month', v_a);
  r := finance.fn_balance_order_need(v_a, '2027-02-01');
  PERFORM pg_temp.eq('1 Zeilen', pg_temp.txt(r->'rows'),
    'Miete 1180.00/14160.00, Strom 96.00/1152.00, Kfz 85.00/1020.00, Sportverein 39.90/478.80, Internet 39.10/469.20, Streaming 14.99/179.88, Musik 10.99/131.88');
  PERFORM pg_temp.eq('1 Summen', ARRAY[r->>'outflow', r->>'income', r->>'order_total', r->>'buffer', r->>'need']::numeric[], ARRAY[1465.98, 0, 1400, 50, 1515.98]::numeric[]);
  PERFORM pg_temp.eq('1 Auftrag', pg_temp.txt(r->'orders') || '|' || (r->'orders'->0->>'source_account_id'), 'Ausgleich 1400.00/16800.00|' || v_g);
  PERFORM pg_temp.eq('1 Rest', (r - ARRAY['rows', 'orders', 'outflow', 'income', 'order_total', 'buffer', 'need'])::text,
    jsonb_build_object('ok', true, 'account_id', v_a, 'currency', 'EUR', 'on_date', '2027-02-01', 'incomes', '[]'::jsonb, 'ended', '[]'::jsonb,
                       'everyday_source', 'none', 'everyday_estimate', 0, 'fx_gap', false)::text);
  -- von der Quelle gesehen ist der Auftrag ein Abgang
  r := finance.fn_balance_order_need(v_g, '2027-02-01');
  PERFORM pg_temp.eq('1 Quelle', pg_temp.txt(r->'rows') || '|' || pg_temp.txt(r->'orders'), 'Ausgleich 1400.00/16800.00|');

  -- festgelegter Alltag als letzte Zeile, auch wenn er groesser ist als andere; 0 ist keine Zeile
  UPDATE finance.accounts SET everyday_monthly = 200 WHERE id = v_a;
  r := finance.fn_balance_order_need(v_a, '2027-02-01');
  PERFORM pg_temp.eq('1 Alltag', r->'rows'->-1, '{"kind": "everyday", "rp_id": null, "head_id": null, "name": null, "monthly": 200.00, "yearly": 2400.00}'::jsonb);
  PERFORM pg_temp.eq('1 Alltag Summe', ARRAY[r->>'outflow', r->>'need', r->>'everyday_estimate']::numeric[], ARRAY[1665.98, 1715.98, 0]::numeric[]);
  UPDATE finance.accounts SET everyday_monthly = 0 WHERE id = v_a;
  PERFORM pg_temp.eq('1 Alltag 0', jsonb_array_length(finance.fn_balance_order_need(v_a, '2027-02-01')->'rows'), 7);
  UPDATE finance.accounts SET everyday_monthly = NULL WHERE id = v_a;

  -- geschaetzter Alltag: nur als Zahl daneben. 61 Tage, 601,23 / 61 x 30,4375 = 300,00; einmalige 400 zaehlen nicht
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in, oneoff_threshold, oneoff_out)
  VALUES (v_a, '2026-09-01', '2026-10-31', 0, 0, 'EUR', 1, 0, -50, 0, NULL, 0), (v_a, '2026-11-01', '2026-12-31', 0, 0, 'EUR', 9, 0, -1001.23, 0, 250, -400);
  r := finance.fn_balance_order_need(v_a, '2027-02-01');
  PERFORM pg_temp.eq('1 Schaetzung', ARRAY[r->>'outflow', r->>'need', r->>'everyday_estimate']::numeric[], ARRAY[1465.98, 1515.98, 300.00]::numeric[]);
  PERFORM pg_temp.eq('1 Schaetzung Herkunft', r->>'everyday_source', 'estimate');

  -- Zahlung ueber die Kreditkarte zaehlt wie jede andere
  SELECT id INTO v_root FROM finance.recurring_payments WHERE account_id = v_a AND name = 'Streaming';
  INSERT INTO finance.card_payments (root_id, account_id, status, answered_at) VALUES (v_root, v_a, 'yes', now());
  PERFORM pg_temp.eq('1 Karte', (finance.fn_balance_order_need(v_a, '2027-02-01')->>'outflow')::numeric, 1465.98::numeric);
  PERFORM pg_temp.eq('1 unbekannt', finance.fn_balance_order_need(-1, '2027-02-01')->>'ok', 'false');
  RAISE NOTICE 'PASS [1] Grundfall, Alltag, Karte';
END $$;

-- [2] Rhythmus, Einmaliges, Pause, Eingaenge
DO $$
DECLARE v_a int := pg_temp.acc('__bon_zwei__'); v_rp int; v_in int; r jsonb; v_tax int;
BEGIN
  PERFORM pg_temp.pay(v_a, 'Jahr', -1020, 10, '2020-09-01', NULL, 1, 'year'), pg_temp.pay(v_a, 'Quartal', -90, 10, '2020-03-01', NULL, 3),
          pg_temp.pay(v_a, 'Einmal', -400, 10, '2027-02-10', '2027-02-11', 1, 'year');
  r := finance.fn_balance_order_need(v_a, '2027-02-01');
  PERFORM pg_temp.eq('2 Jahr und Quartal', pg_temp.txt(r->'rows'), 'Jahr 85.00/1020.00, Quartal 30.00/360.00');

  v_rp := pg_temp.pay(v_a, 'Strom', -96, 5); v_in := pg_temp.pay(v_a, 'Gehalt', 300, 27);
  PERFORM pg_temp.pay(v_a, 'Bonus', 3600, 27, '2020-06-01', NULL, 1, 'year'), pg_temp.pay(v_a, 'Elterngeld', 1800, 14, '2026-11-01', '2027-11-01');
  r := finance.fn_balance_order_need(v_a, '2027-02-01');
  PERFORM pg_temp.eq('2 Eingaenge', pg_temp.txt(r->'incomes'), 'Elterngeld 1800.00/21600.00, Gehalt 300.00/3600.00');
  PERFORM pg_temp.eq('2 Bedarf', ARRAY[r->>'outflow', r->>'income', r->>'need']::numeric[], ARRAY[211, 2100, -1839]::numeric[]);
  -- befristet: am 1.10. kommt noch der 14.10., am 15.10. nichts mehr
  PERFORM pg_temp.eq('2 letzter Termin im Fenster', (finance.fn_balance_order_need(v_a, '2027-10-01')->>'income')::numeric, 2100::numeric);
  PERFORM pg_temp.eq('2 nach dem letzten Termin', (finance.fn_balance_order_need(v_a, '2027-10-15')->>'income')::numeric, 300::numeric);
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_rp;
  PERFORM pg_temp.eq('2 Zahlung pausiert', (finance.fn_balance_order_need(v_a, '2027-02-01')->>'outflow')::numeric, 115::numeric);
  PERFORM pg_temp.eq('2 Pause ist kein Ende', finance.fn_balance_order_need(v_a, '2027-02-01', '2027-01-12')->'ended', '[]'::jsonb);
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_in;
  PERFORM pg_temp.eq('2 Eingang pausiert', (finance.fn_balance_order_need(v_a, '2027-02-01')->>'income')::numeric, 1800::numeric);

  -- erwartete Steuererstattung: ihr Tag ist offen
  v_in := pg_temp.pay(v_a, 'Erstattung', 150, 20);
  INSERT INTO finance.tax_assessments (kind, tax_year, assessment_date, assessed_total, paid_total, refunded_total) VALUES ('income_tax', 2026, '2027-01-04', 1000, 1150, 0) RETURNING id INTO v_tax;
  INSERT INTO finance.tax_assessment_payments (tax_assessment_id, recurring_payment_id) VALUES (v_tax, v_in);
  PERFORM pg_temp.eq('2 Erstattung', pg_temp.txt(finance.fn_balance_order_need(v_a, '2027-02-01')->'incomes'), 'Elterngeld 1800.00/21600.00');
  -- neuer Eingang: dasselbe Fenster wie bei Zahlungen. 29.1. + 1 Monat = 28.2., + 3 = 3.3.; 1.1. -> 4.2.
  PERFORM pg_temp.pay(v_a, 'Nebenjob', 100, 1, '2027-03-01');
  PERFORM pg_temp.eq('2 neuer Eingang, zu spaet', pg_temp.txt(finance.fn_balance_order_need(v_a, '2027-01-01')->'incomes'), 'Elterngeld 1800.00/21600.00');
  PERFORM pg_temp.eq('2 neuer Eingang im Fenster', pg_temp.txt(finance.fn_balance_order_need(v_a, '2027-02-01')->'incomes'), 'Elterngeld 1800.00/21600.00, Nebenjob 100.00/1200.00');
  PERFORM pg_temp.eq('2 neuer Eingang', pg_temp.txt(finance.fn_balance_order_need(v_a, '2027-02-02')->'incomes'), 'Elterngeld 1800.00/21600.00, Nebenjob 100.00/1200.00');
  RAISE NOTICE 'PASS [2] Rhythmus, Einmaliges, Pause, Eingaenge';
END $$;

-- [3] Glied am Stichtag: Aenderung, Beginn, Ende
DO $$
DECLARE v_a int := pg_temp.acc('__bon_drei__'); r jsonb; v_id int;
BEGIN
  PERFORM pg_temp.change(pg_temp.pay(v_a, 'Miete', -1180, 15), '2027-03-15', -1230);
  PERFORM pg_temp.eq('3 davor', pg_temp.txt(finance.fn_balance_order_need(v_a, '2027-02-01')->'rows'), 'Miete 1180.00/14160.00');
  PERFORM pg_temp.eq('3 danach', pg_temp.txt(finance.fn_balance_order_need(v_a, '2027-03-01')->'rows'), 'Miete 1230.00/14760.00');

  -- neue Zahlung: ein Rhythmus und drei Tage. 1.2. + 1 Monat + 3 = 4.3.
  PERFORM pg_temp.pay(v_a, 'Kurs', -20, 4, '2027-03-04');
  PERFORM pg_temp.eq('3 Beginn im Rhythmus', (finance.fn_balance_order_need(v_a, '2027-02-01')->>'outflow')::numeric, 1200::numeric);
  PERFORM pg_temp.eq('3 Beginn spaeter', (finance.fn_balance_order_need(v_a, '2027-01-31')->>'outflow')::numeric, 1180::numeric);
  PERFORM pg_temp.pay(v_a, 'Jahreskarte', -240, 1, '2027-12-01', NULL, 1, 'year');
  PERFORM pg_temp.eq('3 Jahreszahlung im ersten Jahr', (finance.fn_balance_order_need(v_a, '2027-02-01')->>'outflow')::numeric, 1220::numeric);

  -- letzter Termin 15.3.: am 1.3. zaehlt sie noch, am 1.4. nicht mehr; der fehlende Termin ist der 15.4.
  PERFORM pg_temp.pay(v_a, 'Ratenkauf', -150, 15, '2026-04-01', '2027-03-16');
  r := finance.fn_balance_order_need(v_a, '2027-03-01', '2027-02-12');
  PERFORM pg_temp.eq('3 Ratenkauf laeuft', (r->>'outflow')::numeric, 1420::numeric);   -- 1.230 + 20 + 20 + 150
  PERFORM pg_temp.eq('3 noch kein Ende', r->'ended', '[]'::jsonb);
  r := finance.fn_balance_order_need(v_a, '2027-04-01', '2027-03-10');
  PERFORM pg_temp.eq('3 Ratenkauf vorbei', (r->>'outflow')::numeric, 1270::numeric);
  PERFORM pg_temp.eq('3 Ende', pg_temp.txt(r->'ended'), 'Ratenkauf 150.00 ab 2027-04-15');
  PERFORM pg_temp.eq('3 altes Ende', finance.fn_balance_order_need(v_a, '2027-05-01', '2027-04-15')->'ended', '[]'::jsonb);
  -- pausiert mit eigenem Glied ist kein Ende
  v_id := pg_temp.change(pg_temp.pay(v_a, 'Chor', -30, 15), '2027-03-16', -30);
  UPDATE finance.recurring_payments SET status = 'paused' WHERE id = v_id;
  PERFORM pg_temp.eq('3 Pause nach dem Glied', pg_temp.txt(finance.fn_balance_order_need(v_a, '2027-04-01', '2027-03-10')->'ended'), 'Ratenkauf 150.00 ab 2027-04-15');
  RAISE NOTICE 'PASS [3] Aenderung, Beginn, Ende';
END $$;

-- [4] Sparziel auf dem Konto: sein Sparplan zaehlt nur mit dem ungedeckten Anteil, die Rate ist weder Eingang noch Ausgleich
DO $$
DECLARE v_a int := pg_temp.acc('__bon_vier__'); v_g int := pg_temp.acc('__bon_vier_q__'); v_dep int; v_goal int; v_other int; v_rate int; r jsonb;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('__bon_depot__', 'stocks_depot', 'EUR', 'active', v_a) RETURNING id INTO v_dep;
  INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('__bon Reise', 50000, '2040-01-01') RETURNING id INTO v_goal;
  INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('__bon Auto', 50000, '2040-01-01') RETURNING id INTO v_other;
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id, savings_goal_id) VALUES ('__bon Plan', v_dep, 'BON1', 'Welt ETF', pg_temp.pay(v_a, 'Plan', -100, 15), v_goal);
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id) VALUES ('__bon Frei', v_dep, 'BON2', 'Welt ETF', pg_temp.pay(v_a, 'Frei', -40, 15));
  PERFORM pg_temp.eq('4 nicht gedeckt', pg_temp.txt(finance.fn_balance_order_need(v_a, '2027-02-01')->'rows'), 'Plan 100.00/1200.00, Frei 40.00/480.00');
  v_rate := pg_temp.pay(v_g, 'Rate', -50, 1, '2020-01-01', NULL, 1, 'month', v_a);
  UPDATE finance.savings_goals SET recurring_payment_id = v_rate WHERE id = v_goal;
  r := finance.fn_balance_order_need(v_a, '2027-02-01');
  PERFORM pg_temp.eq('4 halb gedeckt', pg_temp.txt(r->'rows'), 'Plan 50.00/600.00, Frei 40.00/480.00');
  PERFORM pg_temp.eq('4 Rate kein Eingang', (r->'incomes') || (r->'orders'), '[]'::jsonb);
  INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_goal, v_a, 50, 'manual');
  PERFORM pg_temp.eq('4 Rate gebucht, Bedarf gleich', (finance.fn_balance_order_need(v_a, '2027-02-01')->>'outflow')::numeric, 90::numeric);
  INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_goal, v_a, 450, 'manual');
  PERFORM pg_temp.eq('4 ganz gedeckt', pg_temp.txt(finance.fn_balance_order_need(v_a, '2027-02-01')->'rows'), 'Frei 40.00/480.00');
  -- die Rate eines anderen Ziels deckt diesen Plan nicht
  DELETE FROM finance.savings_goal_reserve_entries WHERE savings_goal_id = v_goal;
  UPDATE finance.savings_goals SET recurring_payment_id = NULL WHERE id = v_goal;
  UPDATE finance.savings_goals SET recurring_payment_id = v_rate WHERE id = v_other;
  PERFORM pg_temp.eq('4 fremdes Ziel', (finance.fn_balance_order_need(v_a, '2027-02-01')->>'outflow')::numeric, 140::numeric);
  -- eine neue Rate deckt, sobald ihr erster Termin im Fenster liegt; belegt ist sie erst danach
  UPDATE finance.savings_goals SET recurring_payment_id = pg_temp.pay(v_g, 'Neue Rate', -50, 1, '2027-03-01', NULL, 1, 'month', v_a) WHERE id = v_goal;
  PERFORM pg_temp.eq('4 Rate beginnt spaeter', (finance.fn_balance_order_need(v_a, '2027-02-01')->>'outflow')::numeric, 90::numeric);
  PERFORM pg_temp.eq('4 Rate geplant, nicht belegt', (finance.fn_balance_order_need(v_a, '2027-03-01', '2027-02-26', '2027-02-26')->>'outflow')::numeric, 140::numeric);
  PERFORM pg_temp.eq('4 Rate belegt', (finance.fn_balance_order_need(v_a, '2027-04-01', '2027-03-02', '2027-03-02')->>'outflow')::numeric, 90::numeric);
  PERFORM pg_temp.eq('4 Rate beginnt', (finance.fn_balance_order_need(v_a, '2027-02-02')->>'outflow')::numeric, 90::numeric);
  RAISE NOTICE 'PASS [4] Sparplan aus einem Sparziel';
END $$;

-- [4b] Ziel-Geld ohne Rate bezahlt jeden Kauf nur einmal. Plan 100 am 15. ab 15.1., heute 12.1., 250 auf dem Konto
DO $$
DECLARE v_a int := pg_temp.acc('__bon_vierb__'); v_q int := pg_temp.acc('__bon_vierb_q__'); v_dep int; v_goal int; v_plan int; v_rate int;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('__bon_depot_b__', 'stocks_depot', 'EUR', 'active', v_a) RETURNING id INTO v_dep;
  INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('__bon Boot', 50000, '2040-01-01') RETURNING id INTO v_goal;
  v_plan := pg_temp.pay(v_a, 'Plan', -100, 15, '2027-01-15');
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id, savings_goal_id) VALUES ('__bon Plan B', v_dep, 'BON3', 'Welt ETF', v_plan, v_goal);
  INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_goal, v_a, 250, 'manual');
  -- davor verbraucht: 15.1. -> 150; 15.2. -> 50; 15.3. -> 0
  PERFORM pg_temp.eq('4b je Ausfuehrung', ARRAY(SELECT (finance.fn_balance_order_need(v_a, d, '2027-01-12')->>'outflow')::numeric FROM unnest('{2027-02-01,2027-03-01,2027-04-01}'::date[]) d),
                     ARRAY[0, 50, 100]::numeric[]);
  -- der 15.1. ist vorbei, aber noch nicht gebucht: er zaehlt weiter; gebucht ist er schon vom Stand abgezogen
  PERFORM pg_temp.eq('4b noch nicht gebucht', (finance.fn_balance_order_need(v_a, '2027-03-01', '2027-01-20')->>'outflow')::numeric, 50::numeric);
  INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_goal, v_a, -100, 'manual');
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date) VALUES (v_a, -100, '2027-01-15', 'other', v_plan, '2027-01-15');
  PERFORM pg_temp.eq('4b gebucht', (finance.fn_balance_order_need(v_a, '2027-03-01', '2027-01-20')->>'outflow')::numeric, 50::numeric);
  -- Rate 60 am 1.: 150 + 60 (1.2.) - 100 (15.2.) = 110 vor dem 1.3.; vor dem 1.4. 110 + 60 - 100 = 70; danach 30, dann traegt die Rate mehr
  v_rate := pg_temp.pay(v_q, 'Rate B', -60, 1, '2027-02-01', NULL, 1, 'month', v_a);
  UPDATE finance.savings_goals SET recurring_payment_id = v_rate WHERE id = v_goal;
  PERFORM pg_temp.eq('4b mit Rate', ARRAY(SELECT (finance.fn_balance_order_need(v_a, d, '2027-01-20')->>'outflow')::numeric FROM unnest('{2027-03-01,2027-04-01,2027-05-01}'::date[]) d),
                     ARRAY[0, 30, 40]::numeric[]);
  PERFORM pg_temp.eq('4b Rate nicht belegt', (finance.fn_balance_order_need(v_a, '2027-03-01', '2027-01-20', '2027-01-20')->>'outflow')::numeric, 50::numeric);
  RAISE NOTICE 'PASS [4b] Ziel-Geld wird verbraucht';
END $$;

-- [5] Kredit: die Rate zaehlt bis zur letzten; kann eine Anschlussfinanzierung folgen, darueber hinaus
DO $$
DECLARE t date := CURRENT_DATE; v_a int := pg_temp.acc('__bon_fuenf__'); v_id int; r jsonb; v_last date;
BEGIN
  -- 500 ohne Zins, 300 im Monat: zwei Raten
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__bon_auto__', 'lender', 'Beispielbank', 'current_balance', 500, 'interest_rate', 0,
            'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_a))->>'loan_id')::int;
  v_last := (finance.fn_loan_runoff(v_id, t)->>'last_due')::date;
  PERFORM pg_temp.eq('5 laeuft', (finance.fn_balance_order_need(v_a, t + 3)->>'outflow')::numeric, 300::numeric);
  PERFORM pg_temp.eq('5 letzte Rate', (finance.fn_balance_order_need(v_a, v_last)->>'outflow')::numeric, 300::numeric);
  r := finance.fn_balance_order_need(v_a, v_last + 1);
  PERFORM pg_temp.eq('5 danach', (r->>'outflow')::numeric, 0::numeric);
  PERFORM pg_temp.eq('5 Ende', (r->'ended'->0->>'monthly')::numeric, 300::numeric);
  IF (r->'ended'->0->>'from')::date NOT BETWEEN v_last + 28 AND v_last + 31 THEN RAISE EXCEPTION 'FAIL [5 Ende ab] %', r; END IF;
  UPDATE finance.loans SET term_end_date = v_last - 10, interest_rate_fixed_until = v_last - 10 WHERE id = v_id;
  IF (finance.fn_loan_runoff(v_id, t)->>'may_refinance')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [5 Aufbau] %', finance.fn_loan_runoff(v_id, t); END IF;
  PERFORM pg_temp.eq('5 Anschluss moeglich', (finance.fn_balance_order_need(v_a, v_last + 1)->>'outflow')::numeric, 300::numeric);
  RAISE NOTICE 'PASS [5] Kredit';
END $$;

-- [7] p_proven: nur Geld, das schon einmal da war, hoechstens mit dem Betrag von damals
DO $$
DECLARE v_a int := pg_temp.acc('__bon_sieben__'); v_g int := pg_temp.acc('__bon_sieben_q__'); v_rp int; v_new int;
BEGIN
  CREATE FUNCTION pg_temp.got(p_acc int, p_on date, p_day date) RETURNS text LANGUAGE sql AS $f$
    SELECT pg_temp.txt((r->'incomes') || (r->'orders')) FROM finance.fn_balance_order_need(p_acc, p_on, p_day, p_day) r $f$;
  PERFORM pg_temp.pay(v_a, 'Miete', -900);
  v_rp := pg_temp.pay(v_a, 'Nebenjob', 300, 1, '2027-04-01');
  PERFORM pg_temp.eq('7 Tag davor', pg_temp.got(v_a, '2027-04-03', '2027-03-31'), '');
  PERFORM pg_temp.eq('7 am Tag', pg_temp.got(v_a, '2027-05-01', '2027-04-01'), 'Nebenjob 300.00/3600.00');
  PERFORM pg_temp.eq('7 Abgaenge zaehlen gleich', (finance.fn_balance_order_need(v_a, '2027-04-03', '2027-03-31', '2027-03-31')->>'outflow')::numeric, 900::numeric);
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp, '2027-04-01');
  PERFORM pg_temp.eq('7 uebersprungen ist kein Beleg', pg_temp.got(v_a, '2027-05-01', '2027-04-12'), '');
  PERFORM pg_temp.eq('7 der zweite kam', pg_temp.got(v_a, '2027-06-01', '2027-05-12'), 'Nebenjob 300.00/3600.00');
  -- einmal ausgeblieben ist keine Luecke, eine Pause schon
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp, '2027-06-01');
  PERFORM pg_temp.eq('7 danach ausgeblieben', pg_temp.got(v_a, '2027-07-01', '2027-06-12'), 'Nebenjob 300.00/3600.00');
  UPDATE finance.recurring_payment_skips SET paused = true WHERE recurring_payment_id = v_rp AND due_date = '2027-06-01';
  PERFORM pg_temp.eq('7 nach einer Pause', pg_temp.got(v_a, '2027-07-01', '2027-06-12'), '');
  PERFORM pg_temp.eq('7 wieder da', pg_temp.got(v_a, '2027-08-01', '2027-07-12'), 'Nebenjob 300.00/3600.00');
  DELETE FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_rp;
  -- mehr ab 1.6.: bis dahin belegt ist der alte Betrag; weniger zaehlt ab der Ausfuehrung, die es trifft
  v_new := pg_temp.change(v_rp, '2027-06-01', 500);
  PERFORM pg_temp.eq('7 mehr geplant', pg_temp.got(v_a, '2027-06-01', '2027-05-12'), 'Nebenjob 300.00/3600.00');
  PERFORM pg_temp.eq('7 mehr kam', pg_temp.got(v_a, '2027-07-01', '2027-06-01'), 'Nebenjob 500.00/6000.00');
  UPDATE finance.recurring_payments SET amount = 100 WHERE id = v_new;
  PERFORM pg_temp.eq('7 weniger geplant', pg_temp.got(v_a, '2027-06-01', '2027-05-12'), 'Nebenjob 100.00/1200.00');
  PERFORM pg_temp.eq('7 davor noch mehr', pg_temp.got(v_a, '2027-05-01', '2027-04-12'), 'Nebenjob 300.00/3600.00');
  DELETE FROM finance.recurring_payments WHERE id = v_new; DELETE FROM finance.recurring_payments WHERE id = v_rp;
  PERFORM pg_temp.pay(v_g, 'Zweiter', -200, 1, '2027-04-01', NULL, 1, 'month', v_a);
  PERFORM pg_temp.eq('7 Auftrag geplant', pg_temp.got(v_a, '2027-04-03', '2027-03-31'), '');
  PERFORM pg_temp.eq('7 Auftrag lief', pg_temp.got(v_a, '2027-05-01', '2027-04-01'), 'Zweiter 200.00/2400.00');
  RAISE NOTICE 'PASS [7] belegtes Geld';
END $$;

-- [6] Uebertrag aus einem Konto in fremder Waehrung: umgerechnet, ohne Kurs gemeldet
DO $$
DECLARE v_a int := pg_temp.acc('__bon_sechs__'); v_x int := pg_temp.acc('__bon_usd__', 'USD'); v_y int := pg_temp.acc('__bon_chf__', 'CHF'); r jsonb;
BEGIN
  DELETE FROM finance.fx_rates;
  INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of) VALUES ('EUR', 'USD', 1.25, CURRENT_DATE);
  PERFORM pg_temp.pay(v_x, 'Dollar', -100, 1, '2020-01-01', NULL, 1, 'month', v_a);
  r := finance.fn_balance_order_need(v_a, '2027-02-01');
  PERFORM pg_temp.eq('6 Kurs', pg_temp.txt(r->'orders'), 'Dollar 80.00/960.00');
  PERFORM pg_temp.eq('6 kein Loch', r->>'fx_gap', 'false');
  PERFORM pg_temp.pay(v_y, 'Ohne Kurs', -100, 1, '2020-01-01', NULL, 1, 'month', v_a);
  PERFORM pg_temp.eq('6 ohne Kurs', finance.fn_balance_order_need(v_a, '2027-02-01')->>'fx_gap', 'true');
  RAISE NOTICE 'PASS [6] fremde Waehrung';
END $$;
ROLLBACK;
