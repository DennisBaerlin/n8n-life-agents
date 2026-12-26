-- ============================================================
-- test_view_planned_changes: geplante Aenderungen und Jahresbetraege in den Lese-Ansichten der Agenten
--   planned_changes (active_recurring_payments, loan_overview) nennt schon gespeicherte spaetere Betraege, sonst NULL; fn_recurring_later_planned
--   sagt dasselbe. annual_equivalent_eur rechnet aus dem Betrag je Ausfuehrung, nicht aus dem gerundeten Monatswert.
-- ============================================================
BEGIN;
DO $$
DECLARE
  v_acct int; v_id int; v_l int; r jsonb; v_t date := core.fn_today(); v_from date := (date_trunc('month', core.fn_today()) + interval '3 months')::date; v text; n numeric;
BEGIN
  INSERT INTO finance.accounts (name, account_type) VALUES ('__t_pc', 'cash') RETURNING id INTO v_acct;
  v_id := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__t_pc strom', 'account_id', v_acct, 'direction', 'expense', 'amount', 80,
             'schedule_unit', 'month', 'first_payment_date', 'today'))->>'recurring_payment_id')::int;
  SELECT planned_changes INTO v FROM finance.active_recurring_payments WHERE id = v_id;
  IF v IS NOT NULL THEN RAISE EXCEPTION 'FAIL [ohne Plan leer: %]', v; END IF;

  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'amount', 95, 'valid_from', v_from));
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'Setup: %', r; END IF;
  SELECT planned_changes INTO v FROM finance.active_recurring_payments WHERE id = v_id;
  IF v IS DISTINCT FROM '95.00 from ' || v_from THEN RAISE EXCEPTION 'FAIL [planned_changes: %]', v; END IF;
  IF finance.fn_recurring_later_planned(v_id, v_t)->>'later_planned' IS DISTINCT FROM v
     OR jsonb_array_length(finance.fn_recurring_later_planned(v_id, v_t)->'card_lines') <> 1
     OR finance.fn_recurring_later_planned(v_id, v_from) <> '{}'::jsonb THEN
    RAISE EXCEPTION 'FAIL [fn_recurring_later_planned gleich: %]', finance.fn_recurring_later_planned(v_id, v_t); END IF;
  RAISE NOTICE 'PASS [planned_changes Zahlung]';

  -- anderer Rhythmus: steht dabei; reiner Tageswechsel: gleicher Betrag, als unveraendert benannt
  v_id := finance.fn_add_recurring_payment(v_acct, -50, '__t_pc woche', 1::smallint, 'week', NULL, v_t, v_t, NULL, NULL, NULL);
  PERFORM finance.fn_split_recurring_payment(v_id, v_from, -200, 1::smallint, 'month', 1::smallint, NULL, NULL, NULL);
  SELECT planned_changes INTO v FROM finance.active_recurring_payments WHERE id = v_id;
  IF v IS DISTINCT FROM '200.00 from ' || v_from || ' (monthly, on day 1)' THEN RAISE EXCEPTION 'FAIL [Rhythmus: %]', v; END IF;
  v_id := finance.fn_add_recurring_payment(v_acct, -80, '__t_pc tag', 1::smallint, 'month', NULL, date_trunc('month', v_t)::date, v_t, NULL, NULL, NULL);
  r := finance.fn_split_recurring_payment(v_id, v_from, NULL, NULL, NULL, 10::smallint, NULL, NULL, NULL);
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'Setup Tag: %', r; END IF;
  SELECT planned_changes INTO v FROM finance.active_recurring_payments WHERE id = v_id;
  IF v IS NULL OR v !~ '^80\.00 \(unchanged\) from [0-9-]+ \(monthly, on day 10\)$' THEN RAISE EXCEPTION 'FAIL [nur der Tag: %]', v; END IF;
  -- Einzeltag leer und derselbe Tag ausgeschrieben sind derselbe Rhythmus
  v_id := finance.fn_add_recurring_payment(v_acct, -80, '__t_pc anker', 1::smallint, 'month', NULL, date_trunc('month', v_t)::date, v_t, NULL, NULL, NULL);
  PERFORM finance.fn_split_recurring_payment(v_id, v_from, -90, NULL, NULL, 1::smallint, NULL, NULL, NULL);
  SELECT planned_changes INTO v FROM finance.active_recurring_payments WHERE id = v_id;
  IF v IS DISTINCT FROM '90.00 from ' || v_from THEN RAISE EXCEPTION 'FAIL [gleicher Tag: %]', v; END IF;
  RAISE NOTICE 'PASS [planned_changes Rhythmus und Tag]';

  v_l := (finance.fn_create_loan(jsonb_build_object('name', '__t_pc kredit', 'lender', 'Testbank', 'original_amount', 10000, 'interest_rate', 3, 'monthly_annuity', 200,
             'debit_account_id', v_acct, 'first_payment_date', v_t + 5))->>'loan_id')::int;
  r := finance.fn_set_loan(jsonb_build_object('loan_id', v_l, 'monthly_annuity', 250, 'effective_from', (v_from + 40)::text));
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'Setup Kredit: %', r; END IF;
  SELECT planned_changes INTO v FROM finance.loan_overview WHERE id = v_l;
  IF v IS NULL OR v NOT LIKE '250.00 from %' THEN RAISE EXCEPTION 'FAIL [planned_changes Kredit: %]', v; END IF;
  RAISE NOTICE 'PASS [planned_changes Kredit]';

  v_id := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__t_pc abo', 'account_id', v_acct, 'direction', 'expense', 'amount', 7.35,
             'schedule_unit', 'week', 'first_payment_date', 'today'))->>'recurring_payment_id')::int;
  SELECT annual_equivalent_eur INTO n FROM finance.monthly_cashflow_overview WHERE id = v_id;
  IF n IS DISTINCT FROM finance.fn_annual_equivalent(-7.35, 1, 'week', 1) THEN RAISE EXCEPTION 'FAIL [Jahr woechentlich: %]', n; END IF;
  v_id := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__t_pc handy', 'account_id', v_acct, 'direction', 'expense', 'amount', 29.99,
             'schedule_unit', 'month', 'first_payment_date', 'today'))->>'recurring_payment_id')::int;
  SELECT annual_equivalent_eur INTO n FROM finance.monthly_cashflow_overview WHERE id = v_id;
  IF n IS DISTINCT FROM -359.88 THEN RAISE EXCEPTION 'FAIL [Jahr monatlich: %]', n; END IF;
  RAISE NOTICE 'PASS [annual_equivalent_eur]';
END $$;

-- Geplante Pause: letzter Tag gesetzt, danach Neustart -> die Ansicht nennt die Luecke, geordnet mit einem geplanten Betrag.
DO $$
DECLARE T date := core.fn_today(); m date := (date_trunc('month', core.fn_today()) + interval '2 months')::date; v_acct int; v_id int; r jsonb; v text;
BEGIN
  INSERT INTO finance.accounts (name, account_type) VALUES ('__t_pp', 'cash') RETURNING id INTO v_acct;
  v_id := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__t_pp sport', 'account_id', v_acct, 'direction', 'expense', 'amount', 30,
             'schedule_unit', 'month', 'first_payment_date', 'today'))->>'recurring_payment_id')::int;
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'valid_to', (m - 1)::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'Setup Ende: %', r; END IF;
  SELECT planned_changes INTO v FROM finance.active_recurring_payments WHERE id = v_id;
  IF v IS NOT NULL THEN RAISE EXCEPTION 'FAIL [nur ein Ende ist keine Pause: %]', v; END IF;
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'status', 'active', 'valid_from', (m + interval '3 months')::date::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'Setup Neustart: %', r; END IF;
  SELECT planned_changes INTO v FROM finance.active_recurring_payments WHERE name = '__t_pp sport';
  IF v IS DISTINCT FROM 'paused from ' || m || ' to ' || ((m + interval '3 months')::date - 1) THEN RAISE EXCEPTION 'FAIL [Pause: %]', v; END IF;
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', (SELECT max(id) FROM finance.recurring_payments WHERE name = '__t_pp sport'), 'amount', 35, 'valid_from', (m + interval '5 months')::date::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'Setup Betrag: %', r; END IF;
  SELECT planned_changes INTO v FROM finance.active_recurring_payments WHERE name = '__t_pp sport';
  IF v IS DISTINCT FROM 'paused from ' || m || ' to ' || ((m + interval '3 months')::date - 1) || ', 35.00 from ' || (m + interval '5 months')::date THEN
    RAISE EXCEPTION 'FAIL [Pause und Betrag: %]', v; END IF;
  -- vor der Pause geplant und durch sie weggefallen: das leere Glied verdeckt die Pause nicht, ihr neuer Betrag steht dabei
  v_id := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__t_pp kurs', 'account_id', v_acct, 'direction', 'expense', 'amount', 50,
             'schedule_unit', 'month', 'first_payment_date', 'today'))->>'recurring_payment_id')::int;
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'amount', 60, 'valid_from', (m + interval '1 month')::date::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'Setup Betrag vor der Pause: %', r; END IF;
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', v_id, 'valid_to', (m - 1)::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'Setup Ende 2: %', r; END IF;
  r := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', (SELECT max(id) FROM finance.recurring_payments WHERE name = '__t_pp kurs'), 'status', 'active', 'valid_from', (m + interval '3 months')::date::text));
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'Setup Neustart 2: %', r; END IF;
  SELECT planned_changes INTO v FROM finance.active_recurring_payments WHERE name = '__t_pp kurs';
  IF v IS NULL OR v NOT LIKE 'paused from ' || m || ' to ' || ((m + interval '3 months')::date - 1) || '%' THEN RAISE EXCEPTION 'FAIL [Pause nach leerem Glied: %]', v; END IF;
  RAISE NOTICE 'PASS [planned_changes Pause]';
END $$;

ROLLBACK;
