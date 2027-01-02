-- tests/db/finance/test_fn_balance_order_findings.sql
-- finance.fn_balance_order_findings: passt der Dauerauftrag zum Ausgleich? Je Zeile ein Fall, von Hand gerechnet, heute = p_today.
--   Aufbau je Fall: {H} = Haushaltskonto mit 1.465,98 im Monat (Miete 1.180, Strom 96, Kfz 1.020 im Jahr = 85, Sportverein 39,90, Internet 39,10,
--   Streaming 14,99, Musik 10,99) und einem alten Auszug ohne Eingaenge, {G} = Girokonto mit 2.800 Gehalt, 600 Zahlungen und 400 festgelegtem Alltag.
--   Alles laeuft seit 2020, darum gilt jeder Fall an jedem Tag.
--   Erwartet: 'Richtung Betrag > neuer ab Stichtag | Quelle | fehlt dort | Puffer heute | Ursache', NULL = keine Frage.
-- Werte erfunden.
BEGIN;
UPDATE finance.accounts SET status = 'closed';
DELETE FROM finance.fx_rates;
INSERT INTO finance.currencies (code, minor_unit) VALUES ('CHF', 2), ('USD', 2) ON CONFLICT (code) DO NOTHING;
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__bof_kind__', 'Mia Muster', 'child') ON CONFLICT (person_id) DO NOTHING;

CREATE FUNCTION pg_temp.acc(p_name text, p_cur text DEFAULT 'EUR', p_type text DEFAULT 'cash', p_person text DEFAULT NULL) RETURNS int LANGUAGE sql AS $$
  INSERT INTO finance.accounts (name, account_type, currency, status, owner_person_id) VALUES (p_name, p_type::finance.account_type, p_cur, 'active', p_person) RETURNING id $$;
CREATE FUNCTION pg_temp.pay(p_acc int, p_name text, p_amount numeric, p_dom int DEFAULT 1, p_from date DEFAULT '2020-01-01', p_to date DEFAULT NULL,
                            p_n int DEFAULT 1, p_unit text DEFAULT 'month', p_target int DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int;
BEGIN
  v_id := finance.fn_add_recurring_payment(p_acc, p_amount, p_name, p_n::smallint, p_unit::finance.schedule_unit, CASE WHEN p_unit = 'week' THEN NULL ELSE p_dom END::smallint,
            CASE WHEN p_unit = 'week' THEN p_from ELSE (date_trunc('month', p_from) + make_interval(days => p_dom - 1))::date END, p_from, p_to, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = p_target WHERE id = v_id AND p_target IS NOT NULL;
  RETURN v_id;
END $$;
CREATE FUNCTION pg_temp.ord(p_from int, p_to int, p_amount numeric, p_start date DEFAULT '2020-01-01', p_end date DEFAULT NULL, p_dom int DEFAULT 1) RETURNS int LANGUAGE sql AS $$
  SELECT pg_temp.pay(p_from, 'Ausgleich ' || p_amount, -p_amount, p_dom, p_start, p_end, 1, 'month', p_to) $$;
-- neues Glied ab p_on; p_gap_from = das alte endet schon frueher (Pause mit Neustart)
CREATE FUNCTION pg_temp.change(p_rp int, p_on date, p_amount numeric, p_gap_from date DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int; r finance.recurring_payments%ROWTYPE;
BEGIN
  UPDATE finance.recurring_payments SET valid_to = COALESCE(p_gap_from, p_on) WHERE id = p_rp RETURNING * INTO r;
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_interval, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, predecessor_id)
  VALUES (r.name, r.account_id, r.target_account_id, p_amount, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.first_payment_date, p_on, r.id) RETURNING id INTO v_id;
  RETURN v_id;
END $$;
CREATE FUNCTION pg_temp.miete(p_acc int, p_dom int, p_on date) RETURNS int LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM finance.recurring_payments WHERE account_id = p_acc AND name = 'Miete';
  RETURN pg_temp.change(pg_temp.pay(p_acc, 'Miete', -1180, p_dom), p_on, -1230);
END $$;
-- statt der sieben Zahlungen eine
CREATE FUNCTION pg_temp.flat(p_acc int, p_amount numeric) RETURNS int LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM finance.recurring_payments WHERE account_id = p_acc AND amount < 0;
  RETURN pg_temp.pay(p_acc, 'Pauschale', -p_amount);
END $$;
-- Auszug; p_lump = gebuchter Rest
CREATE FUNCTION pg_temp.stmt(p_acc int, p_from date, p_to date, p_in numeric DEFAULT 0, p_out numeric DEFAULT 0, p_lump numeric DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int;
BEGIN
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (p_acc, p_from, p_to, 0, 0, 'EUR', 1, 0, p_out, p_in) RETURNING id INTO v_id;
  IF p_lump IS NOT NULL THEN
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, bank_statement_id) VALUES (p_acc, p_lump, p_to, 'reconciliation', v_id);
  END IF;
  RETURN v_id;
END $$;
-- geschaetzter Alltag: 61 Auszugstage; die Abweichung durch das Runden auf Cent verschwindet im Monatswert
CREATE FUNCTION pg_temp.est(p_acc int, p_month numeric, p_to date) RETURNS int LANGUAGE sql AS $$
  SELECT pg_temp.stmt(p_acc, p_to - 60, p_to, 0, round(-p_month * 61 / 30.4375, 2)) $$;
-- Uebertrag auf das Konto, wie ihn der Kontoauszug bucht
CREATE FUNCTION pg_temp.got(p_acc int, p_on date, p_amount numeric, p_rp int DEFAULT NULL) RETURNS int LANGUAGE sql AS $$
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, group_id, recurring_payment_id, recurring_due_date)
  VALUES (p_acc, p_amount, p_on, 'transfer', gen_random_uuid(), p_rp, CASE WHEN p_rp IS NOT NULL THEN p_on END) RETURNING id $$;
CREATE FUNCTION pg_temp.sugg(p_from int, p_to int, p_status text, p_age interval DEFAULT '1 hour', p_origin text DEFAULT 'recurring_suggestion') RETURNS int LANGUAGE sql AS $$
  INSERT INTO finance.import_staging (batch_id, row_no, entity_type, payload, status, origin, chat_id, created_at)
  VALUES (gen_random_uuid(), 1, 'recurring_transfer', jsonb_build_object('from_account_id', p_from, 'to_account_id', p_to, 'amount', 1400), p_status, p_origin, '7871', now() - p_age) RETURNING id $$;

CREATE FUNCTION pg_temp.txt(i jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT (i->>'direction') || ' ' || COALESCE(i->>'old_amount', '-') || ' > ' || (i->>'new_amount') || ' ab ' || (i->>'on_date')
         || ' | ' || COALESCE((SELECT a.name FROM finance.accounts a WHERE a.id = (i->>'source_account_id')::int), '-')
         || ' | ' || COALESCE(i->>'source_short', '-') || ' | ' || (i->>'buffer_now')
         || ' | ' || COALESCE((i->'cause'->>'name') || ' ' || (i->'cause'->>'monthly') || ' ab ' || (i->'cause'->>'from'), '-')
         || CASE WHEN i->>'calc_on' <> i->>'on_date' THEN ' | ' || (i->>'calc_on') ELSE '' END $$;
-- 'Konto Rest fehlt reicht, ...' in der Reihenfolge der Auswahl
CREATE FUNCTION pg_temp.src(i jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(a.name || ' ' || (e->>'left') || ' ' || COALESCE(e->>'short', '-') || ' ' || (e->>'enough'), ', ' ORDER BY o)
    FROM jsonb_array_elements(i->'sources') WITH ORDINALITY x(e, o) JOIN finance.accounts a ON a.id = (e->>'account_id')::int $$;

CREATE FUNCTION pg_temp.run(p_case text, p_today date, p_setup text, p_want text, p_src text DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $$
DECLARE h int; g int; r jsonb; i jsonb;
BEGIN
  BEGIN
    h := pg_temp.acc('H'); g := pg_temp.acc('G');
    PERFORM pg_temp.pay(h, 'Miete', -1180), pg_temp.pay(h, 'Strom', -96, 5), pg_temp.pay(h, 'Kfz', -1020, 10, '2020-09-01', NULL, 1, 'year'),
            pg_temp.pay(h, 'Sportverein', -39.90, 15), pg_temp.pay(h, 'Internet', -39.10, 20), pg_temp.pay(h, 'Streaming', -14.99, 12), pg_temp.pay(h, 'Musik', -10.99, 28),
            pg_temp.stmt(h, '2026-09-01', '2026-09-30'),
            pg_temp.pay(g, 'Gehalt', 2800, 27), pg_temp.pay(g, 'Ausgaben', -600, 3);
    UPDATE finance.accounts SET everyday_monthly = 400 WHERE id = g;
    EXECUTE replace(replace(p_setup, '{H}', h::text), '{G}', g::text);
    r := finance.fn_balance_order_findings(p_today);
    SELECT e INTO i FROM jsonb_array_elements(r->'items') e WHERE (e->>'account_id')::int = h;
    IF pg_temp.txt(i) IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: % statt % (%)', p_case, pg_temp.txt(i), p_want, r; END IF;
    IF p_src IS NOT NULL AND pg_temp.src(i) IS DISTINCT FROM p_src THEN RAISE EXCEPTION 'FAIL [% Quellen]: % statt %', p_case, pg_temp.src(i), p_src; END IF;
    -- die Quelle selbst ist gedeckt, sie bekommt nie eine Frage; je Konto hoechstens eine
    IF jsonb_array_length(r->'items') <> (i IS NOT NULL)::int THEN RAISE EXCEPTION 'FAIL [% Anzahl]: %', p_case, r; END IF;
    RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
END $$;

-- Rechnung und Ausloeser (heute 12.1.)
DO $$
DECLARE c record;
BEGIN
  FOR c IN SELECT * FROM (VALUES
    ('1.400', 'SELECT pg_temp.ord({G},{H},1400)', 'up 1400.00 > 1550 ab 2027-02-01 | G | - | -65.98 | -'),
    ('Zahlungen 1.450,00', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.flat({H},1450)', 'up 1400.00 > 1500 ab 2027-02-01 | G | - | -50.00 | -'),
    ('Zahlungen 1.450,01', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.flat({H},1450.01)', 'up 1400.00 > 1550 ab 2027-02-01 | G | - | -50.01 | -'),
    ('1.500 knapp', 'SELECT pg_temp.ord({G},{H},1500)', 'up 1500.00 > 1550 ab 2027-02-01 | G | - | 34.02 | -'),
    ('genau ohne Puffer', 'SELECT pg_temp.ord({G},{H},1465.98)', 'up 1465.98 > 1550 ab 2027-02-01 | G | - | 0.00 | -'),
    -- der Bedarf von 1.515,98 ist gedeckt: nicht auf das naechste volle 50 draengen
    ('1.515,97 knapp', 'SELECT pg_temp.ord({G},{H},1515.97)', 'up 1515.97 > 1550 ab 2027-02-01 | G | - | 49.99 | -'),
    ('1.515,98 deckt den Bedarf', 'SELECT pg_temp.ord({G},{H},1515.98)', NULL),
    ('1.520 deckt den Bedarf', 'SELECT pg_temp.ord({G},{H},1520)', NULL),
    ('1.550 passt', 'SELECT pg_temp.ord({G},{H},1550)', NULL),
    ('fester Alltag 200', 'SELECT pg_temp.ord({G},{H},1400); UPDATE finance.accounts SET everyday_monthly = 200 WHERE id = {H}', 'up 1400.00 > 1750 ab 2027-02-01 | G | - | -265.98 | -'),
    ('geschaetzter Alltag 300', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.est({H},300,''2026-12-31'')', 'up 1400.00 > 1550 ab 2027-02-01 | G | - | -65.98 | -'),
    ('Alltag unbekannt', 'SELECT pg_temp.ord({G},{H},1400); DELETE FROM finance.bank_statements WHERE account_id = {H}', 'up 1400.00 > 1550 ab 2027-02-01 | G | - | -65.98 | -'),
    ('einmalige Kartenrechnung 400', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay({H},''Abrechnung'',-400,10,''2027-02-10'',''2027-02-11'',1,''year''), pg_temp.est({H},0,''2026-12-31'');
      UPDATE finance.bank_statements SET unmatched_out = -400, oneoff_out = -400, oneoff_threshold = 250 WHERE account_id = {H} AND period_end = ''2026-12-31''',
      'up 1400.00 > 1550 ab 2027-02-01 | G | - | -65.98 | -'),
    ('Eingaenge 300', 'SELECT pg_temp.ord({G},{H},1200), pg_temp.pay({H},''Nebenjob'',300,27)', 'up 1200.00 > 1250 ab 2027-02-01 | G | - | 34.02 | -'),
    ('Jahresbonus, 1.400', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay({H},''Bonus'',3600,27,''2020-06-01'',NULL,1,''year'')', 'up 1400.00 > 1550 ab 2027-02-01 | G | - | -65.98 | -'),
    ('Jahresbonus, 1.550', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.pay({H},''Bonus'',3600,27,''2020-06-01'',NULL,1,''year'')', NULL),
    ('Zahlung pausiert', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.pay({H},''Kurs'',-90); UPDATE finance.recurring_payments SET status = ''paused'' WHERE account_id = {H} AND name = ''Kurs''', NULL),
    ('Eingang pausiert', 'SELECT pg_temp.ord({G},{H},1250), pg_temp.pay({H},''Nebenjob'',300,27); UPDATE finance.recurring_payments SET status = ''paused'' WHERE account_id = {H} AND name = ''Nebenjob''',
      'up 1250.00 > 1550 ab 2027-02-01 | G | - | -215.98 | -'),
    -- zu hoch: 1.465,98 + 60 = 1.525,98 <= 1.550; mit 90 sind es 1.555,98
    ('1.700, Schaetzung 60', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2026-12-31'')', 'down 1700.00 > 1550 ab 2027-02-01 | G | - | 234.02 | -'),
    ('1.700, Schaetzung 90', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},90,''2026-12-31'')', NULL),
    ('1.599,99 ist nicht genug zu hoch', 'SELECT pg_temp.ord({G},{H},1599.99), pg_temp.est({H},60,''2026-12-31'')', NULL),
    ('1.600 ist genug zu hoch', 'SELECT pg_temp.ord({G},{H},1600), pg_temp.est({H},60,''2026-12-31'')', 'down 1600.00 > 1550 ab 2027-02-01 | G | - | 134.02 | -'),
    -- der festgelegte Alltag steckt schon in den Abgaengen
    ('2.000, fester Alltag 200', 'SELECT pg_temp.ord({G},{H},2000), pg_temp.est({H},900,''2026-12-31''); UPDATE finance.accounts SET everyday_monthly = 200 WHERE id = {H}',
      'down 2000.00 > 1750 ab 2027-02-01 | G | - | 334.02 | -'),
    ('1.700, Alltag sammelt noch', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.stmt({H},''2026-12-01'',''2026-12-31'',0,-10)', NULL),
    ('1.700, kein Auszug', 'SELECT pg_temp.ord({G},{H},1700); DELETE FROM finance.bank_statements WHERE account_id = {H}', NULL),
    ('1.700, Kinderkonto', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2026-12-31''); UPDATE finance.accounts SET owner_person_id = ''__bof_kind__'' WHERE id = {H}', NULL),
    ('1.400, Kinderkonto', 'SELECT pg_temp.ord({G},{H},1400); UPDATE finance.accounts SET owner_person_id = ''__bof_kind__'' WHERE id = {H}', 'up 1400.00 > 1550 ab 2027-02-01 | G | - | -65.98 | -'),
    ('1.700, Auszug 45 Tage alt', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2026-11-28'')', 'down 1700.00 > 1550 ab 2027-02-01 | G | - | 234.02 | -'),
    ('1.700, Auszug 46 Tage alt', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2026-11-27'')', NULL),
    -- mehrere Auftraege: 1.500 - 700 = 800; 1.475 - 730 = 745; 650 - 700 = -50
    ('700 + 700', 'SELECT pg_temp.ord({G},{H},700), pg_temp.ord({G},{H},700), pg_temp.flat({H},1300); UPDATE finance.accounts SET everyday_monthly = 150 WHERE id = {H}',
      'up 700.00 > 800 ab 2027-02-01 | G | - | -50.00 | -'),
    ('750 + 730', 'SELECT pg_temp.ord({G},{H},730), pg_temp.ord({G},{H},750), pg_temp.flat({H},1425)', NULL),
    ('700 + 700, nur 600 noetig', 'SELECT pg_temp.ord({G},{H},700), pg_temp.ord({G},{H},700), pg_temp.flat({H},600), pg_temp.est({H},0,''2026-12-31'')', NULL),
    ('ohne Kurs', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay(pg_temp.acc(''X'',''CHF''),''Franken'',-100,1,''2020-01-01'',NULL,1,''month'',{G})', NULL)
  ) x(c, setup, want) LOOP
    PERFORM pg_temp.run(c.c, '2027-01-12', c.setup, c.want);
  END LOOP;
  RAISE NOTICE 'PASS [Rechnung und Ausloeser]';
END $$;

-- Stichtag und Lagen ohne Frage
DO $$
DECLARE c record;
BEGIN
  FOR c IN SELECT * FROM (VALUES
    ('Miete am 15., 29.1.', '2027-01-29', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.miete({H},15,''2027-03-15'')', NULL),
    ('Miete am 15., 30.1.', '2027-01-30', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.miete({H},15,''2027-03-15'')', 'up 1550.00 > 1600 ab 2027-03-01 | G | - | 34.02 | -'),
    ('Miete am 1., 26.2.', '2027-02-26', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.miete({H},1,''2027-04-01'')', NULL),
    ('Miete am 1., 27.2.', '2027-02-27', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.miete({H},1,''2027-04-01'')', 'up 1550.00 > 1600 ab 2027-04-01 | G | - | 34.02 | -'),
    -- Stichtag 1.3.: 1.465,98 + 150 + 50 = 1.665,98; Stichtag 1.4. ohne den Ratenkauf
    ('Ratenkauf laeuft noch', '2027-02-12', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2027-01-31''), pg_temp.pay({H},''Ratenkauf'',-150,15,''2026-01-01'',''2027-03-16'')', NULL),
    ('Ratenkauf endet', '2027-03-10', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2027-02-28''), pg_temp.pay({H},''Ratenkauf'',-150,15,''2026-01-01'',''2027-03-16'')',
      'down 1700.00 > 1550 ab 2027-04-01 | G | - | 234.02 | Ratenkauf 150.00 ab 2027-04-15'),
    ('zwei enden: keine eine Ursache', '2027-03-10', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2027-02-28''), pg_temp.pay({H},''Ratenkauf'',-150,15,''2026-01-01'',''2027-03-16''),
       pg_temp.pay({H},''Kurs'',-10,15,''2026-01-01'',''2027-03-16'')', 'down 1700.00 > 1550 ab 2027-04-01 | G | - | 234.02 | -'),
    -- Die Ruecklage entfaellt sofort, der Termin, den es noch gegeben haette, liegt Monate spaeter: kein Monat als Ursache. 1.380,98 + 50 = 1.430,98
    ('Jahreszahlung endet', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.est({H},60,''2026-12-31''); UPDATE finance.recurring_payments SET valid_to = ''2026-12-31'' WHERE account_id = {H} AND name = ''Kfz''',
      'down 1550.00 > 1450 ab 2027-02-01 | G | - | 169.02 | -'),
    ('Quartalszahlung endet', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1600), pg_temp.est({H},60,''2026-12-31''), pg_temp.pay({H},''Beitrag'',-300,15,''2025-02-01'',''2026-12-31'',3)',
      'down 1600.00 > 1550 ab 2027-02-01 | G | - | 134.02 | -'),
    ('Ende erklaert es nicht', '2027-03-10', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2027-02-28''), pg_temp.pay({H},''Kurs'',-10,15,''2026-01-01'',''2027-03-16'')',
      'down 1700.00 > 1550 ab 2027-04-01 | G | - | 234.02 | -'),
    -- fest geplantes Geld verhindert das Erhoehen (1.515,98 - 300 = 1.215,98), senken darf es erst, wenn es einmal da war
    ('Eingang ab 1.4., 30.1.', '2027-01-30', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.est({H},60,''2026-12-31''), pg_temp.pay({H},''Nebenjob'',300,1,''2027-04-01'')', NULL),
    ('Eingang ab 1.4., Auftrag 1.400', '2027-01-30', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.est({H},60,''2026-12-31''), pg_temp.pay({H},''Nebenjob'',300,1,''2027-04-01'')', NULL),
    ('Eingang ab 1.4., 27.2.', '2027-02-27', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.est({H},60,''2027-01-31''), pg_temp.pay({H},''Nebenjob'',300,1,''2027-04-01'')', NULL),
    ('Eingang setzt im Maerz aus', '2027-01-30', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.change(pg_temp.pay({H},''Nebenjob'',300),''2027-04-01'',300,''2027-02-02'')', NULL),
    -- 27.2., dann 30.3.: dazwischen liegen zwei Ausfuehrungen am 28., der Eingang laeuft trotzdem
    ('Eingang am vorletzten Tag', '2027-02-12', 'SELECT pg_temp.ord({G},{H},1250,''2020-01-01'',NULL,28), pg_temp.pay({H},''Nebenjob'',300); UPDATE finance.recurring_payments SET schedule_day_of_month = -2 WHERE account_id = {H} AND amount > 0', NULL),
    -- ab 1.4.: 1.515,98 - 200 = 1.315,98
    ('zweiter Auftrag ab 1.4., 30.1.', '2027-01-30', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.est({H},60,''2026-12-31''), pg_temp.ord({G},{H},200,''2027-04-01'')', NULL),
    ('zweiter Auftrag ab 1.4., 27.2.', '2027-02-27', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.est({H},60,''2027-01-31''), pg_temp.ord({G},{H},200,''2027-04-01'')', NULL),
    ('zweiter endet, letzter Termin ausgelassen', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1000); INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (pg_temp.ord({G},{H},400,''2020-01-01'',''2027-02-02''), ''2027-02-01'')',
      'up 1000.00 > 1550 ab 2027-02-01 | G | - | -465.98 | -'),
    ('am Monatsende', '2027-03-10', 'SELECT pg_temp.ord({G},{H},1400,''2020-01-01'',NULL,1); UPDATE finance.recurring_payments SET schedule_day_of_month = -1 WHERE target_account_id = {H}',
      'up 1400.00 > 1550 ab 2027-03-31 | G | - | -65.98 | -'),
    ('Termin schon gebucht', '2027-01-12', 'SELECT pg_temp.got({H},''2027-02-01'',1400,pg_temp.ord({G},{H},1400))', 'up 1400.00 > 1550 ab 2027-03-01 | G | - | -65.98 | -'),
    ('Aenderung zum naechsten Termin', '2027-01-12', 'SELECT pg_temp.change(pg_temp.ord({G},{H},1400),''2027-02-01'',-1550)', NULL),
    ('Aenderung ab 1.5.', '2027-01-12', 'SELECT pg_temp.change(pg_temp.ord({G},{H},1400),''2027-05-01'',-1450)', NULL),
    ('Pause mit Neustart', '2027-01-12', 'SELECT pg_temp.change(pg_temp.ord({G},{H},1400),''2027-06-01'',-1400,''2027-03-01'')', NULL),
    ('endet am 1.2., 29.1.', '2027-01-29', 'SELECT pg_temp.ord({G},{H},1400,''2020-01-01'',''2027-02-02'')', NULL),
    ('endet am 1.2., 30.1.', '2027-01-30', 'SELECT pg_temp.ord({G},{H},1400,''2020-01-01'',''2027-02-02'')', 'new - > 1550 ab 2027-03-01 | G | - | -1465.98 | -'),
    ('befristet', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400,''2020-01-01'',''2027-10-02'')', NULL),
    ('pausiert', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400); UPDATE finance.recurring_payments SET status = ''paused'' WHERE target_account_id = {H}', NULL),
    ('ein zweiter pausiert', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.ord({G},{H},100); UPDATE finance.recurring_payments SET status = ''paused'' WHERE target_account_id = {H} AND amount = -100', NULL),
    ('laengst beendet und pausiert', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400,''2020-01-01'',''2026-06-02''); UPDATE finance.recurring_payments SET status = ''paused'' WHERE target_account_id = {H}',
      'new - > 1550 ab 2027-02-01 | G | - | -1465.98 | -'),
    ('von Hand', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400); UPDATE finance.recurring_payments SET executed_by = ''manual'' WHERE target_account_id = {H}', NULL),
    ('je Woche', '2027-01-12', 'SELECT pg_temp.pay({G},''Ausgleich'',-300,1,''2020-01-06'',NULL,1,''week'',{H})', NULL),
    ('je Quartal', '2027-01-12', 'SELECT pg_temp.pay({G},''Ausgleich'',-3000,1,''2020-01-01'',NULL,3,''month'',{H})', NULL),
    ('feste Monatstage', '2027-01-12', 'SELECT pg_temp.ord({G},{H},700); UPDATE finance.recurring_payments SET schedule_day_of_month = NULL, schedule_days_of_month = ''{1,15}'' WHERE target_account_id = {H}', NULL),
    ('andere Waehrung', '2027-01-12', 'INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of) VALUES (''EUR'',''USD'',1.25,CURRENT_DATE);
       SELECT pg_temp.ord(pg_temp.acc(''X'',''USD''),{H},1000)', NULL),
    ('Sparziel-Rate ist kein Ausgleich', '2027-01-12', 'INSERT INTO finance.savings_goals (name, target_amount, target_date, recurring_payment_id) VALUES (''__bof Reise'',5000,''2040-01-01'',pg_temp.ord({G},{H},200))',
      'new - > 1550 ab 2027-02-01 | G | - | -1465.98 | -'),
    ('einmaliger Uebertrag ist kein Ausgleich', '2027-01-12', 'SELECT pg_temp.pay({G},''Einmal'',-500,1,''2027-02-01'',''2027-02-02'',1,''year'',{H})', 'new - > 1550 ab 2027-02-01 | G | - | -1465.98 | -'),
    ('befristetes Elterngeld', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay({H},''Elterngeld'',1800,14,''2026-11-01'',''2027-11-01'')', NULL),
    ('befristete Jahreszahlung stoert nicht', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay({H},''Bonus'',900,14,''2025-06-01'',''2029-06-30'',1,''year'')', 'up 1400.00 > 1550 ab 2027-02-01 | G | - | -65.98 | -'),
    ('einmaliger Eingang stoert nicht', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay({H},''Erstattung'',300,10,''2027-02-01'',''2027-02-11'')', 'up 1400.00 > 1550 ab 2027-02-01 | G | - | -65.98 | -'),
    -- verschoben besteht sie aus zwei Gliedern und ist nicht mehr einmalig
    ('erwartete Steuererstattung stoert nicht', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400);
       INSERT INTO finance.tax_assessments (kind, tax_year, assessment_date, assessed_total, paid_total, refunded_total) VALUES (''income_tax'', 2025, ''2027-01-04'', 1000, 1300, 0);
       INSERT INTO finance.tax_assessment_payments (tax_assessment_id, recurring_payment_id) SELECT max(id), pg_temp.pay({H},''Erstattung'',300,10,''2027-02-01'',''2027-03-11'') FROM finance.tax_assessments',
      'up 1400.00 > 1550 ab 2027-02-01 | G | - | -65.98 | -'),
    ('kein Ausgabenkonto', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400); DELETE FROM finance.recurring_payments WHERE account_id = {H}', NULL),
    ('geschlossen', '2027-01-12', 'SELECT pg_temp.ord({G},{H},1400); UPDATE finance.accounts SET status = ''closed'' WHERE id = {H}', NULL)
  ) x(c, today, setup, want) LOOP
    PERFORM pg_temp.run(c.c, c.today::date, c.setup, c.want);
  END LOOP;
  RAISE NOTICE 'PASS [Stichtag und Lagen ohne Frage]';
END $$;

-- Befristetes und uebrige Auftraege (heute 12.1.): beim Erhoehen und bei „fehlt“ zaehlt es als Geld, gesenkt wird daneben nie
DO $$
DECLARE c record; v_1500 text := 'up 1400.00 > 1500 ab 2027-02-01 | G | - | -45.98 | -';
BEGIN
  FOR c IN SELECT * FROM (VALUES
    -- 1.400 + 50 - 20 = 1.430; 1.000 + 20 - 1.400 = -380
    ('Eingang 20 bis in zwei Jahren', 'SELECT pg_temp.flat({H},1400), pg_temp.ord({G},{H},1000), pg_temp.pay({H},''Kindergeld'',20,15,''2026-01-01'',''2029-01-16'')', 'up 1000.00 > 1450 ab 2027-02-01 | G | - | -380.00 | -'),
    -- 1.515,98 - 20 = 1.495,98; 1.420 - 1.465,98 = -45,98. Verglichen und geaendert wird der grosse
    ('zweiter Auftrag 20 befristet', 'SELECT pg_temp.ord({G},{H},20,''2020-01-01'',''2029-01-02''), pg_temp.ord({G},{H},1400)', v_1500),
    ('zweiter Auftrag 20 von Hand', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.ord({G},{H},20); UPDATE finance.recurring_payments SET executed_by = ''manual'' WHERE target_account_id = {H} AND amount = -20', v_1500),
    ('zweiter Auftrag 60 im Quartal', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay({G},''Zuschuss'',-60,1,''2020-02-01'',NULL,3,''month'',{H})', v_1500),
    ('zweiter Auftrag 20, ab 1.5. 40', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.change(pg_temp.ord({G},{H},20),''2027-05-01'',-40)', v_1500),
    -- 20 x 30,4375 / 7 = 86,96: 1.515,98 - 86,96 = 1.429,02; 1.486,96 - 1.465,98 = 20,98
    ('zweiter Auftrag 20 je Woche', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay({G},''Zuschuss'',-20,1,''2020-01-06'',NULL,1,''week'',{H})', 'up 1400.00 > 1450 ab 2027-02-01 | G | - | 20.98 | -'),
    ('mit beidem passt es', 'SELECT pg_temp.ord({G},{H},1480), pg_temp.ord({G},{H},20,''2020-01-01'',''2029-01-02''), pg_temp.pay({H},''Kindergeld'',20,15,''2026-01-01'',''2029-01-16'')', NULL),
    ('der groesste ist befristet', 'SELECT pg_temp.ord({G},{H},1400,''2020-01-01'',''2027-10-02''), pg_temp.ord({G},{H},20)', NULL),
    ('der groesste ist von Hand', 'SELECT pg_temp.ord({G},{H},20), pg_temp.ord({G},{H},1400); UPDATE finance.recurring_payments SET executed_by = ''manual'' WHERE target_account_id = {H} AND amount = -1400', NULL),
    ('der groesste ist pausiert', 'SELECT pg_temp.ord({G},{H},20), pg_temp.ord({G},{H},1400); UPDATE finance.recurring_payments SET status = ''paused'' WHERE target_account_id = {H} AND amount = -1400', NULL),
    -- ohne das Befristete waere jeder dieser Auftraege zu hoch: 1.700 > 1.550
    ('Elterngeld deckt alles', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2026-12-31''), pg_temp.pay({H},''Elterngeld'',1800,14,''2026-11-01'',''2027-11-01'')', NULL),
    ('zu hoch, Eingang 20 befristet', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2026-12-31''), pg_temp.pay({H},''Kindergeld'',20,15,''2026-01-01'',''2029-01-16'')', NULL),
    ('zu hoch, zweiter 20 befristet', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2026-12-31''), pg_temp.ord({G},{H},20,''2020-01-01'',''2029-01-02'')', NULL),
    ('zu hoch, zweiter 20 von Hand', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.est({H},60,''2026-12-31''), pg_temp.ord({G},{H},20); UPDATE finance.recurring_payments SET executed_by = ''manual'' WHERE target_account_id = {H} AND amount = -20', NULL),
    -- 20 - 1.465,98 = -1.445,98
    ('kein Auftrag, Eingang 20 befristet', 'SELECT pg_temp.pay({H},''Kindergeld'',20,15,''2026-01-01'',''2029-01-16'')', 'new - > 1500 ab 2027-02-01 | G | - | -1445.98 | -')
  ) x(c, setup, want) LOOP
    PERFORM pg_temp.run(c.c, '2027-01-12', c.setup, c.want);
  END LOOP;
  RAISE NOTICE 'PASS [Befristetes]';
END $$;

-- Der Bedarf aendert sich gleich wieder (heute 12.1., Ausfuehrungen 1.2., 1.3., 1.4.): der kleinere Betrag aus der ersten und der dritten. Am Ende steht, von wann
--   die Rechnung ist, wenn er erst dann genug ist. In Klammern der gerundete Bedarf der drei
DO $$
DECLARE c record;
BEGIN
  FOR c IN SELECT * FROM (VALUES
    ('kleine Rate endet (1.850, 1.850, 1.800)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1750), pg_temp.pay({H},''Rate'',-50,1,''2026-01-01'',''2027-03-02'')', 'up 1300.00 > 1800 ab 2027-02-01 | G | - | -500.00 | - | 2027-04-01'),
    ('grosse Rate endet (1.850, 1.850, 1.550)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1500), pg_temp.pay({H},''Rate'',-300,1,''2026-01-01'',''2027-03-02'')', 'up 1300.00 > 1550 ab 2027-02-01 | G | - | -500.00 | - | 2027-04-01'),
    ('letzte Rate im Februar (1.850, 1.550, 1.550)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1500), pg_temp.pay({H},''Rate'',-300,1,''2026-01-01'',''2027-02-02'')', 'up 1300.00 > 1550 ab 2027-02-01 | G | - | -500.00 | - | 2027-04-01'),
    ('zwei Raten enden (1.850, 1.650, 1.550)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1500), pg_temp.pay({H},''Rate 1'',-200,1,''2026-01-01'',''2027-02-02''), pg_temp.pay({H},''Rate 2'',-100,1,''2026-01-01'',''2027-03-02'')',
      'up 1300.00 > 1550 ab 2027-02-01 | G | - | -500.00 | - | 2027-04-01'),
    ('zwei setzen im Maerz aus (1.850, 1.350, 1.550)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1300), pg_temp.pay({H},''Rate'',-300,1,''2026-01-01'',''2027-02-02''), pg_temp.change(pg_temp.pay({H},''Kita'',-200,10),''2027-04-01'',-200,''2027-02-15'')', 'up 1300.00 > 1550 ab 2027-02-01 | G | - | -500.00 | - | 2027-04-01'),
    ('neues Geld ab 1.4. (1.850, 1.550, 1.550)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1800), pg_temp.pay({H},''Nebenjob'',300,1,''2027-04-01'')', 'up 1300.00 > 1550 ab 2027-02-01 | G | - | -500.00 | - | 2027-04-01'),
    ('neues Geld ab 10.4. (1.850, 1.850, 1.550)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1800), pg_temp.pay({H},''Nebenjob'',300,10,''2027-04-10'')', 'up 1300.00 > 1550 ab 2027-02-01 | G | - | -500.00 | - | 2027-04-01'),
    -- Quelle: 2.800 - 600 - 400 - 1.850 = -50
    ('setzt im Maerz aus (1.850, 1.550, 1.850)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1500), pg_temp.change(pg_temp.pay({H},''Kita'',-300,10),''2027-04-01'',-300,''2027-02-15'')', 'up 1300.00 > 1850 ab 2027-02-01 | G | 50.00 | -500.00 | -'),
    ('neue Zahlung ab 10.3. (1.500, 1.550, 1.550)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1450), pg_temp.pay({H},''Kurs'',-50,10,''2027-03-10'')', 'up 1300.00 > 1500 ab 2027-02-01 | G | - | -150.00 | -'),
    ('im April reicht es wieder (1.850, 1.850, 1.300)', 'SELECT pg_temp.ord({G},{H},1300), pg_temp.flat({H},1250), pg_temp.pay({H},''Rate'',-550,1,''2026-01-01'',''2027-03-02'')', NULL),
    -- 1.290 + 15 + 50 = 1.355, ohne die Rate 1.340: der Auftrag deckt alles bis auf den Puffer
    ('nur knapp (1.400, 1.400, 1.350)', 'SELECT pg_temp.ord({G},{H},1310), pg_temp.flat({H},1290), pg_temp.pay({H},''Rate'',-15,1,''2026-01-01'',''2027-03-02'')', 'up 1310.00 > 1350 ab 2027-02-01 | G | - | 5.00 | - | 2027-04-01'),
    ('kein Auftrag, kleine Rate endet', 'SELECT pg_temp.flat({H},1450), pg_temp.pay({H},''Rate'',-50,1,''2026-01-01'',''2027-03-02'')', 'new - > 1500 ab 2027-02-01 | G | - | -1500.00 | - | 2027-04-01'),
    ('kein Auftrag, grosse Rate endet', 'SELECT pg_temp.flat({H},1500), pg_temp.pay({H},''Rate'',-300,1,''2026-01-01'',''2027-03-02'')', 'new - > 1550 ab 2027-02-01 | G | - | -1800.00 | - | 2027-04-01'),
    -- senken bleibt, wie es war: erst, wenn alle drei zu hoch sind und der Betrag danach nicht steigt
    ('zu hoch, Rate endet', 'SELECT pg_temp.ord({G},{H},2000), pg_temp.est({H},0,''2026-12-31''), pg_temp.flat({H},1500), pg_temp.pay({H},''Rate'',-300,1,''2026-01-01'',''2027-03-02'')', 'down 2000.00 > 1850 ab 2027-02-01 | G | - | 200.00 | -')
  ) x(c, setup, want) LOOP
    PERFORM pg_temp.run(c.c, '2027-01-12', c.setup, c.want);
  END LOOP;
  RAISE NOTICE 'PASS [Bedarf aendert sich gleich wieder]';
END $$;

-- Fehlt (heute 12.1.): neuer Auftrag, Quelle, vorhandenes Geld
DO $$
DECLARE c record; v_new text := 'new - > 1550 ab 2027-02-01 | G | - | -1465.98 | -'; v_ask text := 'new - > 1550 ab 2027-02-01 | - | - | -1465.98 | -';
BEGIN
  FOR c IN SELECT * FROM (VALUES
    -- 600 + 400 + 1.550 + 50 = 2.600
    ('Quelle 2.800', 'SELECT 1', v_new, 'G 250.00 - true'),
    ('Quelle 2.600', 'UPDATE finance.recurring_payments SET amount = 2600 WHERE account_id = {G} AND amount > 0', v_new, 'G 50.00 - true'),
    -- uebernommen: 2.600 = 600 + 400 + 1.550 + 50, auch die Quelle braucht keinen Auftrag
    ('Quelle 2.600, nach dem Ja', 'SELECT pg_temp.ord({G},{H},1550,''2027-02-01''), pg_temp.stmt({G},''2026-12-01'',''2026-12-31''), pg_temp.pay(pg_temp.acc(''P''),''Rente'',9000);
       UPDATE finance.recurring_payments SET amount = 2600 WHERE account_id = {G} AND amount > 0', NULL, NULL),
    ('Quelle 2.599', 'UPDATE finance.recurring_payments SET amount = 2599 WHERE account_id = {G} AND amount > 0', v_ask, 'G 49.00 - false'),
    -- 2.840 -> 2.850 > 2.800
    ('dort 640 Alltag', 'UPDATE finance.accounts SET everyday_monthly = 640 WHERE id = {G}', v_ask, 'G 10.00 - false'),
    ('Quelle 2.500', 'UPDATE finance.recurring_payments SET amount = 2500 WHERE account_id = {G} AND amount > 0', v_ask, 'G -50.00 50.00 false'),
    ('1.400 von der Quelle 2.500', 'SELECT pg_temp.ord({G},{H},1400); UPDATE finance.recurring_payments SET amount = 2500 WHERE account_id = {G} AND amount > 0',
      'up 1400.00 > 1550 ab 2027-02-01 | G | 50.00 | -65.98 | -', NULL),
    ('Alltag der Quelle geschaetzt', 'UPDATE finance.accounts SET everyday_monthly = NULL WHERE id = {G}; SELECT pg_temp.stmt({G},''2026-08-01'',''2026-08-31''), pg_temp.est({G},400,''2026-12-31'')', v_new, 'G 250.00 - true'),
    ('Alltag der Quelle unbekannt', 'UPDATE finance.accounts SET everyday_monthly = NULL WHERE id = {G}', v_ask, 'G 650.00 - false'),
    ('eigener Eingang 1.480', 'SELECT pg_temp.pay({H},''Nebenjob'',1480,27)', 'new - > 50 ab 2027-02-01 | G | - | 14.02 | -', 'G 1750.00 - true'),
    ('eigener Eingang 1.520', 'SELECT pg_temp.pay({H},''Nebenjob'',1520,27)', NULL, NULL),
    ('Gehaltskonto', 'SELECT pg_temp.pay({H},''Lohn'',2800,27)', NULL, NULL),
    ('Elterngeld bis Oktober', 'SELECT pg_temp.pay({H},''Elterngeld'',1800,14,''2026-11-01'',''2027-11-01'')', NULL, NULL),
    ('letztes Elterngeld am 14.1.', 'SELECT pg_temp.pay({H},''Elterngeld'',1800,14,''2026-11-01'',''2027-01-15'')', v_new, NULL),
    ('noch kein Auszug', 'DELETE FROM finance.bank_statements WHERE account_id = {H}', NULL, NULL),
    -- der letzte Termin kommt nicht mehr: der alte Auftrag zaehlt weder hier noch als Abgang der Quelle
    ('letzter Termin ausgelassen', 'INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (pg_temp.ord({G},{H},1400,''2020-01-01'',''2027-02-02''), ''2027-02-01'')', v_new, 'G 250.00 - true'),
    ('letzter Termin schon gebucht', 'CREATE TEMP TABLE bof_o ON COMMIT DROP AS SELECT pg_temp.ord({G},{H},1400,''2020-01-01'',''2027-02-02'') AS id;
       INSERT INTO finance.transactions (account_id, amount, transaction_date, category, group_id, recurring_payment_id, recurring_due_date) SELECT {G}, -1400, ''2027-01-11'', ''transfer'', gen_random_uuid(), id, ''2027-02-01'' FROM bof_o', v_new, 'G 250.00 - true'),
    -- Geld, das der Bot nicht kennt
    ('offener Vorschlag', 'SELECT pg_temp.sugg({G},{H},''staged'')', NULL, NULL),
    ('abgelaufener Vorschlag', 'SELECT pg_temp.sugg({G},{H},''staged'',''8 days'')', v_new, NULL),
    ('abgelehnter Vorschlag', 'SELECT pg_temp.sugg({G},{H},''declined'')', v_new, NULL),
    ('Vorschlag in die andere Richtung', 'SELECT pg_temp.sugg({H},{G},''staged'')', v_new, NULL),
    ('Uebertrag ohne Plan im Auszug', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31''), pg_temp.got({H},''2026-12-03'',1400)', NULL, NULL),
    ('Uebertrag am Tag danach', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31''), pg_temp.got({H},''2027-01-01'',1400)', NULL, NULL),
    ('Uebertrag aus einem beendeten Auftrag', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31''), pg_temp.got({H},''2026-12-01'',1400,pg_temp.ord({G},{H},1400,''2020-01-01'',''2026-12-02''))', v_new, NULL),
    ('Uebertrag vor dem letzten Auszug', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31''), pg_temp.got({H},''2026-11-30'',1400)', v_new, NULL),
    ('Uebertrag weg vom Konto', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31''), pg_temp.got({H},''2026-12-03'',-1400)', v_new, NULL),
    ('ungeklaerter Eingang 1.465,98', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31'',1465.98,0,1465.98)', NULL, NULL),
    ('ungeklaerter Eingang 1.400', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31'',1400,0,1400)', NULL, NULL),
    ('ungeklaerter Eingang 50', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31'',50,-20,30)', NULL, NULL),
    ('ungeklaerter Eingang 49,99', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31'',49.99,0,49.99)', v_new, NULL),
    -- Rest 1.380 = 1.400 nicht buchbarer Uebertrag - 20 Alltag
    ('nicht buchbarer Uebertrag 1.400', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31'',0,-20,1380)', NULL, NULL),
    ('nicht buchbar 49,99', 'SELECT pg_temp.stmt({H},''2026-12-01'',''2026-12-31'',0,0,49.99)', v_new, NULL),
    ('nur der juengste Auszug zaehlt', 'SELECT pg_temp.stmt({H},''2026-11-01'',''2026-11-30'',1400,0,1400), pg_temp.stmt({H},''2026-12-01'',''2026-12-31'')', v_new, NULL),
    -- dieses Konto gleicht selbst ein anderes aus; ein Uebertrag auf ein Sparkonto ist kein Ausgleich
    ('gleicht ein anderes aus', 'CREATE TEMP TABLE bof_k ON COMMIT DROP AS SELECT pg_temp.acc(''K'') AS id; SELECT pg_temp.flat(id,50), pg_temp.ord({H},id,100) FROM bof_k', NULL, NULL),
    ('spart auf ein anderes', 'SELECT pg_temp.ord({H},pg_temp.acc(''K''),100), pg_temp.pay({G},''Lohn 2'',500,27)', 'new - > 1650 ab 2027-02-01 | G | - | -1565.98 | -', 'G 650.00 - true'),
    -- Auswahl: von den reichenden das mit dem hoechsten Eingang; gezeigt wird zuerst das mit dem meisten Rest
    ('zwei reichen', 'SELECT pg_temp.pay(pg_temp.acc(''P''),''Rente'',2700,27); UPDATE finance.accounts SET everyday_monthly = 0 WHERE name = ''P'' AND status = ''active''', v_new, 'P 1150.00 - true, G 250.00 - true'),
    ('nicht erlaubte Quellen', 'SELECT pg_temp.pay(pg_temp.acc(''Kind'',''EUR'',''cash'',''__bof_kind__''),''Rente'',9000), pg_temp.acc(''Tagesgeld''), pg_temp.pay(pg_temp.acc(''CHF'',''CHF''),''Rente'',9000),
       pg_temp.pay(pg_temp.acc(''Boerse'',''EUR'',''wallet''),''Rente'',9000), pg_temp.pay(pg_temp.acc(''Zu''),''Rente'',9000); UPDATE finance.accounts SET status = ''closed'' WHERE name = ''Zu''', v_new, 'G 250.00 - true'),
    ('Zahlkonto ohne Einkommen', 'DELETE FROM finance.recurring_payments WHERE account_id = {G} AND amount > 0', v_ask, 'G -2550.00 2550.00 false'),
    ('keine erlaubte Quelle', 'UPDATE finance.accounts SET status = ''closed'' WHERE id = {G}', NULL, NULL),
    ('Quelle ohne Kurs', 'SELECT pg_temp.pay(pg_temp.acc(''X'',''CHF''),''Franken'',-100,1,''2020-01-01'',NULL,1,''month'',{G})', NULL, NULL)
  ) x(c, setup, want, src) LOOP
    PERFORM pg_temp.run(c.c, '2027-01-12', c.setup, c.want, c.src);
  END LOOP;
  RAISE NOTICE 'PASS [Fehlt]';
END $$;

-- Felder fuer Karte und Antwort; zwei Konten mit einer Quelle stehen beide in der Liste
DO $$
DECLARE h int; g int; k int; v_old int; v_new int; r jsonb;
BEGIN
  h := pg_temp.acc('H'); g := pg_temp.acc('G'); k := pg_temp.acc('K');
  PERFORM pg_temp.pay(h, 'Miete', -1465.98), pg_temp.pay(k, 'Kita', -350), pg_temp.pay(g, 'Gehalt', 2800), pg_temp.pay(g, 'Ausgaben', -600), pg_temp.stmt(h, '2026-09-01', '2026-09-30'), pg_temp.stmt(k, '2026-09-01', '2026-09-30');
  UPDATE finance.accounts SET everyday_monthly = 400 WHERE id = g;
  v_old := pg_temp.ord(g, h, 1400, '2020-01-01', NULL, 5);
  v_new := pg_temp.change(v_old, '2026-06-05', -1300);
  r := finance.fn_balance_order_findings('2027-01-12');
  IF r IS DISTINCT FROM jsonb_build_object('ok', true, 'items', jsonb_build_array(
       jsonb_build_object('account_id', h, 'direction', 'up', 'currency', 'EUR', 'on_date', '2027-02-05', 'day', 5, 'old_amount', 1300.00, 'new_amount', 1550, 'order_root_id', v_old, 'order_head_id', v_new,
                          'source_account_id', g, 'source_short', NULL, 'sources', '[]'::jsonb, 'outflow', 1465.98, 'inflow', 1300.00, 'buffer_now', -165.98, 'cause', NULL, 'calc_on', '2027-02-05'),
       -- 350 + 50 = 400; die Quelle traegt den heutigen Auftrag: 2.800 - 600 - 1.300 - 400 - 400 = 100
       jsonb_build_object('account_id', k, 'direction', 'new', 'currency', 'EUR', 'on_date', '2027-02-01', 'day', 1, 'old_amount', NULL, 'new_amount', 400, 'order_root_id', NULL, 'order_head_id', NULL,
                          'source_account_id', g, 'source_short', NULL, 'sources', -- H steht nicht zur Wahl: Es wird selbst per Ausgleich versorgt
                            jsonb_build_array(jsonb_build_object('account_id', g, 'income', 2800.00, 'left', 100.00, 'short', NULL, 'enough', true)),
                          'outflow', 350.00, 'inflow', 0, 'buffer_now', -350.00, 'cause', NULL, 'calc_on', '2027-02-01'))) THEN
    RAISE EXCEPTION 'FAIL [Felder]: %', r; END IF;
  -- nur ein Konto: derselbe Fund, sonst nichts
  IF finance.fn_balance_order_findings('2027-01-12', k) IS DISTINCT FROM jsonb_build_object('ok', true, 'items', jsonb_build_array(r->'items'->1)) THEN
    RAISE EXCEPTION 'FAIL [ein Konto]: %', finance.fn_balance_order_findings('2027-01-12', k); END IF;
  -- endet der Auftrag auf H (letzter Termin 5. Januar), steht H wieder zur Wahl, obwohl es ebenso wenig reicht
  UPDATE finance.recurring_payments SET valid_to = '2027-01-06' WHERE id = v_new;
  IF (SELECT array_agg((e->>'account_id')::int ORDER BY e->>'account_id') FROM jsonb_array_elements(finance.fn_balance_order_findings('2027-01-12', k)->'items'->0->'sources') e)
     IS DISTINCT FROM (SELECT array_agg(x ORDER BY x::text) FROM unnest(ARRAY[g, h]) x) THEN
    RAISE EXCEPTION 'FAIL [versorgtes Konto]: %', finance.fn_balance_order_findings('2027-01-12', k); END IF;
  RAISE NOTICE 'PASS [Felder]';
END $$;
ROLLBACK;
