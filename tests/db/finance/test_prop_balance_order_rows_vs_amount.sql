-- tests/db/finance/test_prop_balance_order_rows_vs_amount.sql
-- Eigenschafts-Test: der vorgeschlagene Dauerauftrag gegen die Zeilen von „So gerechnet“, ueber Rhythmen, Alltag, Eingaenge und Auftraege.
--   Die Zeilen gelten ab calc_on, wie in „So gerechnet“
--   T1 Kopf = Summe der Zeilen; Bedarf = Abgaenge + Puffer - Eingaenge; Jahreswert = 12 Monatswerte (bis auf Runden)
--   T2 neuer Betrag = kleinstes volles Vielfaches des Schritts, das den Bedarf ohne die uebrigen Auftraege deckt; Puffer heute = Eingaenge - Abgaenge
--   T3 den Vorschlag uebernommen: am selben Tag und am Tag danach keine Frage mehr, und ab calc_on bleibt der Puffer uebrig
-- Werte erfunden.
BEGIN;
UPDATE finance.accounts SET status = 'closed';
CREATE FUNCTION pg_temp.item(p_acc int, p_today date) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT e FROM jsonb_array_elements(finance.fn_balance_order_findings(p_today)->'items') e WHERE (e->>'account_id')::int = p_acc $f$;
CREATE FUNCTION pg_temp.total(p jsonb) RETURNS numeric LANGUAGE sql AS $f$ SELECT COALESCE(sum((e->>'monthly')::numeric), 0) FROM jsonb_array_elements(p) e $f$;

DO $$
DECLARE
  t date := CURRENT_DATE; v_start date := (date_trunc('month', CURRENT_DATE) - interval '26 months')::date;
  h int; g int; r record; i jsonb; n jsonb; n1 jsonb; v_later int := 0; v_rest numeric; v_id int; v_n int := 0; v_res jsonb; v_dirs text[] := '{}';
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__prv_haus__', 'cash', 'EUR', 'active') RETURNING id INTO h;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__prv_giro__', 'cash', 'EUR', 'active') RETURNING id INTO g;
  PERFORM finance.fn_add_recurring_payment(g, 6000, 'Gehalt', 1::smallint, 'month', 27::smallint, v_start + 26, v_start, NULL, NULL, NULL);
  UPDATE finance.accounts SET everyday_monthly = 0 WHERE id = g;
  -- zwei Auszuege ohne offene Zeilen: der geschaetzte Alltag ist 0, der juengste ist aktuell
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (h, t - 200, t - 140, 0, 0, 'EUR', 1, 1, 0, 0), (h, t - 90, t - 10, 0, 0, 'EUR', 1, 1, 0, 0);
  FOR r IN SELECT * FROM (VALUES (733.33)) a(amt), (VALUES (1, 'week'), (1, 'month'), (3, 'month'), (1, 'year')) b(every, unit),
                         (VALUES (NULL::numeric), (212.47)) c(everyday), (VALUES (0), (99.95)) d(income), (VALUES ('{}'::numeric[]), ('{100}'), ('{900,300}'), ('{9000}')) e(orders), (VALUES (1), (-1)) f(dom), (VALUES (0), (30), (250)) k(rate)
            WHERE k.rate = 0 OR (b.every = 1 AND b.unit = 'month') LOOP
    BEGIN
      UPDATE finance.accounts SET everyday_monthly = r.everyday WHERE id = h;
      PERFORM finance.fn_add_recurring_payment(h, -r.amt, 'Wechselnd', r.every::smallint, r.unit::finance.schedule_unit, CASE WHEN r.unit = 'week' THEN NULL ELSE 10 END::smallint, v_start + 9, v_start, NULL, NULL, NULL),
              finance.fn_add_recurring_payment(h, -77.77, 'Strom', 1::smallint, 'month', 20::smallint, v_start + 19, v_start, NULL, NULL, NULL);
      IF r.income > 0 THEN PERFORM finance.fn_add_recurring_payment(h, r.income, 'Nebenjob', 1::smallint, 'month', 12::smallint, v_start + 11, v_start, NULL, NULL, NULL); END IF;
      -- letzte Rate am 10. des uebernaechsten Monats: je nach Tag gehoert sie zur ersten oder auch zur zweiten Ausfuehrung
      IF r.rate > 0 THEN PERFORM finance.fn_add_recurring_payment(h, -r.rate, 'Rate', 1::smallint, 'month', 10::smallint, v_start + 9, v_start, (date_trunc('month', t) + interval '2 months 10 days')::date, NULL, NULL); END IF;
      FOR v_id IN SELECT finance.fn_add_recurring_payment(g, -o, 'Ausgleich ' || o, 1::smallint, 'month', r.dom::smallint,
                           finance.fn_schedule_first_occurrence(v_start, 1, 'month', r.dom::smallint, NULL), v_start, NULL, NULL, NULL) FROM unnest(r.orders) o LOOP
        UPDATE finance.recurring_payments SET target_account_id = h WHERE id = v_id;
      END LOOP;

      i := pg_temp.item(h, t);
      IF i IS NULL THEN RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'keine Frage'; END IF;
      n := finance.fn_balance_order_need(h, (i->>'calc_on')::date, t);
      n1 := finance.fn_balance_order_need(h, (i->>'on_date')::date, t);
      v_later := v_later + (i->>'calc_on' <> i->>'on_date')::int;
      -- T1
      IF (n->>'outflow')::numeric IS DISTINCT FROM pg_temp.total(n->'rows') OR (n->>'income')::numeric IS DISTINCT FROM pg_temp.total(n->'incomes')
         OR (n->>'order_total')::numeric IS DISTINCT FROM pg_temp.total(n->'orders')
         OR (n->>'need')::numeric IS DISTINCT FROM pg_temp.total(n->'rows') + 50 - pg_temp.total(n->'incomes')
         OR EXISTS (SELECT 1 FROM jsonb_array_elements((n->'rows') || (n->'incomes')) e WHERE abs((e->>'yearly')::numeric - 12 * (e->>'monthly')::numeric) > 0.06) THEN
        RAISE EXCEPTION 'FAIL [T1 %]: %', r, n; END IF;
      -- T2
      v_rest := (n->>'need')::numeric - (n->>'order_total')::numeric + COALESCE((i->>'old_amount')::numeric, 0);
      IF (i->>'new_amount')::numeric % 50 <> 0 OR (i->>'new_amount')::numeric < v_rest OR (i->>'new_amount')::numeric - 50 >= v_rest
         OR (i->>'outflow')::numeric IS DISTINCT FROM (n1->>'outflow')::numeric
         OR (i->>'buffer_now')::numeric IS DISTINCT FROM pg_temp.total(n1->'incomes') + pg_temp.total(n1->'orders') - pg_temp.total(n1->'rows')
         OR (i->>'direction') IS DISTINCT FROM (CASE WHEN r.orders = '{}' THEN 'new' WHEN (i->>'new_amount')::numeric > r.orders[1] THEN 'up' ELSE 'down' END) THEN
        RAISE EXCEPTION 'FAIL [T2 %]: % zu %', r, i, n; END IF;
      -- T3
      IF i->>'direction' = 'new' THEN
        v_res := finance.fn_create_recurring_transfer(jsonb_build_object('name', 'Ausgleich', 'from_account_id', g, 'to_account_id', h, 'amount', (i->>'new_amount')::numeric,
                   'schedule_interval', 1, 'schedule_unit', 'month', 'schedule_day_of_month', (i->>'day')::int, 'first_payment_date', i->>'on_date'));
      ELSE
        v_res := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', (i->>'order_head_id')::int, 'amount', (i->>'new_amount')::numeric, 'valid_from', i->>'on_date'));
      END IF;
      IF (v_res->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [T3 Uebernehmen %]: %', r, v_res; END IF;
      n := finance.fn_balance_order_need(h, (i->>'calc_on')::date, t);
      IF pg_temp.item(h, t) IS NOT NULL OR pg_temp.item(h, t + 1) IS NOT NULL OR (n->>'order_total')::numeric < (n->>'need')::numeric THEN
        RAISE EXCEPTION 'FAIL [T3 %]: % / % nach %', r, pg_temp.item(h, t), pg_temp.item(h, t + 1), i; END IF;
      v_n := v_n + 1; v_dirs := v_dirs || (i->>'direction');
      RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
  END LOOP;
  IF v_n < 130 OR v_later < 15 OR NOT v_dirs @> '{up,down,new}' THEN RAISE EXCEPTION 'FAIL [Umfang]: % Faelle, % erst spaeter genug, %', v_n, v_later, (SELECT array_agg(DISTINCT d) FROM unnest(v_dirs) d); END IF;
  RAISE NOTICE 'PASS [Zeilen gegen Betrag] % Faelle, % erst spaeter genug', v_n, v_later;
END $$;
ROLLBACK;
