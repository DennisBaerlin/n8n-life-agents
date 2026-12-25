-- tests/db/finance/test_prop_savings_link_vs_execution.sql
-- Eigenschafts-Test: ein von Hand eingetragener Kauf, den der Monats-Check einem Sparplan zuordnet, gegen dieselbe Ausfuehrung,
-- die der Bot selbst gebucht haette. Verglichen wird die lesende Seite (pg_temp.stand): offene Termine, Ziel-Anteil je Konto,
-- Ziel-Fortschritt, Salden und Bestand.
--   V1 zugeordnet = ausgefuehrt (fn_apply_savings_links gegen fn_book_stock_buy mit Termin)
--   V2 geloest = vorher (fn_release_savings_links), und erneut zugeordnet = ausgefuehrt
--   V3 die Reserve allein hin und zurueck laesst alles, wie es war (fn_book_goal_buy_reserve, fn_void_goal_reserve)
-- Kombinationen: Ziel-Geld auf dem Verrechnungskonto (keins, ein Teil, mehr als der Kauf) x Kauftag vor/am/nach dem Termin
-- x Betrag wie geplant oder knapp daneben. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.stand(p_goal int, p_cash int, p_depot int) RETURNS text LANGUAGE sql AS $f$
  SELECT concat_ws(' | ',
    (SELECT string_agg(d.recurring_payment_id || '@' || d.due_date, ',' ORDER BY d.due_date) FROM finance.fn_recurring_due_open(core.fn_today() - 20, core.fn_today() + 20) d),
    (SELECT string_agg(s.account_id || '=' || trim_scale(s.share_native), ',' ORDER BY s.account_id) FROM finance.savings_goal_account_share s
      WHERE s.goal_id = p_goal AND s.share_native <> 0),
    (SELECT trim_scale(current_amount) FROM finance.savings_goal_progress WHERE id = p_goal),
    trim_scale(finance.fn_get_balance(p_cash)),
    (SELECT trim_scale(sum(shares)) FROM finance.depot_holdings WHERE account_id = p_depot));
$f$;

DO $$
DECLARE
  T DATE := core.fn_today(); v JSONB; r RECORD; v_cash INT; v_depot INT; v_pot INT; v_goal INT; v_rp INT; v_due DATE; v_in JSONB; v_tx INT;
  v_booked JSONB; v_ids INT[]; v_soll TEXT; v_vor TEXT; v_ist TEXT; v_n INT := 0;
BEGIN
  v_cash := (finance.fn_create_account(jsonb_build_object('name','__prop_sl_cash__','account_type','cash','currency','EUR','opening_balance',5000,
    'opening_balance_date',(T - 40)::text))->>'account_id')::int;
  v_pot := (finance.fn_create_account('{"name":"__prop_sl_pot__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name','__prop_sl_depot__','account_type','stocks_depot','currency','EUR',
    'settlement_id',v_cash))->>'account_id')::int;
  v_due := T - 4;
  v := finance.fn_create_savings_plan(jsonb_build_object('name','__prop_sl_plan__','depot_name','__prop_sl_depot__','isin','IE00TESTULM1',
    'symbol','ULM','security_name','Ulmen ETF','amount',100,'schedule_interval',1,'schedule_unit','week','depot_execution_days','none',
    'first_payment_date',v_due::text));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL V setup Plan: %', v; END IF;
  v_rp := (v->>'recurring_payment_id')::int;
  v := finance.fn_create_savings_goal(jsonb_build_object('name','__prop_sl_goal__','target_amount',9000,'target_date',(T + 4000)::text,
    'reserve_account_id',v_pot,'account_id',v_cash,'schedule_day_of_month',1,'first_payment_date',(T + 25)::text));
  v_goal := (v->>'goal_id')::int;
  v := finance.fn_set_savings_goal(jsonb_build_object('goal_id',v_goal,'link_savings_plan_name','__prop_sl_plan__'));
  IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL V setup Ziel: %', v; END IF;

  FOR r IN SELECT * FROM (VALUES (0), (30), (250)) g(geld), (VALUES (-2), (0), (3)) t(tage), (VALUES (100.00), (98.40)) b(betrag) LOOP
    v_soll := NULL;
    v_in := jsonb_build_object('depot_id',v_depot,'settlement_id',v_cash,'quote_currency','EUR','isin','IE00TESTULM1','name','Ulmen ETF',
      'shares','2','cost_basis_total',r.betrag,'transaction_date',(v_due + r.tage)::text);
    BEGIN
      IF r.geld > 0 THEN
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id) VALUES (v_cash, r.geld, T - 10, 'other', v_goal);
      END IF;
      BEGIN   -- Vergleich: der Bot bucht die Ausfuehrung selbst
        v := finance.fn_book_stock_buy(v_in || jsonb_build_object('recurring_payment_id',v_rp,'due_date',v_due));
        IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL V Ausfuehrung %: %', r, v; END IF;
        v_soll := pg_temp.stand(v_goal, v_cash, v_depot);
        RAISE EXCEPTION 'zurueck' USING ERRCODE = 'P0099';
      EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL;
      END;
      v := finance.fn_book_stock_buy(v_in);
      IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL V Handkauf %: %', r, v; END IF;
      v_tx := (v->>'buy_tx_id')::int;
      v_vor := pg_temp.stand(v_goal, v_cash, v_depot);
      IF v_vor = v_soll THEN RAISE EXCEPTION 'FAIL V %: der Handkauf allein erledigt den Termin schon: %', r, v_vor; END IF;

      v_booked := finance.fn_statement_link_savings(v_cash, jsonb_build_array(jsonb_build_object('trade',true,'transaction_id',v_tx,
        'tx_date',v_due + r.tage,'amount',-r.betrag)), '[]', T - 1);
      FOR i IN 1..2 LOOP   -- zweimal: nach dem Loesen geht alles noch einmal genauso
        v_ids := finance.fn_apply_savings_links(v_booked);
        v_ist := pg_temp.stand(v_goal, v_cash, v_depot);
        IF v_ids IS DISTINCT FROM ARRAY[v_tx] OR v_ist IS DISTINCT FROM v_soll THEN
          RAISE EXCEPTION 'FAIL V1 % Runde %: zugeordnet %, ausgefuehrt %', r, i, v_ist, v_soll; END IF;
        v := finance.fn_release_savings_links(v_ids);
        v_ist := pg_temp.stand(v_goal, v_cash, v_depot);
        IF v IS NOT NULL OR v_ist IS DISTINCT FROM v_vor THEN RAISE EXCEPTION 'FAIL V2 % Runde %: geloest %, vorher % (%)', r, i, v_ist, v_vor, v; END IF;
      END LOOP;

      UPDATE finance.transactions SET recurring_payment_id = v_rp, recurring_due_date = v_due WHERE id = v_tx;
      v_vor := pg_temp.stand(v_goal, v_cash, v_depot);
      PERFORM finance.fn_book_goal_buy_reserve(v_tx);
      v_ist := pg_temp.stand(v_goal, v_cash, v_depot);
      IF v_ist IS DISTINCT FROM v_soll THEN RAISE EXCEPTION 'FAIL V3 % hin: %, soll %', r, v_ist, v_soll; END IF;
      v := finance.fn_void_goal_reserve(ARRAY[v_tx]);
      v_ist := pg_temp.stand(v_goal, v_cash, v_depot);
      IF v IS NOT NULL OR v_ist IS DISTINCT FROM v_vor THEN RAISE EXCEPTION 'FAIL V3 % zurueck: %, vorher % (%)', r, v_ist, v_vor, v; END IF;
      v_n := v_n + 1;
      RAISE EXCEPTION 'zurueck' USING ERRCODE = 'P0099';
    EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL;
    END;
  END LOOP;
  IF v_n <> 18 THEN RAISE EXCEPTION 'FAIL V: nur % von 18 Kombinationen geprueft', v_n; END IF;
  RAISE NOTICE 'PASS prop savings link vs execution [18 Kombinationen]';
END $$;

ROLLBACK;
