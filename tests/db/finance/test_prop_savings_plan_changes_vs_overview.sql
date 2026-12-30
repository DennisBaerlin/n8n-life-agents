-- tests/db/finance/test_prop_savings_plan_changes_vs_overview.sql
-- Eigenschaft: zufaellige Folgen aus Tag verlegen, Betrag aendern, pausieren, beenden und wieder laufen lassen (fn_set_savings_plan ueber
--   fn_change_savings_plan_terms und fn_resume_plan_from), je Schritt wie das Werkzeug: Probelauf, dann Schreiben mit dessen effective-Werten.
--   Nach jedem Schritt: je Monat hoechstens eine Ausfuehrung, nichts wird rueckwirkend faellig, savings_plan_overview.next_execution ist der
--   fruehste offene Termin; Tag und Betrag aendern nie, welche Monate eine Ausfuehrung haben; eine Ablehnung schreibt nichts.
BEGIN;

CREATE FUNCTION pg_temp.m(p_off int, p_day int DEFAULT 1) RETURNS date LANGUAGE sql AS $$
    SELECT (date_trunc('month', core.fn_today()) + make_interval(months => p_off))::date + p_day - 1 $$;
CREATE FUNCTION pg_temp.ids() RETURNS SETOF int LANGUAGE sql AS $$
    SELECT finance.fn_recurring_lineage(recurring_payment_id) FROM finance.savings_plans WHERE name = '__pso__' $$;
-- offene Termine der naechsten zwoelf Monate, unabhaengig von der Uebersicht gelesen
CREATE FUNCTION pg_temp.dues() RETURNS TABLE(d date) LANGUAGE sql AS $$
    SELECT o.due_date FROM finance.fn_recurring_due_open(pg_temp.m(-1), pg_temp.m(13) - 1) o WHERE o.recurring_payment_id IN (SELECT pg_temp.ids()) $$;
CREATE FUNCTION pg_temp.months() RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(DISTINCT to_char(d, 'YYYY-MM'), ' '), '-') FROM pg_temp.dues() $$;
CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(concat_ws('|', r.id, r.amount, r.valid_from, r.valid_to, r.status, r.first_payment_date, r.schedule_day_of_month, r.predecessor_id), E'\n' ORDER BY r.id)
      FROM finance.recurring_payments r WHERE r.id IN (SELECT pg_temp.ids()) $$;
CREATE FUNCTION pg_temp.one(p text[]) RETURNS text LANGUAGE sql VOLATILE AS $$ SELECT p[1 + floor(random() * cardinality(p))::int] $$;

DO $$
DECLARE a int; v_seed int; v_step int; v_op text; p jsonb; d jsonb; r jsonb; v_log text; v_state text; v_months text; v_ok int := 0; v_kinds text[] := '{}'; v_row record;
BEGIN
  a := (finance.fn_create_account(jsonb_build_object('name', '__pso_giro__', 'account_type', 'cash', 'opening_balance', '90000', 'opening_balance_date', pg_temp.m(-3)))->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__pso_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', a));
  FOR v_seed IN 1..8 LOOP
    PERFORM setseed(v_seed / 10.0);
    r := finance.fn_create_savings_plan(jsonb_build_object('name', '__pso__', 'depot_name', '__pso_depot__', 'isin', 'IE00B4L5Y983', 'symbol', 'IUSQ', 'security_name', 'Testfonds',
           'amount', 150, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', pg_temp.m(-1, pg_temp.one('{1,7,15,28}')::int)));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [Plan]: %', r; END IF;
    r := finance.fn_book_savings_plan_execution('{"savings_plan_name":"__pso__","shares":1.5,"price_per_share":100}');
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
      SELECT o.recurring_payment_id, o.due_date FROM finance.fn_recurring_due_open(core.fn_today()) o WHERE o.recurring_payment_id IN (SELECT pg_temp.ids()) ON CONFLICT DO NOTHING;
    v_log := 'Folge ' || v_seed;
    FOR v_step IN 1..10 LOOP
      v_op := pg_temp.one('{day,day,day_from,amount,amount_from,pause,pause_from,resume,resume_from,resume_from,end}');
      p := CASE v_op
             WHEN 'day'         THEN jsonb_build_object('schedule_day_of_month', pg_temp.one('{1,5,12,20,28,-1}'))
             WHEN 'day_from'    THEN jsonb_build_object('schedule_day_of_month', pg_temp.one('{1,5,12,20,28,-1}'), 'valid_from', pg_temp.m(1 + floor(random() * 6)::int))
             WHEN 'amount'      THEN jsonb_build_object('new_amount', pg_temp.one('{100,150,200}'))
             WHEN 'amount_from' THEN jsonb_build_object('new_amount', pg_temp.one('{100,150,200}'), 'valid_from', pg_temp.m(1 + floor(random() * 6)::int))
             WHEN 'pause'       THEN '{"status":"paused"}'
             WHEN 'pause_from'  THEN jsonb_build_object('status', 'paused', 'valid_from', pg_temp.m(1 + floor(random() * 6)::int))
             WHEN 'resume'      THEN '{"status":"active"}'
             WHEN 'resume_from' THEN jsonb_build_object('status', 'active', 'valid_from', pg_temp.m(1 + floor(random() * 8)::int))
             ELSE jsonb_build_object('valid_to', pg_temp.m(2 + floor(random() * 5)::int) - 1) END || '{"savings_plan_name":"__pso__"}';
      v_log := v_log || E'\n' || (p - 'savings_plan_name')::text;
      v_state := pg_temp.state(); v_months := pg_temp.months();
      d := core.fn_dry_run('finance.fn_set_savings_plan(jsonb)'::regprocedure, p);
      IF pg_temp.state() IS DISTINCT FROM v_state THEN RAISE EXCEPTION 'FAIL plan changes [Probelauf schreibt]: %', v_log; END IF;
      IF (d->>'ok')::boolean IS DISTINCT FROM true THEN
        v_log := v_log || ' -> ' || COALESCE(d->>'code', d->>'reason', d::text);
        IF NULLIF(d->>'reason', '') IS NULL THEN RAISE EXCEPTION 'FAIL plan changes [Ablehnung ohne Grund]: % | %', v_log, d; END IF;
        CONTINUE;
      END IF;
      r := finance.fn_set_savings_plan(p || COALESCE(d->'effective', '{}'));
      IF (r - 'recurring_payment_id' - 'previous_rp_id') IS DISTINCT FROM (d - 'recurring_payment_id' - 'previous_rp_id' - 'dry_run') THEN
        RAISE EXCEPTION 'FAIL plan changes [Karte und Buchung verschieden]: % | % | %', v_log, d, r; END IF;
      v_ok := v_ok + 1; v_kinds := v_kinds || v_op;

      IF v_op LIKE 'day%' OR v_op LIKE 'amount%' THEN
        IF pg_temp.months() IS DISTINCT FROM v_months THEN RAISE EXCEPTION 'FAIL plan changes [Monate verloren oder dazu]: % | vorher % | nachher %', v_log, v_months, pg_temp.months(); END IF;
      END IF;
      SELECT to_char(x.d, 'YYYY-MM') AS month, count(*) AS n INTO v_row FROM (
          SELECT q.d FROM pg_temp.dues() q
          UNION ALL SELECT s.due_date FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id IN (SELECT pg_temp.ids()) AND NOT s.paused) x
       GROUP BY 1 HAVING count(*) > 1 LIMIT 1;
      IF FOUND THEN RAISE EXCEPTION 'FAIL plan changes [zwei Ausfuehrungen im %]: % | %', v_row.month, v_log, pg_temp.state(); END IF;
      IF (SELECT min(q.d) FROM pg_temp.dues() q) < core.fn_today() THEN RAISE EXCEPTION 'FAIL plan changes [rueckwirkend faellig]: % | %', v_log, pg_temp.state(); END IF;
      IF (SELECT next_execution FROM finance.savings_plan_overview WHERE name = '__pso__') IS DISTINCT FROM (SELECT min(q.d) FROM pg_temp.dues() q) THEN
        RAISE EXCEPTION 'FAIL plan changes [Uebersicht %, faellig %]: % | %', (SELECT next_execution FROM finance.savings_plan_overview WHERE name = '__pso__'),
          (SELECT min(q.d) FROM pg_temp.dues() q), v_log, pg_temp.state(); END IF;
    END LOOP;
    UPDATE finance.savings_plans SET name = '__pso_' || v_seed WHERE name = '__pso__';
  END LOOP;
  -- welche Schritte abgelehnt werden, haengt am Datum; darum nur eine Untergrenze
  IF v_ok < 20 OR NOT v_kinds @> '{day,pause,resume_from}' THEN RAISE EXCEPTION 'FAIL plan changes [zu wenig geprueft]: % Schritte, %', v_ok, v_kinds; END IF;
  RAISE NOTICE 'PASS plan changes [% geschriebene Schritte in 8 Folgen]', v_ok;
END $$;

-- Die beiden Helfer unmittelbar, gegen einen frisch angelegten Plan mit den Zielwerten: dieselben Termine und dieselbe Uebersicht
DO $$
DECLARE r jsonb; v_id int; v_got text; v_fresh text;
BEGIN
  r := finance.fn_create_savings_plan(jsonb_build_object('name', '__pso__', 'depot_name', '__pso_depot__', 'isin', 'IE00B4L5Y983', 'symbol', 'IUSQ', 'security_name', 'Testfonds',
         'amount', 150, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', pg_temp.m(2, 7)));
  v_id := (r->>'savings_plan_id')::int;
  r := finance.fn_change_savings_plan_terms(v_id, NULL, 180, NULL, NULL, 20::smallint, NULL, 'month', 1::smallint);
  SELECT string_agg(q.d::text, ' ' ORDER BY q.d) || ' ' || (SELECT amount_per_execution || ' ' || next_execution FROM finance.savings_plan_overview WHERE id = v_id) INTO v_got FROM pg_temp.dues() q;
  UPDATE finance.savings_plans SET name = '__pso_a__' WHERE id = v_id;
  PERFORM finance.fn_create_savings_plan(jsonb_build_object('name', '__pso__', 'depot_name', '__pso_depot__', 'isin', 'IE00B4L5Y983', 'symbol', 'IUSQ', 'security_name', 'Testfonds',
         'amount', 180, 'schedule_interval', 1, 'schedule_unit', 'month', 'first_payment_date', pg_temp.m(2, 20)));
  SELECT string_agg(q.d::text, ' ' ORDER BY q.d) || ' ' || (SELECT amount_per_execution || ' ' || next_execution FROM finance.savings_plan_overview WHERE name = '__pso__') INTO v_fresh FROM pg_temp.dues() q;
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR v_got IS DISTINCT FROM v_fresh THEN RAISE EXCEPTION 'FAIL plan changes [korrigiert wie frisch angelegt]: % | % | %', r, v_got, v_fresh; END IF;

  -- pausiert und ab Monat 4 fortgesetzt = ein Plan, der erst dann beginnt
  PERFORM finance.fn_set_savings_plan('{"savings_plan_name":"__pso__","status":"paused"}');
  r := finance.fn_resume_plan_from((SELECT recurring_payment_id FROM finance.savings_plans WHERE name = '__pso__'), pg_temp.m(4));
  UPDATE finance.savings_plans SET status = 'active' WHERE name = '__pso__';
  SELECT string_agg(q.d::text, ' ' ORDER BY q.d) INTO v_got FROM pg_temp.dues() q;
  SELECT string_agg(pg_temp.m(k, 20)::text, ' ' ORDER BY k) INTO v_fresh FROM generate_series(4, 12) k;
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR v_got IS DISTINCT FROM v_fresh OR (SELECT next_execution FROM finance.savings_plan_overview WHERE name = '__pso__') IS DISTINCT FROM pg_temp.m(4, 20) THEN
    RAISE EXCEPTION 'FAIL plan changes [fortgesetzt ab Monat 4]: % | % | %', r, v_got, v_fresh; END IF;
  RAISE NOTICE 'PASS plan changes [Helfer gegen frisch angelegt]';
END $$;

ROLLBACK;
