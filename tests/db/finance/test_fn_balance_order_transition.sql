-- tests/db/finance/test_fn_balance_order_transition.sql
-- finance.fn_balance_order_findings im Uebergang: etwas beginnt, endet, wechselt Tag oder Betrag. Je Fall mehrere Tage davor, um den Wechsel und danach,
--   einmal ohne Antwort und einmal mit „Ja“ auf jede Frage (asks = so viele Fragen sind dann richtig). Alle Abweichungen stehen zusammen im Fehler.
--   Aufbau: {H} = Haushaltskonto mit 1.465,98 im Monat und geschaetztem Alltag 60 (Auszug bis 12 Tage vor heute), {G} = Girokonto mit 2.800 Gehalt am 27.,
--   600 Zahlungen und 400 festem Alltag. Soll wie in test_fn_balance_order_findings.sql, NULL = keine Frage.
--   Regel: erhoeht wird auf den kleineren Betrag aus der ersten und der dritten Ausfuehrung, gesenkt auf den der ersten, und nur, wenn die zwei danach hoechstens so viel
--   brauchen. Beim Senken zaehlt Geld erst, wenn es einmal da war.
-- Werte erfunden.
BEGIN;
UPDATE finance.accounts SET status = 'closed';

CREATE FUNCTION pg_temp.acc(p_name text) RETURNS int LANGUAGE sql AS $$
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES (p_name, 'cash', 'EUR', 'active') RETURNING id $$;
CREATE FUNCTION pg_temp.pay(p_acc int, p_name text, p_amount numeric, p_dom int DEFAULT 1, p_from date DEFAULT '2020-01-01', p_to date DEFAULT NULL,
                            p_n int DEFAULT 1, p_unit text DEFAULT 'month', p_target int DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int;
BEGIN
  v_id := finance.fn_add_recurring_payment(p_acc, p_amount, p_name, p_n::smallint, p_unit::finance.schedule_unit, CASE WHEN p_unit = 'week' THEN NULL ELSE p_dom END::smallint,
            CASE WHEN p_unit = 'week' THEN p_from ELSE (date_trunc('month', p_from) + make_interval(days => p_dom - 1))::date END, p_from, p_to, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = p_target WHERE id = v_id AND p_target IS NOT NULL;
  RETURN v_id;
END $$;
CREATE FUNCTION pg_temp.ord(p_from int, p_to int, p_amount numeric, p_start date DEFAULT '2020-01-01', p_dom int DEFAULT 1) RETURNS int LANGUAGE sql AS $$
  SELECT pg_temp.pay(p_from, 'Ausgleich ' || p_amount, -p_amount, p_dom, p_start, NULL, 1, 'month', p_to) $$;
-- -1 = Monatsletzter, -2 = vorletzter Tag
CREATE FUNCTION pg_temp.dom(p_rp int, p_dom int) RETURNS int LANGUAGE sql AS $$
  UPDATE finance.recurring_payments SET schedule_day_of_month = p_dom WHERE id = p_rp RETURNING id $$;
CREATE FUNCTION pg_temp.change(p_rp int, p_on date, p_amount numeric) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int; r finance.recurring_payments%ROWTYPE;
BEGIN
  UPDATE finance.recurring_payments SET valid_to = p_on WHERE id = p_rp RETURNING * INTO r;
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_interval, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, predecessor_id)
  VALUES (r.name, r.account_id, r.target_account_id, p_amount, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.first_payment_date, p_on, r.id) RETURNING id INTO v_id;
  RETURN v_id;
END $$;
-- Buchungstag verschieben mit den Grenzen der Schreib-fn
CREATE FUNCTION pg_temp.shift(p_rp int, p_from date, p_dom int) RETURNS void LANGUAGE plpgsql AS $$
DECLARE s record; v_id int;
BEGIN
  SELECT * INTO STRICT s FROM finance.fn_recurring_day_shift(p_rp, p_from, p_dom::smallint);
  v_id := pg_temp.change(p_rp, s.start_date, (SELECT amount FROM finance.recurring_payments WHERE id = p_rp));
  UPDATE finance.recurring_payments SET schedule_day_of_month = p_dom, first_payment_date = s.new_anchor WHERE id = v_id;
END $$;
CREATE FUNCTION pg_temp.miete(p_acc int) RETURNS int LANGUAGE sql AS $$ SELECT id FROM finance.recurring_payments WHERE account_id = p_acc AND name = 'Miete' $$;
-- Sparziel mit Rate auf das Haushaltskonto und Sparplan von dort
CREATE FUNCTION pg_temp.goal(h int, g int, p_from date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_dep int; v_goal int;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('D', 'stocks_depot', 'EUR', 'active', h) RETURNING id INTO v_dep;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, recurring_payment_id)
  VALUES ('__bot Reise', 50000, '2040-01-01', pg_temp.pay(g, 'Rate', -100, 1, p_from, NULL, 1, 'month', h)) RETURNING id INTO v_goal;
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id, savings_goal_id)
  VALUES ('__bot Plan', v_dep, 'BOT1', 'Welt ETF', pg_temp.pay(h, 'Sparplan', -100, 1, p_from), v_goal);
END $$;
-- Gehalt 2.800 am 1. bis 1.2., danach 2.900 als eigene Zahlung ab p_start
CREATE FUNCTION pg_temp.job(g int, p_start date DEFAULT '2027-03-01') RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  DELETE FROM finance.recurring_payments WHERE account_id = g AND amount > 0;
  PERFORM pg_temp.pay(g, 'Gehalt alt', 2800, 1, '2020-01-01', '2027-02-02'), pg_temp.pay(g, 'Gehalt neu', 2900, extract(day FROM p_start)::int, p_start);
END $$;
-- eine Zahlung faellt im Maerz aus: Ende am 1.3., neues Glied ab 1.4.
CREATE FUNCTION pg_temp.gap(p_rp int) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM pg_temp.change(p_rp, '2027-04-01', (SELECT amount FROM finance.recurring_payments WHERE id = p_rp));
  UPDATE finance.recurring_payments SET valid_to = '2027-03-01' WHERE id = p_rp;
END $$;
-- Sparplan 100 am 15. ab 15.1., bezahlt aus Ziel-Geld auf dem Haushaltskonto
CREATE FUNCTION pg_temp.saved(h int, p_money numeric) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_dep int; v_goal int;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('D', 'stocks_depot', 'EUR', 'active', h) RETURNING id INTO v_dep;
  INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('__bot Reise', 50000, '2040-01-01') RETURNING id INTO v_goal;
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id, savings_goal_id)
  VALUES ('__bot Plan', v_dep, 'BOT1', 'Welt ETF', pg_temp.pay(h, 'Sparplan', -100, 15, '2027-01-15'), v_goal);
  INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_goal, h, p_money, 'manual');
END $$;
-- die Kaeufe bis p_day sind gebucht und haben Ziel-Geld verbraucht (als erledigt gemerkt statt gebucht: est loescht alle Buchungen)
CREATE FUNCTION pg_temp.bought(h int, p_day date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  FOR r IN SELECT sp.savings_goal_id AS goal, rp.id, d FROM finance.savings_plans sp JOIN finance.recurring_payments rp ON rp.id = sp.recurring_payment_id AND rp.account_id = h
            CROSS JOIN LATERAL finance.fn_schedule_occurrences(rp.first_payment_date, 1, 'month', rp.schedule_day_of_month, NULL, rp.valid_from, p_day) d
            WHERE sp.savings_goal_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips k WHERE k.recurring_payment_id = rp.id AND k.due_date = d) ORDER BY d LOOP
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (r.id, r.d);
    INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind)
    SELECT r.goal, h, -LEAST(100, s.share_native), 'manual' FROM finance.savings_goal_account_share s WHERE s.goal_id = r.goal AND s.account_id = h AND s.share_native > 0;
  END LOOP;
END $$;
-- Auszug mit 60 im Monat Alltag; der gebuchte Rest gehoert dazu, sonst gilt der Auszug als ungeklaert
CREATE FUNCTION pg_temp.est(h int, p_to date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_id int; v_out numeric := round(-60 * 61 / 30.4375, 2);
BEGIN
  DELETE FROM finance.transactions WHERE account_id = h;
  DELETE FROM finance.bank_statements WHERE account_id = h;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (h, '2026-09-01', '2026-09-30', 0, 0, 'EUR', 1, 0, 0, 0);
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (h, p_to - 60, p_to, 0, 0, 'EUR', 1, 0, v_out, 0) RETURNING id INTO v_id;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, bank_statement_id) VALUES (h, v_out, p_to, 'reconciliation', v_id);
END $$;
CREATE FUNCTION pg_temp.txt(i jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT (i->>'direction') || ' ' || COALESCE(i->>'old_amount', '-') || ' > ' || (i->>'new_amount') || ' ab ' || (i->>'on_date')
         || ' | ' || COALESCE((SELECT a.name FROM finance.accounts a WHERE a.id = (i->>'source_account_id')::int), '-')
         || ' | ' || COALESCE(i->>'source_short', '-') || ' | ' || (i->>'buffer_now')
         || ' | ' || COALESCE((i->'cause'->>'name') || ' ' || (i->'cause'->>'monthly') || ' ab ' || (i->'cause'->>'from'), '-')
         || CASE WHEN i->>'calc_on' <> i->>'on_date' THEN ' | ' || (i->>'calc_on') ELSE '' END $$;

-- Antworten je Tag in der Reihenfolge von p_days; p_yes = jede Frage wird uebernommen, die spaeteren Tage sehen den neuen Auftrag
CREATE FUNCTION pg_temp.walk(p_case text, p_setup text, p_days date[], p_yes boolean) RETURNS text[] LANGUAGE plpgsql AS $$
DECLARE h int; g int; d date; r jsonb; i jsonb; v_out text[] := '{}'; v_est text;
BEGIN
  BEGIN
    h := pg_temp.acc('H'); g := pg_temp.acc('G');
    PERFORM pg_temp.pay(h, 'Miete', -1180), pg_temp.pay(h, 'Strom', -96, 5), pg_temp.pay(h, 'Kfz', -1020, 10, '2020-09-01', NULL, 1, 'year'),
            pg_temp.pay(h, 'Sportverein', -39.90, 15), pg_temp.pay(h, 'Internet', -39.10, 20), pg_temp.pay(h, 'Streaming', -14.99, 12), pg_temp.pay(h, 'Musik', -10.99, 28),
            pg_temp.pay(g, 'Gehalt', 2800, 27), pg_temp.pay(g, 'Ausgaben', -600, 3);
    UPDATE finance.accounts SET everyday_monthly = 400 WHERE id = g;
    EXECUTE replace(replace(p_setup, '{H}', h::text), '{G}', g::text);
    ANALYZE finance.recurring_payments;   -- ohne Statistik laeuft fn_recurring_lineage je Zeile der Tabelle
    FOREACH d IN ARRAY p_days LOOP
      PERFORM pg_temp.est(h, d - 12), pg_temp.bought(h, d);
      v_est := finance.fn_balance_order_need(h, d, d)->>'everyday_estimate';
      IF v_est::numeric <> 60 THEN RAISE EXCEPTION 'FAIL [% Aufbau]: Alltag % am %', p_case, v_est, d; END IF;
      r := finance.fn_balance_order_findings(d);
      SELECT e INTO i FROM jsonb_array_elements(r->'items') e WHERE (e->>'account_id')::int = h;
      IF jsonb_array_length(r->'items') <> (i IS NOT NULL)::int THEN RAISE EXCEPTION 'FAIL [% Anzahl am %]: %', p_case, d, r; END IF;
      v_out := v_out || pg_temp.txt(i);
      IF p_yes AND i->>'direction' = 'new' THEN
        PERFORM pg_temp.ord(g, h, (i->>'new_amount')::numeric, (i->>'on_date')::date);
      ELSIF p_yes AND i IS NOT NULL THEN
        PERFORM pg_temp.change((i->>'order_head_id')::int, (i->>'on_date')::date, -(i->>'new_amount')::numeric);
      END IF;
    END LOOP;
    RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  RETURN v_out;
END $$;

CREATE TEMP TABLE bot_case (n text PRIMARY KEY, setup text NOT NULL, asks int NOT NULL) ON COMMIT DROP;
CREATE TEMP TABLE bot_day (n text NOT NULL REFERENCES bot_case, today date NOT NULL, want text, PRIMARY KEY (n, today)) ON COMMIT DROP;

INSERT INTO bot_case VALUES
  -- davor 1.515,98, danach 1.815,98 - 300 = 1.515,98: immer 1.550
  ('1 Kita und zweiter Auftrag', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.pay({H},''Kita'',-300,1,''2027-04-01''), pg_temp.ord({G},{H},300,''2027-04-01'')', 0),
  ('1b Kita und neuer Eingang', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.pay({H},''Kita'',-300,1,''2027-04-01''), pg_temp.pay({H},''Nebenjob'',300,1,''2027-04-01'')', 0),
  -- die Rate bezahlt den Plan ganz: immer 1.515,98
  ('2 Sparplan und Rate', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.goal({H},{G},''2027-03-01'')', 0),
  -- an der Quelle bleiben 2.800 - 600 - 400 - 1.550 = 250, mit dem neuen Gehalt 350
  ('3 Jobwechsel, Auftrag 1.400', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.job({G})', 1),
  ('3b Jobwechsel, Auftrag fehlt', 'SELECT pg_temp.job({G})', 1),
  ('3c Gehalt ab 27.3., Auftrag 1.400', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.job({G},''2027-03-27'')', 1),
  ('3d Gehalt ab 27.3., Auftrag fehlt', 'SELECT pg_temp.job({G},''2027-03-27'')', 1),
  -- ab 1.3. (Fenster bis 4.4.) kommt einmal gar kein Gehalt: kein gelber Streifen, aber auch kein Vorschlag fuer die Quelle
  ('3e Gehalt ab 27.4., Auftrag 1.400', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.job({G},''2027-04-27'')', 1),
  ('3f Gehalt ab 27.4., Auftrag fehlt', 'SELECT pg_temp.job({G},''2027-04-27'')', 1),
  -- letztmals am 27.2., dann fehlen 600 + 400 + 1.550 = 2.550
  ('3g Gehalt endet, Auftrag 1.400', 'SELECT pg_temp.ord({G},{H},1400); UPDATE finance.recurring_payments SET valid_to = ''2027-02-28'' WHERE account_id = {G} AND amount > 0', 1),
  ('3h Gehalt endet, Auftrag fehlt', 'UPDATE finance.recurring_payments SET valid_to = ''2027-02-28'' WHERE account_id = {G} AND amount > 0', 1),
  ('4 Miete vom 1. auf den 15.', 'SELECT pg_temp.ord({G},{H},1550,''2020-01-01'',5), pg_temp.shift(pg_temp.miete({H}),''2027-03-10'',15)', 0),
  -- der 30.3. liegt vor der Ausfuehrung am 31.3., der 30.5. vor der am 31.5.: 1.515,98 - 150 = 1.365,98
  ('5 Monatsletzter, Geld am 30.3.', 'SELECT pg_temp.dom(pg_temp.ord({G},{H},1400),-1), pg_temp.dom(pg_temp.ord({G},{H},150,''2027-03-01''),-2)', 0),
  ('5b Monatsletzter, Geld am 30.5.', 'SELECT pg_temp.dom(pg_temp.ord({G},{H},1400),-1), pg_temp.dom(pg_temp.ord({G},{H},150,''2027-05-01''),-2)', 0),
  -- 28.2. bis 27.3.: 1.515,98 - 300 = 1.215,98; mit 600 sind es 915,98
  ('6 Nebenjob steigt am 30.3.', 'SELECT pg_temp.ord({G},{H},1250,''2020-01-01'',28), pg_temp.change(pg_temp.dom(pg_temp.pay({H},''Nebenjob'',300),-2),''2027-03-30'',600)', 1),
  -- 100 x 30,4375 / 7 = 434,82 im Monat: 1.515,98 - 434,82 = 1.081,16
  ('7 Wochen-Eingang ab 29.3.', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.pay({H},''Nebenjob'',100,1,''2027-03-29'',NULL,1,''week'')', 1),
  -- 1.565,98 + 50 = 1.615,98 -> 1.650, solange Ziel-Geld den Plan bezahlt 1.550. Von 300 sind nach dem 15.3. nichts mehr da
  ('8 Ziel-Geld reicht fuer drei Kaeufe', 'SELECT pg_temp.ord({G},{H},1650), pg_temp.saved({H},300)', 0),
  -- 600 reichen bis zum 15.6.: senken geht, erhoeht wird erst zum 1.7.
  ('8b Ziel-Geld reicht fuer sechs Kaeufe', 'SELECT pg_temp.ord({G},{H},1650), pg_temp.saved({H},600)', 2),
  -- 1.2.: 1.645,98 + 50 -> 1.700, 1.3.: 1.605,98 -> 1.650, 1.4.: 1.515,98 -> 1.550: still, bis die Raten vorbei sind
  ('9 zwei Ratenkaeufe laufen aus', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay({H},''Ratenkauf 1'',-90,15,''2026-12-01'',''2027-02-16''), pg_temp.pay({H},''Ratenkauf 2'',-90,15,''2027-01-01'',''2027-03-16'')', 1),
  -- 1.2.: 1.550, 1.3. (Fenster bis 4.4.): 1.600, ab 1.4. (bis 4.5.): 1.615,98 -> 1.650: still, bis beide mitzaehlen
  ('9b zwei Zahlungen kommen dazu', 'SELECT pg_temp.ord({G},{H},2500), pg_temp.pay({H},''Kurs 1'',-50,1,''2027-04-01''), pg_temp.pay({H},''Kurs 2'',-50,1,''2027-05-01'')', 1),
  -- ab 1.4. 1.515,98 - 300 = 1.215,98, davor mit 600 nur 915,98
  ('10 Nebenjob sinkt ab 1.4.', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.change(pg_temp.pay({H},''Nebenjob'',600),''2027-04-01'',300)', 1),
  ('11 erster Termin uebersprungen', 'SELECT pg_temp.ord({G},{H},1550); INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (pg_temp.pay({H},''Nebenjob'',300,1,''2027-04-01''), ''2027-04-01'')', 1),
  -- ab 1.4. (Fenster bis 4.5.) 1.665,98 -> 1.700
  ('a Kita ab 15.4. eingetragen', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.pay({H},''Kita'',-150,15,''2027-04-15'')', 0),
  ('b Ratenkauf nur noch bis 15.2.', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.pay({H},''Ratenkauf'',-150,15,''2026-01-01'',''2027-02-16'')', 0),
  -- 1.215,98, ab dem Fenster mit dem 27.4. 1.015,98
  ('c Nebenjob 300, ab 27.4. 500', 'SELECT pg_temp.ord({G},{H},1200), pg_temp.change(pg_temp.pay({H},''Nebenjob'',300,27),''2027-04-27'',500)', 1),
  -- 1.815,98, im Maerz 1.515,98
  ('d Kita setzt im Maerz aus', 'SELECT pg_temp.ord({G},{H},1850), pg_temp.gap(pg_temp.pay({H},''Kita'',-300,15))', 0),
  ('d2 Nebenjob setzt im Maerz aus', 'SELECT pg_temp.ord({G},{H},1250), pg_temp.gap(pg_temp.pay({H},''Nebenjob'',300,15))', 0),
  ('e Auftrag gerade erhoeht', 'SELECT pg_temp.change(pg_temp.ord({G},{H},1400),''2027-02-01'',-1550)', 0),
  ('e2 Auftrag ganz neu', 'SELECT pg_temp.ord({G},{H},1550,''2027-02-01'')', 0),
  -- 2.300 + 900 / 3 = 2.600, gebraucht werden 2.550. Nur ein Uebertrag: Gehalt je Quartal ist an keinem Konto regelmaessiges Geld
  ('f Quartals-Uebertrag auf die Quelle', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay(pg_temp.acc(''P''),''Uebertrag'',-900,1,''2020-02-01'',NULL,3,''month'',{G}); UPDATE finance.recurring_payments SET amount = 2300 WHERE account_id = {G} AND amount > 0', 1),
  ('g zweiter Auftrag ab 1.9.', 'SELECT pg_temp.ord({G},{H},700), pg_temp.ord({G},{H},1550,''2027-09-01'')', 1),
  ('g2 einziger Auftrag ab 1.9.', 'SELECT pg_temp.ord({G},{H},1550,''2027-09-01'')', 0),
  -- 1.815,98; an der Quelle fehlen 600 + 400 + 1.850 - 2.800 = 50
  ('M1 neue Zahlung ab 1.4.', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.pay({H},''Kita'',-300,1,''2027-04-01'')', 1),
  ('M2 Miete 1.230 ab 1.4.', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.change(pg_temp.miete({H}),''2027-04-01'',-1230)', 1),
  ('M3 Ratenkauf bis 15.3.', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.pay({H},''Ratenkauf'',-150,15,''2026-01-01'',''2027-03-16'')', 1),
  ('M4 neuer Eingang ab 1.4.', 'SELECT pg_temp.ord({G},{H},1550), pg_temp.pay({H},''Nebenjob'',300,1,''2027-04-01'')', 1),
  -- letztmals am 14.3., das zaehlt noch zur Ausfuehrung am 1.3.: gefragt wird, sobald die vom 1.4. die naechste ist
  ('E1 Elterngeld endet, Auftrag 1.400', 'SELECT pg_temp.ord({G},{H},1400), pg_temp.pay({H},''Elterngeld'',1800,14,''2026-01-01'',''2027-03-15'')', 1),
  ('E2 Elterngeld endet, Auftrag fehlt', 'SELECT pg_temp.pay({H},''Elterngeld'',1800,14,''2026-01-01'',''2027-03-15'')', 1),
  -- 1.515,98 - 300 = 1.215,98, ab 1.4. ganz: zweimal hoch, nie zurueck
  ('E3 Zuschuss 300 endet, Auftrag 1.000', 'SELECT pg_temp.ord({G},{H},1000), pg_temp.pay({H},''Zuschuss'',300,14,''2026-01-01'',''2027-03-15'')', 2),
  -- zu hoch ist der Auftrag auch ohne den Zuschuss, gesenkt wird trotzdem erst nach dessen letztem Termin
  ('E4 Zuschuss 300 endet, Auftrag 1.700', 'SELECT pg_temp.ord({G},{H},1700), pg_temp.pay({H},''Zuschuss'',300,14,''2026-01-01'',''2027-03-15'')', 1),
  ('E5 zweiter Auftrag 300 endet, Auftrag 1.000', 'SELECT pg_temp.ord({G},{H},1000), pg_temp.pay({G},''Zuschuss'',-300,1,''2020-01-01'',''2027-03-02'',1,''month'',{H})', 2);

INSERT INTO bot_day (n, today, want)
SELECT c, d::date, NULL FROM (VALUES
  ('1 Kita und zweiter Auftrag',      '{2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-26,2027-02-27,2027-03-12,2027-03-29,2027-03-30,2027-04-12}'::text[]),
  ('1b Kita und neuer Eingang',       '{2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-26,2027-02-27,2027-03-12,2027-03-29,2027-03-30,2027-04-12}'),
  ('2 Sparplan und Rate',             '{2026-12-12,2026-12-29,2026-12-30,2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-26,2027-02-27,2027-03-12}'),
  ('4 Miete vom 1. auf den 15.',      '{2027-02-01,2027-02-02,2027-02-03,2027-02-12,2027-03-02,2027-03-03,2027-03-12,2027-04-02,2027-04-03,2027-04-16}'),
  ('5 Monatsletzter, Geld am 30.3.',  '{2027-01-29,2027-02-12,2027-02-25,2027-02-26,2027-03-12,2027-03-28,2027-03-29,2027-04-12}'),
  ('5b Monatsletzter, Geld am 30.5.', '{2027-03-29,2027-04-12,2027-04-27,2027-04-28,2027-05-12,2027-05-28,2027-05-29,2027-06-12}'),
  ('6 Nebenjob steigt am 30.3.',      '{2027-01-12,2027-01-26,2027-02-12,2027-02-25,2027-02-26,2027-03-12,2027-03-25,2027-03-26,2027-03-29}'),
  ('7 Wochen-Eingang ab 29.3.',       '{2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-26,2027-02-27,2027-03-12,2027-03-28}'),
  ('8 Ziel-Geld reicht fuer drei Kaeufe', '{2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-27,2027-03-12,2027-03-16,2027-03-30,2027-04-12}'),
  ('8b Ziel-Geld reicht fuer sechs Kaeufe', '{2027-03-30,2027-05-30}'),
  ('9b zwei Zahlungen kommen dazu',   '{2027-01-12,2027-01-29,2027-01-30,2027-02-12}'),
  ('10 Nebenjob sinkt ab 1.4.',       '{2027-01-12,2027-01-29,2027-01-30,2027-02-12}'),
  ('11 erster Termin uebersprungen',  '{2027-01-30,2027-02-27,2027-03-30,2027-04-01,2027-04-12,2027-04-30}'),
  ('a Kita ab 15.4. eingetragen',     '{2026-12-30,2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-27,2027-03-12,2027-04-12}'),
  ('b Ratenkauf nur noch bis 15.2.',  '{2026-12-12,2026-12-30,2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-03-12}'),
  ('c Nebenjob 300, ab 27.4. 500',    '{2026-12-30,2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-27,2027-03-12,2027-04-12,2027-04-26}'),
  ('d Kita setzt im Maerz aus',       '{2026-12-12,2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-27,2027-03-12,2027-04-12}'),
  ('d2 Nebenjob setzt im Maerz aus',  '{2026-12-12,2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-27,2027-03-12,2027-04-12}'),
  ('e Auftrag gerade erhoeht',        '{2027-01-12,2027-01-13,2027-01-29,2027-01-30,2027-02-12}'),
  ('e2 Auftrag ganz neu',             '{2027-01-12,2027-01-13,2027-01-29,2027-01-30,2027-02-12}'),
  ('g zweiter Auftrag ab 1.9.',       '{2027-05-12,2027-06-12}'),
  ('g2 einziger Auftrag ab 1.9.',     '{2027-01-12,2027-03-12,2027-07-12,2027-07-29,2027-08-12}'),
  ('M1 neue Zahlung ab 1.4.',         '{2027-01-12,2027-01-29}'),
  ('M2 Miete 1.230 ab 1.4.',          '{2027-01-30,2027-02-12,2027-02-26}'),
  ('M3 Ratenkauf bis 15.3.',          '{2027-01-30,2027-02-12,2027-02-26}'),
  ('M4 neuer Eingang ab 1.4.',        '{2027-01-12,2027-01-29,2027-01-30,2027-02-12,2027-02-26,2027-02-27,2027-03-12,2027-03-29,2027-03-30,2027-03-31}'),
  ('E1 Elterngeld endet, Auftrag 1.400', '{2027-01-12,2027-01-30,2027-02-12,2027-02-26}'),
  ('E2 Elterngeld endet, Auftrag fehlt', '{2027-01-12,2027-01-30,2027-02-12,2027-02-26}'),
  ('E4 Zuschuss 300 endet, Auftrag 1.700', '{2027-01-12,2027-01-30,2027-02-26,2027-02-27,2027-03-11}')) x(c, days) CROSS JOIN LATERAL unnest(days) d;
INSERT INTO bot_day (n, today, want)
SELECT c, d::date, replace(want, '{S}', d2) FROM (VALUES
  ('6 Nebenjob steigt am 30.3.',   'down 1250.00 > 950 ab {S} | G | - | 384.02 | -', '{2027-03-30,2027-04-12}'::text[], '2027-04-28'),
  ('7 Wochen-Eingang ab 29.3.',    'down 1550.00 > 1100 ab {S} | G | - | 518.84 | -', '{2027-03-29}', '2027-04-01'),
  ('7 Wochen-Eingang ab 29.3.',    'down 1550.00 > 1100 ab {S} | G | - | 518.84 | -', '{2027-03-30,2027-04-12}', '2027-05-01'),
  ('8b Ziel-Geld reicht fuer sechs Kaeufe', 'down 1650.00 > 1550 ab {S} | G | - | 184.02 | -', '{2027-01-12}', '2027-02-01'),
  ('8b Ziel-Geld reicht fuer sechs Kaeufe', 'down 1650.00 > 1550 ab {S} | G | - | 184.02 | -', '{2027-01-30}', '2027-03-01'),
  ('8b Ziel-Geld reicht fuer sechs Kaeufe', 'down 1650.00 > 1550 ab {S} | G | - | 184.02 | -', '{2027-02-27}', '2027-04-01'),
  -- 1.645,98 und 1.555,98 statt 1.465,98: 1.700, 1.650, 1.550
  ('9 zwei Ratenkaeufe laufen aus', 'up 1400.00 > 1550 ab {S} | G | - | -245.98 | - | 2027-04-01', '{2027-01-12,2027-01-29}', '2027-02-01'),
  ('9 zwei Ratenkaeufe laufen aus', 'up 1400.00 > 1550 ab {S} | G | - | -155.98 | - | 2027-05-01', '{2027-01-30,2027-02-12}', '2027-03-01'),
  ('9 zwei Ratenkaeufe laufen aus', 'up 1400.00 > 1550 ab {S} | G | - | -65.98 | -', '{2027-02-27,2027-03-12}', '2027-04-01'),
  ('9b zwei Zahlungen kommen dazu', 'down 2500.00 > 1650 ab {S} | G | - | 934.02 | -', '{2027-02-27,2027-03-12}', '2027-04-01'),
  ('10 Nebenjob sinkt ab 1.4.',    'down 1550.00 > 1250 ab {S} | G | - | 384.02 | -', '{2027-02-27,2027-03-12}', '2027-04-01'),
  ('10 Nebenjob sinkt ab 1.4.',    'down 1550.00 > 1250 ab {S} | G | - | 384.02 | -', '{2027-04-12}', '2027-05-01'),
  ('11 erster Termin uebersprungen', 'down 1550.00 > 1250 ab {S} | G | - | 384.02 | -', '{2027-05-01,2027-05-12}', '2027-06-01'),
  ('c Nebenjob 300, ab 27.4. 500', 'down 1200.00 > 1050 ab {S} | G | - | 234.02 | -', '{2027-04-27,2027-04-28}', '2027-05-01'),
  ('c Nebenjob 300, ab 27.4. 500', 'down 1200.00 > 1050 ab {S} | G | - | 234.02 | -', '{2027-05-12}', '2027-06-01'),
  ('f Quartals-Uebertrag auf die Quelle', 'up 1400.00 > 1550 ab {S} | G | - | -65.98 | -', '{2026-12-12}', '2027-01-01'),
  ('f Quartals-Uebertrag auf die Quelle', 'up 1400.00 > 1550 ab {S} | G | - | -65.98 | -', '{2027-01-12,2027-01-29}', '2027-02-01'),
  ('f Quartals-Uebertrag auf die Quelle', 'up 1400.00 > 1550 ab {S} | G | - | -65.98 | -', '{2027-01-30,2027-02-12}', '2027-03-01'),
  ('f Quartals-Uebertrag auf die Quelle', 'up 1400.00 > 1550 ab {S} | G | - | -65.98 | -', '{2027-02-27,2027-03-12}', '2027-04-01'),
  ('g zweiter Auftrag ab 1.9.',    'up 700.00 > 1550 ab {S} | G | - | -765.98 | -', '{2027-01-12,2027-01-29}', '2027-02-01'),
  ('g zweiter Auftrag ab 1.9.',    'up 700.00 > 1550 ab {S} | G | - | -765.98 | -', '{2027-01-30}', '2027-03-01'),
  -- 1.515,98 - 700 = 815,98; nach dem Ja waere der Rest negativ
  ('g zweiter Auftrag ab 1.9.',    'down 1550.00 > 850 ab {S} | G | - | 784.02 | -', '{2027-09-12}', '2027-10-01'),
  -- die Zahlung am 1.4. zaehlt schon zur Ausfuehrung davor
  ('M1 neue Zahlung ab 1.4.',      'up 1550.00 > 1850 ab {S} | G | 50.00 | -215.98 | -', '{2027-01-30,2027-02-12,2027-02-26}', '2027-03-01'),
  ('M1 neue Zahlung ab 1.4.',      'up 1550.00 > 1850 ab {S} | G | 50.00 | -215.98 | -', '{2027-02-27,2027-03-12,2027-03-29}', '2027-04-01'),
  ('M1 neue Zahlung ab 1.4.',      'up 1550.00 > 1850 ab {S} | G | 50.00 | -215.98 | -', '{2027-03-30,2027-04-12}', '2027-05-01'),
  ('M2 Miete 1.230 ab 1.4.',       'up 1550.00 > 1600 ab {S} | G | - | 34.02 | -', '{2027-02-27,2027-03-12,2027-03-29}', '2027-04-01'),
  ('M2 Miete 1.230 ab 1.4.',       'up 1550.00 > 1600 ab {S} | G | - | 34.02 | -', '{2027-03-30,2027-04-12}', '2027-05-01'),
  ('M3 Ratenkauf bis 15.3.',       'down 1700.00 > 1550 ab {S} | G | - | 234.02 | Ratenkauf 150.00 ab 2027-04-15', '{2027-02-27,2027-03-12,2027-03-29}', '2027-04-01'),
  ('M3 Ratenkauf bis 15.3.',       'down 1700.00 > 1550 ab {S} | G | - | 234.02 | Ratenkauf 150.00 ab 2027-04-15', '{2027-03-30,2027-04-12}', '2027-05-01'),
  ('M4 neuer Eingang ab 1.4.',     'down 1550.00 > 1250 ab {S} | G | - | 384.02 | -', '{2027-04-01,2027-04-12}', '2027-05-01'),
  ('E1 Elterngeld endet, Auftrag 1.400', 'up 1400.00 > 1550 ab {S} | G | - | -65.98 | -', '{2027-02-27,2027-03-12,2027-03-29}', '2027-04-01'),
  ('E2 Elterngeld endet, Auftrag fehlt', 'new - > 1550 ab {S} | G | - | -1465.98 | -', '{2027-02-27,2027-03-12,2027-03-29}', '2027-04-01'),
  ('E3 Zuschuss 300 endet, Auftrag 1.000', 'up 1000.00 > 1250 ab {S} | G | - | -165.98 | -', '{2027-01-12,2027-01-29}', '2027-02-01'),
  ('E3 Zuschuss 300 endet, Auftrag 1.000', 'up 1000.00 > 1250 ab {S} | G | - | -165.98 | -', '{2027-01-30,2027-02-26}', '2027-03-01'),
  ('E3 Zuschuss 300 endet, Auftrag 1.000', 'up 1000.00 > 1550 ab {S} | G | - | -465.98 | -', '{2027-02-27,2027-03-12}', '2027-04-01'),
  ('E4 Zuschuss 300 endet, Auftrag 1.700', 'down 1700.00 > 1550 ab {S} | G | - | 234.02 | -', '{2027-03-12,2027-03-29}', '2027-04-01'),
  ('E5 zweiter Auftrag 300 endet, Auftrag 1.000', 'up 1000.00 > 1250 ab {S} | G | - | -165.98 | -', '{2027-01-12,2027-01-29}', '2027-02-01'),
  ('E5 zweiter Auftrag 300 endet, Auftrag 1.000', 'up 1000.00 > 1250 ab {S} | G | - | -165.98 | -', '{2027-01-30,2027-02-26}', '2027-03-01'),
  ('E5 zweiter Auftrag 300 endet, Auftrag 1.000', 'up 1000.00 > 1550 ab {S} | G | - | -465.98 | -', '{2027-02-27,2027-03-12}', '2027-04-01')) x(c, want, days, d2) CROSS JOIN LATERAL unnest(days) d;
-- Gehaltswechsel an der Quelle: gleiche Tage, Quelle und Fehlbetrag je Stichtag
INSERT INTO bot_day (n, today, want)
SELECT x.c, d::date, CASE WHEN x.c LIKE '%fehlt' THEN 'new - > 1550 ab ' || q.s || ' | ' || x.ws[q.k] || ' | -1465.98 | -' ELSE 'up 1400.00 > 1550 ab ' || q.s || ' | ' || x.ws[q.k] || ' | -65.98 | -' END
  FROM (VALUES
    ('3 Jobwechsel, Auftrag 1.400',       '{G | -,G | -,G | -,G | -}'::text[]),
    ('3b Jobwechsel, Auftrag fehlt',      '{G | -,G | -,G | -,G | -}'),
    ('3c Gehalt ab 27.3., Auftrag 1.400', '{G | -,G | -,G | -,G | -}'),
    ('3d Gehalt ab 27.3., Auftrag fehlt', '{G | -,G | -,G | -,G | -}'),
    ('3e Gehalt ab 27.4., Auftrag 1.400', '{G | -,G | -,G | -,G | -}'),
    ('3f Gehalt ab 27.4., Auftrag fehlt', '{- | -,- | -,- | -,G | -}'),
    ('3g Gehalt endet, Auftrag 1.400',    '{G | -,G | 2550.00,G | 2550.00,G | 2550.00}'),
    ('3h Gehalt endet, Auftrag fehlt',    '{- | -,- | -,- | -,- | -}')) x(c, ws)
  CROSS JOIN LATERAL (VALUES (1, '2027-01-01', '{2026-12-12,2026-12-29}'::text[]), (2, '2027-02-01', '{2026-12-30,2027-01-12,2027-01-29}'),
                             (3, '2027-03-01', '{2027-01-30,2027-02-12,2027-02-26}'), (4, '2027-04-01', '{2027-02-27,2027-03-12}')) q(k, s, days)
  CROSS JOIN LATERAL unnest(q.days) d;

-- „FAIL“ in jeder Zeile: db_test.ps1 zeigt von einem mehrzeiligen Fehler nur solche Zeilen
DO $$
DECLARE c record; v_days date[]; v_want text[]; v_got text[]; v_yes text[]; v_bad text := ''; v_n int := 0; v_line text; k int;
BEGIN
  FOR c IN SELECT * FROM bot_case ORDER BY n LOOP
    SELECT array_agg(today ORDER BY today), array_agg(want ORDER BY today) INTO v_days, v_want FROM bot_day WHERE n = c.n;
    v_got := pg_temp.walk(c.n, c.setup, v_days, false);
    FOR k IN 1..cardinality(v_days) LOOP
      v_line := format('[%s] %s: %s', c.n, v_days[k], COALESCE(v_got[k], 'keine Frage'));
      IF v_got[k] IS DISTINCT FROM v_want[k] THEN
        v_line := v_line || ' statt ' || COALESCE(v_want[k], 'keine Frage'); v_bad := v_bad || E'\nFAIL ' || v_line; v_n := v_n + 1;
      END IF;
      RAISE NOTICE '%', v_line;
    END LOOP;
    v_yes := pg_temp.walk(c.n, c.setup, v_days, true);
    SELECT format('[%s] mit Ja %s Fragen: %s', c.n, count(a), COALESCE(string_agg(v_days[o] || ' ' || split_part(a, ' |', 1), ', ' ORDER BY o), '-'))
      INTO v_line FROM unnest(v_yes) WITH ORDINALITY x(a, o) WHERE a IS NOT NULL;
    IF cardinality(array_remove(v_yes, NULL)) <> c.asks THEN
      v_line := v_line || ' statt ' || c.asks; v_bad := v_bad || E'\nFAIL ' || v_line; v_n := v_n + 1;
    END IF;
    RAISE NOTICE '%', v_line;
  END LOOP;
  IF v_n > 0 THEN RAISE EXCEPTION 'FAIL: % Abweichungen%', v_n, v_bad; END IF;
  RAISE NOTICE 'PASS [Uebergang]';
END $$;
ROLLBACK;
