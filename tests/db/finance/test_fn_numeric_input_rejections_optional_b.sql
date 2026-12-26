-- tests/db/finance/test_fn_numeric_input_rejections_optional_b.sql
-- Teil b zu ..._optional_a: der Baustein fn_resolve_numeric_inputs als Wertetabelle (gleicher Wert wie der
--   ::numeric-Cast fuer jede Schreibweise, die er las) und die create_*/set_*-fns: ein angegebener, aber unlesbarer
--   Wert ("abc") wird {ok:false, reason} mit Feld und Rohwert, ohne Exception und ohne geschriebene oder geaenderte
--   Zeile (bei set_* bleibt der alte Wert nicht still stehen, sondern die Eingabe wird abgelehnt); ein gueltiger Wert
--   als Text speichert wie ::numeric. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $f$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.transactions x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.recurring_payments x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.loans x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.accounts x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.pension x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.savings_goals x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.savings_plans x)));
$f$;

CREATE FUNCTION pg_temp.expect_reject(p_label text, p_call text, p_like text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE
  v_before TEXT := pg_temp.state();
  v_r JSONB;
BEGIN
  BEGIN
    EXECUTE 'SELECT ' || p_call INTO v_r;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [%]: Exception statt ok:false: %', p_label, SQLERRM;
  END;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR COALESCE(v_r->>'reason', '') NOT LIKE p_like THEN
    RAISE EXCEPTION 'FAIL [%]: erwartet ok:false mit reason wie %, got %', p_label, p_like, v_r;
  END IF;
  IF pg_temp.state() IS DISTINCT FROM v_before THEN
    RAISE EXCEPTION 'FAIL [%]: Zeile geschrieben oder geaendert', p_label;
  END IF;
END;
$f$;

-- Wertetabelle fn_resolve_numeric_inputs: x | genaue Zahl = x::numeric; Geld liest "1.234" als 1234
DO $$
DECLARE
  r RECORD; v JSONB;
BEGIN
  FOR r IN SELECT x FROM unnest(ARRAY['100', '1234.50', '12.5', '0.125', '1.234', '10.005', '-5', '+7', ' 42 ', '.5', '5.',
                                       '1e3', '0.00000001', '250.12345678']) x LOOP
    v := finance.fn_resolve_numeric_inputs(jsonb_build_object('v', r.x), '{}', ARRAY['v']);
    IF (v->>'ok')::boolean IS DISTINCT FROM true OR (v->'p'->>'v')::numeric IS DISTINCT FROM r.x::numeric THEN
      RAISE EXCEPTION 'FAIL [Tabelle %]: got %', r.x, v; END IF;
  END LOOP;
  v := finance.fn_resolve_numeric_inputs('{"g":"200.000","k":"200.000","j":200.000}'::jsonb, ARRAY['g', 'j'], ARRAY['k']);
  IF v->'resolved' IS DISTINCT FROM '{"g":200000,"k":200,"j":200}'::jsonb THEN RAISE EXCEPTION 'FAIL [Geld/genau]: got %', v; END IF;
  -- bewusste Abweichung: deutsche Schreibweise, die der Cast nicht las, wird lesbar
  v := finance.fn_resolve_numeric_inputs('{"v":"12,5","w":"1.234,50"}'::jsonb, ARRAY['v', 'w']);
  IF (v->'p'->>'v')::numeric IS DISTINCT FROM 12.5 OR (v->'p'->>'w')::numeric IS DISTINCT FROM 1234.50 THEN
    RAISE EXCEPTION 'FAIL [Tabelle Komma]: got %', v; END IF;
  -- unberuehrt: JSON-Zahl, fehlender Key, JSON-null, fremder Key; leer/Leerzeichen -> ''
  v := finance.fn_resolve_numeric_inputs('{"n":12.345,"z":null,"e":"","s":"  ","t":"abc"}'::jsonb, ARRAY['n', 'z', 'e', 's', 'm']);
  IF v->'p' IS DISTINCT FROM '{"n":12.345,"z":null,"e":"","s":"","t":"abc"}'::jsonb THEN
    RAISE EXCEPTION 'FAIL [unberuehrt]: got %', v; END IF;
  -- unlesbar: erster unlesbarer Key mit Rohwert, kein RAISE
  v := finance.fn_resolve_numeric_inputs('{"a":"1","b":"abc","c":"x"}'::jsonb, ARRAY['a', 'b', 'c']);
  IF (v->>'ok')::boolean IS DISTINCT FROM false OR v->>'reason' IS DISTINCT FROM 'b must be a number, got abc.' THEN
    RAISE EXCEPTION 'FAIL [unlesbar]: got %', v; END IF;
  RAISE NOTICE 'PASS [fn_resolve_numeric_inputs] Wertetabelle = x::numeric; Komma lesbar; leer/JSON unberuehrt; abc -> ok:false';
END $$;

-- fn_create_loan / fn_set_loan
DO $$
DECLARE
  v_debit INT; v_loan INT; v_r JSONB; v_base JSONB; k TEXT; v_row finance.loans%ROWTYPE;
BEGIN
  v_debit := (finance.fn_create_account('{"name":"__test_nio_cl_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_base := jsonb_build_object('name', '__test_nio_cl__', 'lender', 'Testbank', 'original_amount', '10000.00',
              'current_balance', '8000', 'interest_rate', '3.5', 'monthly_annuity', '400', 'schedule_day_of_month', '1',
              'first_payment_date', (CURRENT_DATE + 10)::text, 'debit_account_id', v_debit);
  FOREACH k IN ARRAY ARRAY['original_amount', 'current_balance', 'interest_rate', 'monthly_annuity'] LOOP
    PERFORM pg_temp.expect_reject('create_loan ' || k || ' abc', format('finance.fn_create_loan(%L::jsonb)',
      v_base || jsonb_build_object(k, 'abc')), '%' || k || '%abc%');
  END LOOP;
  v_r := finance.fn_create_loan(v_base);
  v_loan := (v_r->>'loan_id')::int;
  SELECT * INTO v_row FROM finance.loans WHERE id = v_loan;
  IF v_row.original_amount IS DISTINCT FROM 10000 OR v_row.interest_rate IS DISTINCT FROM 3.5
     OR (v_r->>'remaining_debt')::numeric IS DISTINCT FROM 8000
     OR (SELECT amount FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int) IS DISTINCT FROM -400 THEN
    RAISE EXCEPTION 'FAIL [create_loan Text-Werte]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [create_loan] je Zahlfeld abc -> ok:false ohne Zeile; Text-Werte wie ::numeric';

  FOREACH k IN ARRAY ARRAY['interest_rate', 'monthly_annuity', 'original_amount'] LOOP
    PERFORM pg_temp.expect_reject('set_loan ' || k || ' abc', format('finance.fn_set_loan(%L::jsonb)',
      jsonb_build_object('loan_id', v_loan, k, 'abc')), '%' || k || '%abc%');
  END LOOP;
  v_r := finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'interest_rate', '4.25'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT interest_rate FROM finance.loans WHERE id = v_loan) IS DISTINCT FROM 4.25 THEN
    RAISE EXCEPTION 'FAIL [set_loan 4.25]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [set_loan] je Zahlfeld abc -> ok:false, Kredit unveraendert; 4.25 wie ::numeric';
END $$;

-- fn_create_pension / fn_set_pension
DO $$
DECLARE
  v_acct INT; v_id INT; v_r JSONB; v_base JSONB; k TEXT; v_row finance.pension%ROWTYPE;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__test_nio_pen_acct__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_base := jsonb_build_object('name', '__test_nio_pen__', 'pension_type', 'ruerup', 'current_value', '10000.50',
              'guaranteed_monthly_pension', '250.5', 'contribution_amount', '150', 'debit_account_id', v_acct,
              'first_payment_date', (CURRENT_DATE + 3)::text);
  FOREACH k IN ARRAY ARRAY['current_value', 'guaranteed_monthly_pension', 'contribution_amount'] LOOP
    PERFORM pg_temp.expect_reject('create_pension ' || k || ' abc', format('finance.fn_create_pension(%L::jsonb)',
      v_base || jsonb_build_object(k, 'abc')), '%' || k || '%abc%');
  END LOOP;
  v_r := finance.fn_create_pension(v_base);
  v_id := (v_r->>'pension_id')::int;
  SELECT * INTO v_row FROM finance.pension WHERE id = v_id;
  IF v_row.current_value IS DISTINCT FROM 10000.50 OR v_row.guaranteed_monthly_pension IS DISTINCT FROM 250.5
     OR (SELECT amount FROM finance.recurring_payments WHERE id = v_row.recurring_payment_id) IS DISTINCT FROM -150 THEN
    RAISE EXCEPTION 'FAIL [create_pension Text-Werte]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [create_pension] je Zahlfeld abc -> ok:false ohne Zeile; Text-Werte wie ::numeric';

  FOREACH k IN ARRAY ARRAY['current_value', 'guaranteed_monthly_pension', 'contribution_amount'] LOOP
    PERFORM pg_temp.expect_reject('set_pension ' || k || ' abc', format('finance.fn_set_pension(%L::jsonb)',
      jsonb_build_object('pension_id', v_id, k, 'abc')), '%' || k || '%abc%');
  END LOOP;
  v_r := finance.fn_set_pension(jsonb_build_object('pension_id', v_id, 'guaranteed_monthly_pension', '300.75'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT guaranteed_monthly_pension FROM finance.pension WHERE id = v_id) IS DISTINCT FROM 300.75 THEN
    RAISE EXCEPTION 'FAIL [set_pension 300.75]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [set_pension] je Zahlfeld abc -> ok:false, Vorsorge unveraendert; 300.75 wie ::numeric';
END $$;

-- fn_create_savings_goal / fn_set_savings_goal
DO $$
DECLARE
  v_giro INT; v_topf INT; v_goal INT; v_r JSONB; v_base JSONB; k TEXT;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__test_nio_csg_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_topf := (finance.fn_create_account('{"name":"__test_nio_csg_topf__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  -- ohne target_date: die genannte Rate gilt (mit Datum leitete fn_savings_rate_schedule sie ab)
  v_base := jsonb_build_object('name', '__test_nio_csg__', 'target_amount', '5000.00', 'monthly_savings_rate', '100', 'account_id', v_giro, 'reserve_account_id', v_topf,
              'schedule_day_of_month', 1, 'first_payment_date', CURRENT_DATE::text);
  FOREACH k IN ARRAY ARRAY['target_amount', 'monthly_savings_rate', 'already_saved', 'target_months'] LOOP
    PERFORM pg_temp.expect_reject('create_savings_goal ' || k || ' abc', format('finance.fn_create_savings_goal(%L::jsonb)',
      v_base || jsonb_build_object(k, 'abc')), '%' || k || '%abc%');
  END LOOP;
  v_r := finance.fn_create_savings_goal(v_base);
  v_goal := (v_r->>'goal_id')::int;
  IF (SELECT target_amount FROM finance.savings_goals WHERE id = v_goal) IS DISTINCT FROM 5000
     OR (SELECT amount FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int) IS DISTINCT FROM -100 THEN
    RAISE EXCEPTION 'FAIL [create_savings_goal Text-Werte]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [create_savings_goal] je Zahlfeld abc -> ok:false ohne Zeile; Text-Werte wie ::numeric';

  FOREACH k IN ARRAY ARRAY['target_amount', 'monthly_savings_rate', 'target_months'] LOOP
    PERFORM pg_temp.expect_reject('set_savings_goal ' || k || ' abc', format('finance.fn_set_savings_goal(%L::jsonb)',
      jsonb_build_object('goal_id', v_goal, k, 'abc')), '%' || k || '%abc%');
  END LOOP;
  v_r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_goal, 'target_amount', '6000.50'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT target_amount FROM finance.savings_goals WHERE id = v_goal) IS DISTINCT FROM 6000.50 THEN
    RAISE EXCEPTION 'FAIL [set_savings_goal 6000.50]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [set_savings_goal] je Zahlfeld abc -> ok:false, Ziel unveraendert; 6000.50 wie ::numeric';
END $$;

-- fn_set_recurring_payment: amount; fn_set_savings_plan: new_amount
DO $$
DECLARE
  v_acct INT; v_rp INT; v_r JSONB; v_settle INT; v_plan_rp INT;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__test_nio_srp_acct__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_rp := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__test_nio_srp__', 'account_id', v_acct,
            'direction', 'expense', 'amount', 900, 'schedule_unit', 'month', 'first_payment_date', '2026-01-01'))->>'recurring_payment_id')::int;
  PERFORM pg_temp.expect_reject('set_recurring_payment amount abc', format('finance.fn_set_recurring_payment(%L::jsonb)',
    jsonb_build_object('recurring_payment_id', v_rp, 'amount', 'abc', 'valid_from', '2026-06-01')), '%amount%abc%');
  v_r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_rp, 'amount', '1000.50', 'valid_from', '2026-06-01'));
  IF (SELECT amount FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int) IS DISTINCT FROM -1000.50 THEN
    RAISE EXCEPTION 'FAIL [set_recurring_payment 1000.50]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [set_recurring_payment] amount abc -> ok:false, Zeile unveraendert; 1000.50 wie ::numeric';

  v_settle := (finance.fn_create_account('{"name":"__test_nio_ssp_settle__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__test_nio_ssp_depot__', 'account_type', 'stocks_depot',
            'currency', 'EUR', 'settlement_id', v_settle));
  v_r := finance.fn_create_savings_plan(jsonb_build_object('name', '__test_nio_ssp__', 'depot_name', '__test_nio_ssp_depot__',
           'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'security_name', 'Beispiel', 'amount', 100,
           'schedule_unit', 'month', 'first_payment_date', '2026-05-01'));
  v_plan_rp := (v_r->>'recurring_payment_id')::int;
  -- offene Alt-Vorkommen vor heute sperren den Split (wie test_fn_set_savings_plan)
  INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
  SELECT o.recurring_payment_id, (o.due_date::text)::date FROM finance.fn_recurring_due_open(CURRENT_DATE) o
   WHERE o.recurring_payment_id = v_plan_rp AND o.due_date < CURRENT_DATE ON CONFLICT DO NOTHING;
  PERFORM pg_temp.expect_reject('set_savings_plan new_amount abc', format('finance.fn_set_savings_plan(%L::jsonb)',
    jsonb_build_object('savings_plan_name', '__test_nio_ssp__', 'new_amount', 'abc')), '%new_amount%abc%');
  v_r := finance.fn_set_savings_plan(jsonb_build_object('savings_plan_name', '__test_nio_ssp__', 'new_amount', '150.50'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT amount FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int) IS DISTINCT FROM -150.50 THEN
    RAISE EXCEPTION 'FAIL [set_savings_plan 150.50]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [set_savings_plan] new_amount abc -> ok:false, Plan unveraendert; 150.50 wie ::numeric';
END $$;

ROLLBACK;
