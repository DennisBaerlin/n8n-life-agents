-- tests/db/finance/test_prop_balance_order_no_back_and_forth.sql
-- Eigenschafts-Test: kein Hin und Her. Zahlungen und Eingaenge beginnen, enden, setzen aus, wechseln Betrag oder Tag, Ziel-Geld wird verbraucht, ein zweiter
--   Auftrag kommt dazu, unbefristet oder befristet; jede Frage wird mit „Ja“ beantwortet, Tag fuer Tag weiter. Jedes dritte Ja kommt erst Tage oder einen Stichtag spaeter und gilt nur,
--   wenn Richtung und Betrag dann noch stimmen (fn_balance_order_item).
--   T1 Nach einem Ja kommt fuer diese und die zwei folgenden Ausfuehrungen nie die Gegenrichtung. Eine zweite Frage in dieselbe Richtung ist erlaubt.
--   T2 Nur mit belegtem Geld gerechnet ist der Bedarf nie kleiner als mit dem geplanten.
--   T3 Solange befristetes Geld laeuft, wird erhoeht, aber nie gesenkt.
--   Gefragte Tage: um jeden Wechsel und um jeden Stichtag, dazwischen aendert sich nichts. Fester Zufalls-Samen, eine Abweichung nennt den Fall.
-- Werte erfunden.
BEGIN;
UPDATE finance.accounts SET status = 'closed';
CREATE FUNCTION pg_temp.pay(p_acc int, p_amount numeric, p_dom int, p_from date DEFAULT '2020-01-01', p_to date DEFAULT NULL, p_target int DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int;
BEGIN
  v_id := finance.fn_add_recurring_payment(p_acc, p_amount, 'Zahlung ' || p_amount || ' am ' || p_dom, 1::smallint, 'month', p_dom::smallint,
            finance.fn_schedule_first_occurrence(p_from, 1, 'month', p_dom::smallint, NULL), p_from, p_to, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = p_target WHERE id = v_id AND p_target IS NOT NULL;
  RETURN v_id;
END $$;
-- neues Glied ab p_on; p_end = bis dahin gilt das alte (frueher als p_on: dazwischen setzt die Zahlung aus)
CREATE FUNCTION pg_temp.change(p_rp int, p_on date, p_amount numeric, p_dom int DEFAULT NULL, p_end date DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id int; r finance.recurring_payments%ROWTYPE;
BEGIN
  UPDATE finance.recurring_payments SET valid_to = COALESCE(p_end, p_on) WHERE id = p_rp RETURNING * INTO r;
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_interval, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, predecessor_id)
  VALUES (r.name, r.account_id, r.target_account_id, p_amount, 1, 'month', COALESCE(p_dom, r.schedule_day_of_month),
          CASE WHEN p_dom IS NULL THEN r.first_payment_date ELSE finance.fn_schedule_first_occurrence(p_on, 1, 'month', p_dom::smallint, NULL) END, p_on, r.id) RETURNING id INTO v_id;
  RETURN v_id;
END $$;
CREATE FUNCTION pg_temp.pick(p_from int, p_to int) RETURNS int LANGUAGE sql VOLATILE AS $$ SELECT p_from + floor(random() * (p_to - p_from + 1))::int $$;
-- Sparplan, den Ziel-Geld auf diesem Konto bezahlt, mit oder ohne Rate
CREATE FUNCTION pg_temp.goal(h int, g int, p_plan int, p_money numeric, p_rate int) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_dep int; v_goal int;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id) VALUES ('D', 'stocks_depot', 'EUR', 'active', h) RETURNING id INTO v_dep;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, recurring_payment_id) VALUES ('__pbf Ziel ' || p_plan, 50000, '2040-01-01', p_rate) RETURNING id INTO v_goal;
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id, savings_goal_id) VALUES ('__pbf Plan ' || p_plan, v_dep, 'PBF1', 'Welt ETF', p_plan, v_goal);
  INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind) VALUES (v_goal, h, p_money, 'manual');
END $$;
-- Raten und Kaeufe bis p_day sind gebucht: die Rate legt zurueck, der Kauf verbraucht hoechstens, was da ist
CREATE FUNCTION pg_temp.booked(h int, p_day date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  FOR r IN SELECT x.goal, rp.id, d, x.rate, abs(rp.amount) AS amount
             FROM (SELECT sp.savings_goal_id AS goal, sp.recurring_payment_id AS rp, false AS rate FROM finance.savings_plans sp WHERE sp.savings_goal_id IS NOT NULL
                   UNION ALL SELECT sg.id, sg.recurring_payment_id, true FROM finance.savings_goals sg) x
             JOIN finance.recurring_payments rp ON rp.id = x.rp AND h IN (rp.account_id, rp.target_account_id)
            CROSS JOIN LATERAL finance.fn_schedule_occurrences(rp.first_payment_date, 1, 'month', rp.schedule_day_of_month, NULL, GREATEST(rp.valid_from, '2027-01-01'), p_day) d
            WHERE NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_payment_id = rp.id AND t.recurring_due_date = d)
            ORDER BY d, x.rate DESC LOOP
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date)
    VALUES (h, CASE WHEN r.rate THEN r.amount ELSE -r.amount END, r.d, 'other', r.id, r.d);
    INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, kind)
    SELECT r.goal, h, CASE WHEN r.rate THEN r.amount ELSE -LEAST(r.amount, s.have) END, 'manual'
      FROM (SELECT COALESCE(sum(share_native), 0) AS have FROM finance.savings_goal_account_share WHERE goal_id = r.goal AND account_id = h) s WHERE r.rate OR s.have > 0;
  END LOOP;
END $$;

SELECT setseed(0.2027);
DO $$
DECLARE
  h int; g int; v_ord int; v_id int; v_dom int; v_amt numeric; v_sign int; v_at date; d date; i jsonb; v_log text; v_kind text; v_marks date[]; v_last text; v_until date;
  v_a numeric; v_b numeric; v_ups int := 0; v_downs int := 0; v_again int := 0; v_days int := 0; v_kinds text[] := '{}';
  v_open text; v_wait int; v_late int := 0; v_temp boolean; v_temps int := 0; v_later int := 0;
BEGIN
  FOR k IN 1..32 LOOP
    BEGIN
      INSERT INTO finance.accounts (name, account_type, currency, status, everyday_monthly) VALUES ('H', 'cash', 'EUR', 'active', 60) RETURNING id INTO h;
      INSERT INTO finance.accounts (name, account_type, currency, status, everyday_monthly) VALUES ('G', 'cash', 'EUR', 'active', 0) RETURNING id INTO g;
      PERFORM pg_temp.pay(g, 9000, 27), pg_temp.pay(h, -900, 1);
      INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
      VALUES (h, '2026-10-01', '2026-10-31', 0, 0, 'EUR', 1, 1, 0, 0);
      v_dom := (ARRAY[1, 1, 5, 15, 28, -1, -2])[pg_temp.pick(1, 7)];
      v_amt := 1000 + 50 * pg_temp.pick(-4, 6);
      v_ord := pg_temp.pay(g, -v_amt, v_dom, '2020-01-01', NULL, h);
      v_log := format('Fall %s: Auftrag %s am %s', k, v_amt, v_dom); v_marks := '{}'; v_last := NULL; v_until := NULL; v_open := NULL;
      -- in jedem dritten Fall laeuft die ganze Zeit etwas Kleines mit Ende: einmal ein Eingang, einmal ein zweiter Auftrag
      IF k % 3 = 0 THEN
        PERFORM CASE WHEN k % 2 = 0 THEN pg_temp.pay(h, 20, 15, '2026-01-01', '2029-01-16') ELSE pg_temp.pay(g, -20, v_dom, '2026-01-01', '2029-01-16', h) END;
        v_log := v_log || ', 20 bis 2029';
      END IF;
      FOR e IN 1..pg_temp.pick(1, 4) LOOP
        v_kind := (ARRAY['start', 'start', 'ende', 'pause', 'betrag', 'betrag', 'tag', 'ausfall', 'auftrag', 'ziel', 'befristet', 'auftrag_bis', 'rate', 'rate', 'rate'])[pg_temp.pick(1, 15)];
        v_at := '2027-02-01'::date + pg_temp.pick(0, 120); v_amt := 10 * CASE WHEN v_kind IN ('befristet', 'auftrag_bis') THEN pg_temp.pick(1, 9) ELSE pg_temp.pick(3, 35) END; v_sign := (ARRAY[-1, 1])[pg_temp.pick(1, 2)];
        CASE v_kind
          WHEN 'start' THEN PERFORM pg_temp.pay(h, v_sign * v_amt, LEAST(extract(day FROM v_at), 28)::int, v_at);
          WHEN 'ende' THEN PERFORM pg_temp.pay(h, v_sign * v_amt, pg_temp.pick(1, 28), '2020-01-01', v_at);
          WHEN 'rate' THEN PERFORM pg_temp.pay(h, -v_amt, pg_temp.pick(1, 28), '2020-01-01', v_at);
          WHEN 'befristet' THEN PERFORM pg_temp.pay(h, v_amt, pg_temp.pick(1, 28), CASE WHEN v_sign > 0 THEN v_at ELSE '2020-01-01' END, '2029-01-01');
          WHEN 'auftrag_bis' THEN PERFORM pg_temp.pay(g, -v_amt, v_dom, CASE WHEN v_sign > 0 THEN v_at ELSE '2020-01-01' END, v_at + pg_temp.pick(35, 150), h);
          WHEN 'pause' THEN PERFORM pg_temp.change(pg_temp.pay(h, v_sign * v_amt, pg_temp.pick(1, 28)), v_at + 20, v_sign * v_amt, NULL, v_at - 25);
          WHEN 'betrag' THEN PERFORM pg_temp.change(pg_temp.pay(h, v_sign * v_amt, pg_temp.pick(1, 28)), v_at, v_sign * 10 * pg_temp.pick(3, 35));
          WHEN 'tag' THEN PERFORM pg_temp.change(pg_temp.pay(h, v_sign * v_amt, pg_temp.pick(1, 28)), v_at, v_sign * v_amt, pg_temp.pick(1, 28));
          WHEN 'ausfall' THEN
            v_id := pg_temp.pay(h, v_amt, LEAST(extract(day FROM v_at), 28)::int, v_at);
            INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_id, finance.fn_recurring_next_open(v_id, v_at));
          WHEN 'auftrag' THEN PERFORM pg_temp.pay(g, -v_amt, v_dom, v_at, NULL, h);
          ELSE PERFORM pg_temp.goal(h, g, pg_temp.pay(h, -v_amt, pg_temp.pick(1, 28), '2027-01-10'), v_amt * pg_temp.pick(1, 5),
                                    CASE WHEN v_sign > 0 THEN pg_temp.pay(g, -50, pg_temp.pick(1, 28), v_at, NULL, h) END);
        END CASE;
        v_log := v_log || format('; %s %s ab %s', v_kind, v_sign * v_amt, v_at); v_kinds := v_kinds || v_kind;
        v_marks := v_marks || (v_at - 25) || v_at || (v_at + 20) || (v_at + 31);
      END LOOP;
      ANALYZE finance.recurring_payments;   -- ohne Statistik laeuft fn_recurring_lineage je Zeile der Tabelle

      FOR d IN SELECT DISTINCT q.d FROM (SELECT o.d - x AS d FROM finance.fn_recurring_link_dates(v_ord, '2027-01-08') o(d), unnest('{3,4}'::int[]) x
                                         UNION ALL SELECT make_date(2027, m, 12) FROM generate_series(1, 8) m
                                         UNION ALL SELECT m - x FROM unnest(v_marks) m, unnest('{0,1}'::int[]) x) q
                WHERE q.d BETWEEN '2027-01-08' AND '2027-08-31' ORDER BY 1 LOOP
        v_days := v_days + 1;
        UPDATE finance.bank_statements SET period_start = d - 40, period_end = d - 10 WHERE account_id = h;
        PERFORM pg_temp.booked(h, d);
        IF v_days % 4 = 0 THEN
          v_a := (finance.fn_balance_order_need(h, d + 20, d)->>'need')::numeric;
          v_b := (finance.fn_balance_order_need(h, d + 20, d, d)->>'need')::numeric;
          IF v_a IS NULL OR v_b IS NULL OR v_a > v_b THEN RAISE EXCEPTION 'FAIL [T2 am %] geplant %, belegt % (%)', d, v_a, v_b, v_log; END IF;
        END IF;
        SELECT x INTO i FROM jsonb_array_elements(finance.fn_balance_order_findings(d, h)->'items') x;
        IF i->>'direction' <> v_last AND (i->>'on_date')::date <= v_until THEN RAISE EXCEPTION 'FAIL [T1 am %] % nach % (bis %): % (%)', d, i->>'direction', v_last, v_until, i, v_log; END IF;
        -- ein Termin ab d + 3 kommt sicher noch, wenn die Zahlung danach einen ganzen Monat gilt
        v_temp := EXISTS (SELECT 1 FROM finance.recurring_payments r WHERE (r.target_account_id = h OR (r.account_id = h AND r.amount > 0)) AND finance.fn_recurring_last_valid_day(r.id) >= d + 34);
        IF v_temp AND i->>'direction' = 'down' THEN RAISE EXCEPTION 'FAIL [T3 am %]: % (%)', d, i, v_log; END IF;
        IF v_open IS NOT NULL THEN
          v_wait := v_wait - 1;
          CONTINUE WHEN v_wait > 0;
          IF (i->>'direction') || (i->>'new_amount') IS DISTINCT FROM v_open THEN v_open := NULL; CONTINUE; END IF;
          v_open := NULL; v_late := v_late + 1; v_log := v_log || '; spaetes Ja';
        ELSIF i IS NOT NULL AND pg_temp.pick(1, 3) = 1 THEN
          v_open := (i->>'direction') || (i->>'new_amount'); v_wait := pg_temp.pick(1, 4); CONTINUE;
        END IF;
        CONTINUE WHEN i IS NULL;
        v_again := v_again + (v_last IS NOT NULL)::int; v_ups := v_ups + (i->>'direction' = 'up')::int; v_downs := v_downs + (i->>'direction' = 'down')::int;
        v_last := i->>'direction'; v_temps := v_temps + v_temp::int; v_later := v_later + (i->>'calc_on' <> i->>'on_date')::int;
        v_id := pg_temp.change((i->>'order_head_id')::int, (i->>'on_date')::date, -(i->>'new_amount')::numeric);
        v_until := (SELECT max(o) FROM (SELECT o FROM finance.fn_recurring_link_dates(v_id, (i->>'on_date')::date) o ORDER BY o LIMIT 3) z);
        v_log := v_log || format('; am %s %s auf %s ab %s', d, v_last, i->>'new_amount', i->>'on_date');
      END LOOP;
      RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  IF v_ups < 15 OR v_downs < 15 OR v_again < 10 OR v_late < 8 OR v_temps < 5 OR v_later < 5 OR NOT v_kinds @> '{rate,start,ende,pause,betrag,tag,ausfall,auftrag,ziel,befristet,auftrag_bis}' THEN
    RAISE EXCEPTION 'FAIL [Umfang]: % hoch, % runter, % Folgefragen, % spaet, % neben Befristetem, % erst spaeter genug, %', v_ups, v_downs, v_again, v_late, v_temps, v_later, v_kinds; END IF;
  RAISE NOTICE 'PASS [kein Hin und Her] % Tage, % hoch, % runter, % Folgefragen, % spaete Ja, % neben Befristetem, % erst spaeter genug', v_days, v_ups, v_downs, v_again, v_late, v_temps, v_later;
END $$;
ROLLBACK;
