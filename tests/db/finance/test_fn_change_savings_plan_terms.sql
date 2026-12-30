-- tests/db/finance/test_fn_change_savings_plan_terms.sql
-- fn_set_savings_plan: Ausfuehrungstag verlegen (schedule_day_of_month) und einen Plan vor seiner ersten Ausfuehrung korrigieren.
--   Jeder Aufruf laeuft wie das Werkzeug: Probelauf, dann Schreiben mit dessen effective-Werten; beide muessen dasselbe ergeben.
--   Soll von Hand: genau eine Ausfuehrung je Monat, ab dem Wechselmonat am neuen Tag.
BEGIN;

CREATE FUNCTION pg_temp.m(p_off int, p_day int DEFAULT 1) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date + p_day - 1 $$;
CREATE FUNCTION pg_temp.rp(p_name text) RETURNS int LANGUAGE sql AS $$ SELECT recurring_payment_id FROM finance.savings_plans WHERE name = p_name $$;
-- offene Ausfuehrungen der naechsten sechs vollen Monate: 'M1-15=150 M2-15=150 ...'
CREATE FUNCTION pg_temp.due(p_name text) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(o.due_date || '=' || abs(r.amount)::int, ' ' ORDER BY o.due_date), '-')
      FROM finance.fn_recurring_due_open(pg_temp.m(1), pg_temp.m(7) - 1) o JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
     WHERE r.id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(p_name))) $$;
CREATE FUNCTION pg_temp.soll(p_day int, p_amount int DEFAULT 150, p_step int DEFAULT 1, p_first int DEFAULT 1) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(pg_temp.m(k, p_day) || '=' || p_amount, ' ' ORDER BY k) FROM generate_series(p_first, 6, p_step) k $$;
CREATE FUNCTION pg_temp.viacard(p_name text, p_more jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE p jsonb := jsonb_build_object('savings_plan_name', p_name) || p_more; d jsonb; r jsonb;
BEGIN
  d := core.fn_dry_run('finance.fn_set_savings_plan(jsonb)'::regprocedure, p);
  IF (d->>'ok')::boolean IS DISTINCT FROM true THEN RETURN d; END IF;
  r := finance.fn_set_savings_plan(p || COALESCE(d->'effective', '{}'));
  IF (r - 'recurring_payment_id' - 'previous_rp_id') IS DISTINCT FROM (d - 'recurring_payment_id' - 'previous_rp_id' - 'dry_run') THEN
    RAISE EXCEPTION 'FAIL plan terms [Karte und Buchung verschieden, %]: % | %', p_name, d, r; END IF;
  RETURN r;
END $$;
CREATE FUNCTION pg_temp.newplan(p_name text, p_first date, p_interval int, p_unit text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  r := finance.fn_create_savings_plan(jsonb_build_object('name', p_name, 'depot_name', '__cst_depot__', 'isin', 'IE00B4L5Y983', 'symbol', 'IUSQ',
         'security_name', 'Testfonds', 'amount', 150, 'schedule_interval', p_interval, 'schedule_unit', p_unit, 'first_payment_date', p_first));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [% anlegen]: %', p_name, r; END IF;
END $$;
-- laufender Plan: erste Ausfuehrung im Vormonat gebucht, alles bis heute erledigt
CREATE FUNCTION pg_temp.running(p_name text, p_day int, p_interval int DEFAULT 1, p_unit text DEFAULT 'month') RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  PERFORM pg_temp.newplan(p_name, pg_temp.m(-1, p_day), p_interval, p_unit);
  r := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name', p_name, 'shares', 1.5, 'price_per_share', 100));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [% buchen]: %', p_name, r; END IF;
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
    SELECT o.recurring_payment_id, o.due_date FROM finance.fn_recurring_due_open(core.fn_today()) o WHERE o.recurring_payment_id = pg_temp.rp(p_name) ON CONFLICT DO NOTHING;
END $$;
-- Ausfuehrungen im laufenden Monat: erledigte und offene zusammen
CREATE FUNCTION pg_temp.this_month(p_name text) RETURNS int LANGUAGE sql AS $$
    SELECT count(DISTINCT d)::int FROM (
        SELECT o.due_date AS d FROM finance.fn_recurring_due_open(pg_temp.m(0), pg_temp.m(1) - 1) o WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(p_name)))
        UNION ALL SELECT s.due_date FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(pg_temp.rp(p_name)))) x
     WHERE d >= pg_temp.m(0) AND d < pg_temp.m(1) $$;

DO $$
DECLARE a int; r jsonb; v_n int; v_first date;
BEGIN
  a := (finance.fn_create_account(jsonb_build_object('name', '__cst_giro__', 'account_type', 'cash', 'opening_balance', '9000', 'opening_balance_date', pg_temp.m(-3)))->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__cst_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', a));

  -- D1 "kuenftig am 15. statt am 1.", ohne Datum: dieser Monat ist erledigt, ab dem naechsten am 15.
  PERFORM pg_temp.running('__cst_d1__', 1);
  r := pg_temp.viacard('__cst_d1__', '{"schedule_day_of_month":"15"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__cst_d1__') IS DISTINCT FROM pg_temp.soll(15) OR pg_temp.this_month('__cst_d1__') <> 1
     OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1, 15) THEN
    RAISE EXCEPTION 'FAIL plan terms [D1 1. -> 15.]: % | % | %', r, pg_temp.due('__cst_d1__'), pg_temp.this_month('__cst_d1__'); END IF;
  -- D1b gleich danach "doch lieber am 10.": eine Aenderung, kein drittes Glied
  SELECT count(*) INTO v_n FROM finance.fn_recurring_lineage(pg_temp.rp('__cst_d1__'));
  r := pg_temp.viacard('__cst_d1__', '{"schedule_day_of_month":"10"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__cst_d1__') IS DISTINCT FROM pg_temp.soll(10)
     OR (SELECT count(*) FROM finance.fn_recurring_lineage(pg_temp.rp('__cst_d1__'))) <> v_n THEN
    RAISE EXCEPTION 'FAIL plan terms [D1b doch am 10.]: % | %', r, pg_temp.due('__cst_d1__'); END IF;

  -- D2 frueherer Tag, 20. -> 5.: jeder Monat behaelt genau eine
  PERFORM pg_temp.running('__cst_d2__', 20);
  r := pg_temp.viacard('__cst_d2__', '{"schedule_day_of_month":"5"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__cst_d2__') IS DISTINCT FROM pg_temp.soll(5) OR pg_temp.this_month('__cst_d2__') <> 1 THEN
    RAISE EXCEPTION 'FAIL plan terms [D2 20. -> 5.]: % | % | %', r, pg_temp.due('__cst_d2__'), pg_temp.this_month('__cst_d2__'); END IF;

  -- D3 ab einem genannten Monat; davor bleibt der alte Tag
  PERFORM pg_temp.running('__cst_d3__', 1);
  r := pg_temp.viacard('__cst_d3__', jsonb_build_object('schedule_day_of_month', '15', 'valid_from', pg_temp.m(3)));
  IF pg_temp.due('__cst_d3__') IS DISTINCT FROM pg_temp.m(1) || '=150 ' || pg_temp.m(2) || '=150 ' || pg_temp.soll(15, 150, 1, 3)
     OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(3, 15) THEN
    RAISE EXCEPTION 'FAIL plan terms [D3 ab Monat 3]: % | %', r, pg_temp.due('__cst_d3__'); END IF;

  -- D4 derselbe Tag (gespeichert ist keiner, er steht im ersten Termin): nichts zu aendern; mit Notiz wird nur sie gespeichert
  PERFORM pg_temp.running('__cst_d4__', 1);
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.viacard('__cst_d4__', '{"schedule_day_of_month":"1"}');
  IF r->>'code' IS DISTINCT FROM 'no_change' THEN RAISE EXCEPTION 'FAIL plan terms [D4 gleicher Tag]: %', r; END IF;
  r := pg_temp.viacard('__cst_d4__', '{"schedule_day_of_month":"1","notes":"bleibt so"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT notes FROM finance.savings_plans WHERE name = '__cst_d4__') IS DISTINCT FROM 'bleibt so'
     OR (SELECT count(*) FROM finance.recurring_payments) <> v_n THEN RAISE EXCEPTION 'FAIL plan terms [D4 mit Notiz]: %', r; END IF;
  -- mit mitgeschicktem gleichem Rhythmus zaehlt der neue Tag trotzdem, zusammen mit einem neuen Betrag
  r := pg_temp.viacard('__cst_d4__', '{"schedule_day_of_month":"15","schedule_unit":"month","schedule_interval":"1","new_amount":"180"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__cst_d4__') IS DISTINCT FROM pg_temp.soll(15, 180) THEN
    RAISE EXCEPTION 'FAIL plan terms [D4 Tag, Rhythmus, Betrag]: % | %', r, pg_temp.due('__cst_d4__'); END IF;

  -- D5 alle drei Monate: der Takt bleibt
  PERFORM pg_temp.running('__cst_d5__', 1, 3);
  r := pg_temp.viacard('__cst_d5__', '{"schedule_day_of_month":"15"}');
  IF pg_temp.due('__cst_d5__') IS DISTINCT FROM pg_temp.soll(15, 150, 3, 2) OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(2, 15) THEN
    RAISE EXCEPTION 'FAIL plan terms [D5 alle 3 Monate]: % | %', r, pg_temp.due('__cst_d5__'); END IF;

  -- D6 Monatsletzter
  PERFORM pg_temp.running('__cst_d6__', 1);
  r := pg_temp.viacard('__cst_d6__', '{"schedule_day_of_month":"-1"}');
  IF pg_temp.due('__cst_d6__') IS DISTINCT FROM (SELECT string_agg((pg_temp.m(k + 1) - 1) || '=150', ' ' ORDER BY k) FROM generate_series(1, 6) k) THEN
    RAISE EXCEPTION 'FAIL plan terms [D6 Monatsletzter]: % | %', r, pg_temp.due('__cst_d6__'); END IF;
  r := pg_temp.viacard('__cst_d6__', '{"schedule_day_of_month":"31"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL plan terms [D6 Tag 31]: %', r; END IF;

  -- D7 mit Status oder Ende: getrennt, nichts geschrieben
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.viacard('__cst_d2__', '{"schedule_day_of_month":"15","status":"paused"}');
  IF r->>'code' IS DISTINCT FROM 'status_separately' THEN RAISE EXCEPTION 'FAIL plan terms [D7 Status]: %', r; END IF;
  r := pg_temp.viacard('__cst_d2__', jsonb_build_object('schedule_day_of_month', '15', 'valid_to', pg_temp.m(4)));
  IF r->>'code' IS DISTINCT FROM 'end_separately' OR (SELECT count(*) FROM finance.recurring_payments) <> v_n OR pg_temp.due('__cst_d2__') IS DISTINCT FROM pg_temp.soll(5) THEN
    RAISE EXCEPTION 'FAIL plan terms [D7 Ende]: %', r; END IF;

  -- D8 geplanter Betrag 200 ab Monat 3, "kuenftig am 15." ohne Datum: gilt mit der geplanten Aenderung zusammen, die Karte nennt den Tag
  PERFORM pg_temp.running('__cst_d8__', 1);
  r := pg_temp.viacard('__cst_d8__', jsonb_build_object('new_amount', '200', 'valid_from', pg_temp.m(3)));
  r := pg_temp.viacard('__cst_d8__', '{"schedule_day_of_month":"15"}');
  IF pg_temp.due('__cst_d8__') IS DISTINCT FROM pg_temp.m(1) || '=150 ' || pg_temp.m(2) || '=150 ' || pg_temp.soll(15, 200, 1, 3)
     OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(3, 15) THEN
    RAISE EXCEPTION 'FAIL plan terms [D8 geplanter Betrag]: % | %', r, pg_temp.due('__cst_d8__'); END IF;

  -- D9 ueberfaellige Ausfuehrung: erst buchen; der Grund raet zu keinem frueheren Datum, das nicht hilft
  PERFORM pg_temp.newplan('__cst_d9__', pg_temp.m(-1, 2), 1, 'month');
  r := pg_temp.viacard('__cst_d9__', '{"schedule_day_of_month":"15"}');
  IF (r->>'open_due_date')::date IS DISTINCT FROM pg_temp.m(-1, 2) OR r->>'reason' ILIKE '%on or before%' THEN RAISE EXCEPTION 'FAIL plan terms [D9 ueberfaellig]: %', r; END IF;

  -- D10 pausiert: der Tag wandert, pausiert bleibt pausiert, danach laeuft er am neuen Tag
  PERFORM pg_temp.running('__cst_d10__', 1);
  r := pg_temp.viacard('__cst_d10__', '{"status":"paused"}');
  r := pg_temp.viacard('__cst_d10__', '{"schedule_day_of_month":"15"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__cst_d10__') <> '-' THEN RAISE EXCEPTION 'FAIL plan terms [D10 pausiert]: % | %', r, pg_temp.due('__cst_d10__'); END IF;
  r := pg_temp.viacard('__cst_d10__', '{"status":"active"}');
  IF pg_temp.due('__cst_d10__') IS DISTINCT FROM pg_temp.soll(15) THEN RAISE EXCEPTION 'FAIL plan terms [D10 wieder aktiv]: % | %', r, pg_temp.due('__cst_d10__'); END IF;
  RAISE NOTICE 'PASS plan terms [Tag: spaeter, frueher, ab Monat, gleich, mit Betrag, Quartal, Monatsletzter, getrennt, geplant, ueberfaellig, pausiert]';

  -- K1 feste Bank-Tage 5/20: der 15. geht nicht, der naechste moegliche ist der 20.; der 20. geht
  PERFORM pg_temp.running('__cst_k1__', 5);
  UPDATE finance.accounts SET plan_execution_days = '{5,20}' WHERE name = '__cst_depot__';
  r := pg_temp.viacard('__cst_k1__', jsonb_build_object('schedule_day_of_month', '15', 'valid_from', pg_temp.m(2)));
  IF r->>'code' IS DISTINCT FROM 'off_calendar' OR (r->>'next_possible_date')::date IS DISTINCT FROM pg_temp.m(2, 20) THEN RAISE EXCEPTION 'FAIL plan terms [K1 15.]: %', r; END IF;
  r := pg_temp.viacard('__cst_k1__', jsonb_build_object('schedule_day_of_month', '-1', 'valid_from', pg_temp.m(2)));
  IF r->>'code' IS DISTINCT FROM 'off_calendar' THEN RAISE EXCEPTION 'FAIL plan terms [K1 Monatsletzter]: %', r; END IF;
  r := pg_temp.viacard('__cst_k1__', '{"schedule_day_of_month":"20"}');
  IF pg_temp.due('__cst_k1__') IS DISTINCT FROM pg_temp.soll(20) THEN RAISE EXCEPTION 'FAIL plan terms [K1 20.]: % | %', r, pg_temp.due('__cst_k1__'); END IF;
  -- K2 "kein fester Kalender" ist eine Antwort, kein unbekannter
  PERFORM pg_temp.running('__cst_k2__', 5);
  UPDATE finance.accounts SET plan_execution_days = '{}' WHERE name = '__cst_depot__';
  r := pg_temp.viacard('__cst_k2__', '{"schedule_day_of_month":"15"}');
  IF pg_temp.due('__cst_k2__') IS DISTINCT FROM pg_temp.soll(15) THEN RAISE EXCEPTION 'FAIL plan terms [K2]: % | %', r, pg_temp.due('__cst_k2__'); END IF;
  -- K3 woechentlich hat keinen Monatstag; "monatlich am 15." geht
  PERFORM pg_temp.newplan('__cst_k3__', core.fn_today() + 3, 1, 'week');
  r := pg_temp.viacard('__cst_k3__', '{"schedule_day_of_month":"15"}');
  IF r->>'code' IS DISTINCT FROM 'day_not_monthly' THEN RAISE EXCEPTION 'FAIL plan terms [K3 woechentlich]: %', r; END IF;
  r := pg_temp.viacard('__cst_k3__', jsonb_build_object('schedule_day_of_month', '15', 'schedule_unit', 'month', 'schedule_interval', '1', 'valid_from', pg_temp.m(2)));
  IF pg_temp.due('__cst_k3__') NOT LIKE '%' || pg_temp.soll(15, 150, 1, 2) OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(2, 15) THEN
    RAISE EXCEPTION 'FAIL plan terms [K3 monatlich am 15.]: % | %', r, pg_temp.due('__cst_k3__'); END IF;
  -- K4 mehrere feste Tage je Monat (woechentlich ueber den Kalender): kein einzelner Tag
  UPDATE finance.accounts SET plan_execution_days = '{2,9,16,23}' WHERE name = '__cst_depot__';
  PERFORM pg_temp.newplan('__cst_k4__', pg_temp.m(1, 2), 1, 'week');
  r := pg_temp.viacard('__cst_k4__', '{"schedule_day_of_month":"9"}');
  IF r->>'code' IS DISTINCT FROM 'day_not_monthly' THEN RAISE EXCEPTION 'FAIL plan terms [K4 feste Tage]: %', r; END IF;
  UPDATE finance.accounts SET plan_execution_days = NULL WHERE name = '__cst_depot__';
  RAISE NOTICE 'PASS plan terms [Kalender: fest, keiner, woechentlich, mehrere Tage]';

  -- S1 vor der ersten Ausfuehrung "doch 180": dieselbe Zeile, dieselben Termine wie frisch angelegt
  PERFORM pg_temp.newplan('__cst_s1__', pg_temp.m(2), 1, 'month');
  SELECT count(*) INTO v_n FROM finance.recurring_payments;
  r := pg_temp.viacard('__cst_s1__', '{"new_amount":"180"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR pg_temp.due('__cst_s1__') IS DISTINCT FROM pg_temp.soll(1, 180, 1, 2) OR (SELECT count(*) FROM finance.recurring_payments) <> v_n
     OR (r->>'split')::boolean IS DISTINCT FROM false OR (r->>'previous_amount')::numeric IS DISTINCT FROM 150 OR (r->>'planned_from')::date IS DISTINCT FROM pg_temp.m(2)
     OR (r->>'monthly_amount')::numeric IS DISTINCT FROM 180 THEN
    RAISE EXCEPTION 'FAIL plan terms [S1 doch 180]: % | %', r, pg_temp.due('__cst_s1__'); END IF;
  -- S2 derselbe Betrag: nichts zu aendern
  r := pg_temp.viacard('__cst_s1__', '{"new_amount":"180"}');
  IF r->>'code' IS DISTINCT FROM 'no_change' THEN RAISE EXCEPTION 'FAIL plan terms [S2 gleich]: %', r; END IF;
  -- S3 anderer Tag vor dem Start, danach noch einmal der Betrag: weiter eine Zeile
  r := pg_temp.viacard('__cst_s1__', '{"schedule_day_of_month":"15"}');
  IF pg_temp.due('__cst_s1__') IS DISTINCT FROM pg_temp.soll(15, 180, 1, 2) OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(2, 15) THEN
    RAISE EXCEPTION 'FAIL plan terms [S3 Tag]: % | %', r, pg_temp.due('__cst_s1__'); END IF;
  r := pg_temp.viacard('__cst_s1__', '{"new_amount":"200"}');
  IF pg_temp.due('__cst_s1__') IS DISTINCT FROM pg_temp.soll(15, 200, 1, 2) OR (SELECT count(*) FROM finance.recurring_payments) <> v_n THEN
    RAISE EXCEPTION 'FAIL plan terms [S3 danach Betrag]: % | %', r, pg_temp.due('__cst_s1__'); END IF;
  -- S4 ein Stichtag nach dem Start bleibt eine geplante Aenderung
  r := pg_temp.viacard('__cst_s1__', jsonb_build_object('new_amount', '250', 'valid_from', pg_temp.m(4)));
  IF (r->>'split')::boolean IS DISTINCT FROM true OR pg_temp.due('__cst_s1__') IS DISTINCT FROM
     pg_temp.m(2, 15) || '=200 ' || pg_temp.m(3, 15) || '=200 ' || pg_temp.soll(15, 250, 1, 4) THEN RAISE EXCEPTION 'FAIL plan terms [S4 spaeter]: % | %', r, pg_temp.due('__cst_s1__'); END IF;
  -- S5 erste Ausfuehrung heute: offen -> an Ort und Stelle; gebucht -> wie bisher keine Korrektur derselben Ausfuehrung
  PERFORM pg_temp.newplan('__cst_s5__', core.fn_today(), 1, 'month');
  r := pg_temp.viacard('__cst_s5__', '{"new_amount":"180"}');
  IF (r->>'split')::boolean IS DISTINCT FROM false OR (SELECT abs(amount) FROM finance.recurring_payments WHERE id = pg_temp.rp('__cst_s5__')) <> 180 THEN
    RAISE EXCEPTION 'FAIL plan terms [S5 offen]: %', r; END IF;
  r := finance.fn_book_savings_plan_execution('{"savings_plan_name":"__cst_s5__","shares":1.8,"price_per_share":100}');
  r := pg_temp.viacard('__cst_s5__', '{"new_amount":"200"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR (SELECT abs(amount) FROM finance.recurring_payments WHERE id = pg_temp.rp('__cst_s5__')) <> 180 THEN
    RAISE EXCEPTION 'FAIL plan terms [S5 gebucht]: %', r; END IF;
  -- S6 Betrag 0 oder negativ
  PERFORM pg_temp.newplan('__cst_s6__', pg_temp.m(2), 1, 'month');
  r := pg_temp.viacard('__cst_s6__', '{"new_amount":"0"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR pg_temp.due('__cst_s6__') IS DISTINCT FROM pg_temp.soll(1, 150, 1, 2) THEN RAISE EXCEPTION 'FAIL plan terms [S6 Betrag 0]: %', r; END IF;
  RAISE NOTICE 'PASS plan terms [vor dem Start: Betrag, gleich, Tag, spaeter, heute, 0]';

  -- V1 neuer Tag vor dem Start, der in diesem Monat schon vorbei ist: nie rueckwirkend, die erste Ausfuehrung kommt im naechsten Monat
  IF extract(day FROM core.fn_today()) > 1 THEN
    PERFORM pg_temp.newplan('__cst_v1__', GREATEST(core.fn_today(), pg_temp.m(0, 28)), 1, 'month');
    r := pg_temp.viacard('__cst_v1__', '{"schedule_day_of_month":"1"}');
    IF (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) OR pg_temp.due('__cst_v1__') IS DISTINCT FROM pg_temp.soll(1) OR pg_temp.this_month('__cst_v1__') <> 0 THEN
      RAISE EXCEPTION 'FAIL plan terms [V1 nie rueckwirkend]: % | % | %', r, pg_temp.due('__cst_v1__'), pg_temp.this_month('__cst_v1__'); END IF;
    r := pg_temp.viacard('__cst_v1__', '{"new_amount":"80"}');
    IF pg_temp.due('__cst_v1__') IS DISTINCT FROM pg_temp.soll(1, 80) THEN RAISE EXCEPTION 'FAIL plan terms [V1 danach Betrag]: %', r; END IF;
  END IF;
  -- V2 dasselbe, nachdem der Tag schon einmal verlegt wurde: dieser Monat behaelt seine, ab dem naechsten am 1.
  IF extract(day FROM core.fn_today()) BETWEEN 2 AND 25 THEN
    PERFORM pg_temp.running('__cst_v2__', 28);
    r := pg_temp.viacard('__cst_v2__', '{"schedule_day_of_month":"26"}');
    r := pg_temp.viacard('__cst_v2__', '{"schedule_day_of_month":"1"}');
    IF pg_temp.due('__cst_v2__') IS DISTINCT FROM pg_temp.soll(1) OR pg_temp.this_month('__cst_v2__') <> 1 OR (r->>'first_due')::date IS DISTINCT FROM pg_temp.m(1) THEN
      RAISE EXCEPTION 'FAIL plan terms [V2 zweimal verlegt]: % | % | %', r, pg_temp.due('__cst_v2__'), pg_temp.this_month('__cst_v2__'); END IF;
  END IF;
  -- V3 "am 15." ist ab Monat 3 geplant, "doch schon ab Monat 2": keine Antwort "laeuft schon so"
  r := pg_temp.viacard('__cst_d3__', jsonb_build_object('schedule_day_of_month', '15', 'valid_from', pg_temp.m(2)));
  IF r->>'code' IS DISTINCT FROM 'planned_change' OR position(pg_temp.m(3)::text IN r->>'reason') = 0 THEN RAISE EXCEPTION 'FAIL plan terms [V3 frueher als geplant]: %', r; END IF;
  -- V4 Tag verlegt, dann ein neuer Betrag ab Monat 3: Die Uebersicht nennt weiter die wirklich naechste Ausfuehrung
  r := pg_temp.viacard('__cst_d1__', jsonb_build_object('new_amount', '200', 'valid_from', pg_temp.m(3)));
  IF (SELECT next_execution FROM finance.savings_plan_overview WHERE name = '__cst_d1__') IS DISTINCT FROM pg_temp.m(1, 10)
     OR pg_temp.due('__cst_d1__') IS DISTINCT FROM pg_temp.m(1, 10) || '=150 ' || pg_temp.m(2, 10) || '=150 ' || pg_temp.soll(10, 200, 1, 3) THEN
    RAISE EXCEPTION 'FAIL plan terms [V4 Uebersicht]: % | %', (SELECT next_execution FROM finance.savings_plan_overview WHERE name = '__cst_d1__'), pg_temp.due('__cst_d1__'); END IF;
  -- V5 mit festem Ende: die Zahl der Ausfuehrungen bleibt, die neue letzte wird genannt
  PERFORM pg_temp.running('__cst_v5__', 5);
  r := pg_temp.viacard('__cst_v5__', jsonb_build_object('valid_to', pg_temp.m(3, 10)));
  r := pg_temp.viacard('__cst_v5__', '{"schedule_day_of_month":"20"}');
  IF pg_temp.due('__cst_v5__') IS DISTINCT FROM pg_temp.m(1, 20) || '=150 ' || pg_temp.m(2, 20) || '=150 ' || pg_temp.m(3, 20) || '=150' OR (r->>'last_execution')::date IS DISTINCT FROM pg_temp.m(3, 20) THEN
    RAISE EXCEPTION 'FAIL plan terms [V5 Ende]: % | %', r, pg_temp.due('__cst_v5__'); END IF;
  -- V6 erste Ausfuehrung ueberfaellig, neuer Betrag: kein Rat zu einem Datum, das danach abgelehnt wird
  r := pg_temp.viacard('__cst_d9__', '{"new_amount":"90"}');
  IF (r->>'open_due_date')::date IS DISTINCT FROM pg_temp.m(-1, 2) OR r->>'reason' ILIKE '%on or before%' THEN RAISE EXCEPTION 'FAIL plan terms [V6 Rat]: %', r; END IF;
  -- V7 wie V1, mit einem Ende kurz nach dem neuen Tag: die eine Ausfuehrung bleibt
  IF extract(day FROM core.fn_today()) > 1 THEN
    PERFORM pg_temp.newplan('__cst_v7__', GREATEST(core.fn_today(), pg_temp.m(0, 28)), 1, 'month');
    r := pg_temp.viacard('__cst_v7__', jsonb_build_object('valid_to', pg_temp.m(1, 4)));
    r := pg_temp.viacard('__cst_v7__', '{"schedule_day_of_month":"1"}');
    IF pg_temp.due('__cst_v7__') IS DISTINCT FROM pg_temp.m(1) || '=150' THEN RAISE EXCEPTION 'FAIL plan terms [V7 nahes Ende]: % | %', r, pg_temp.due('__cst_v7__'); END IF;
  END IF;
  -- V8 zweimal im Monat: der Rat der Ablehnung ergibt einen Kauf je Monat, nicht alle zwei Monate
  UPDATE finance.accounts SET plan_execution_days = '{2,16}' WHERE name = '__cst_depot__';
  PERFORM pg_temp.newplan('__cst_v8__', pg_temp.m(1, 2), 2, 'week');
  r := pg_temp.viacard('__cst_v8__', '{"schedule_day_of_month":"16"}');
  IF r->>'code' IS DISTINCT FROM 'day_not_monthly' OR position('schedule_interval 1' IN r->>'reason') = 0 THEN RAISE EXCEPTION 'FAIL plan terms [V8 Rat]: %', r; END IF;
  r := pg_temp.viacard('__cst_v8__', jsonb_build_object('schedule_day_of_month', '16', 'schedule_unit', 'month', 'schedule_interval', '1', 'valid_from', pg_temp.m(2)));
  IF pg_temp.due('__cst_v8__') NOT LIKE '%' || pg_temp.soll(16, 150, 1, 2) THEN RAISE EXCEPTION 'FAIL plan terms [V8 Weg]: % | %', r, pg_temp.due('__cst_v8__'); END IF;
  UPDATE finance.accounts SET plan_execution_days = NULL WHERE name = '__cst_depot__';
  -- V9 pausiert vor dem Start, neuer Tag: genannt wird die erste Ausfuehrung am neuen Tag, nicht der alte Beginn
  PERFORM pg_temp.newplan('__cst_v9__', pg_temp.m(2, 5), 1, 'month');
  r := pg_temp.viacard('__cst_v9__', '{"status":"paused"}');
  r := pg_temp.viacard('__cst_v9__', '{"schedule_day_of_month":"20"}');
  IF (r->>'planned_from')::date IS DISTINCT FROM pg_temp.m(2, 20) THEN RAISE EXCEPTION 'FAIL plan terms [V9 pausiert]: %', r; END IF;
  RAISE NOTICE 'PASS plan terms [nie rueckwirkend, frueher als geplant, Uebersicht, Ende, Rat]';
END $$;

ROLLBACK;
