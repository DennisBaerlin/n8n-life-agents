-- tests/db/finance/test_prop_depot_trade_vs_holding.sql
-- Eigenschafts-Test: fn_book_stock_buy und fn_book_stock_sell gegen Depot-Sicht, Verrechnungskonto und Sparziel.
--   H1 Verrechnungskonto: Kauf -(Stueck x Kurs + Gebuehr), Verkauf +(Stueck x Kurs - Gebuehr)
--   H2 Stueck in depot_holdings_overview = Kaeufe - Verkaeufe; Einstand = gleitender Durchschnitt (hier nachgerechnet),
--      ein Verkauf aendert ihn nicht; alles verkauft -> die Position verschwindet aus der Sicht
--   H3 Sparplan-Kauf eines Sparziels: Depot-Anteil +Kaufbetrag, Ziel-Geld auf dem Verrechnungskonto wird umgeschichtet,
--      der Fortschritt steigt nur um den neuen Teil
--   H4 Verkauf fuer das Ziel: Fortschritt unveraendert, der Anteil wandert vom Depot aufs Verrechnungskonto
--   H5 bestaetigter Stand: dieselben Trades, Grenze an wechselnden Tagen (fn_offset_confirmed_trade) -> Stueck, Einstand und
--      Buchwert wie ohne Grenze, das Konto bewegt nur, was danach liegt; ohne Grenze (fn_release_trade_offsets) zaehlt alles
-- Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.share(p_goal int, p_acct int) RETURNS numeric LANGUAGE sql AS $f$
  SELECT coalesce(sum(share_eur), 0) FROM finance.savings_goal_account_share WHERE goal_id = p_goal AND account_id = p_acct;
$f$;

DO $$
DECLARE
  v_giro INT; v_depot INT; v_pot INT; v_res JSONB; r RECORD; v_h INT;
  v_sh NUMERIC := 0; v_cost NUMERIC := 0; v_amt NUMERIC; v_b0 NUMERIC; v_vsh NUMERIC; v_avg NUMERIC; v_bv NUMERIC;
  v_goal INT; v_rp INT; v_x NUMERIC; v_c NUMERIC; v_c0 NUMERIC; v_c1 NUMERIC; v_ds NUMERIC; v_gs NUMERIC; v_m NUMERIC;
  v_n INT := 0; v_k INT := 0; v_due DATE;
BEGIN
  -- Startbetrag vor dem ersten Kauf: danach gehen Kauf und Verkauf als Geld durchs Konto
  v_giro := (finance.fn_create_account(jsonb_build_object('name','__prop_tr_giro__','account_type','cash','opening_balance',30000,
    'opening_balance_date',(current_date - 40)::text))->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name','__prop_tr_depot__','account_type','stocks_depot','settlement_id',v_giro))->>'account_id')::int;

  -- H1/H2
  FOR r IN SELECT * FROM (VALUES
      (1, 'buy', 10.0, 20.15, 1.00), (2, 'buy', 3.5, 24.80, 0.00), (3, 'sell', 4.0, 26.00, 1.00), (4, 'buy', 0.12345678, 19.95, 0.50),
      (5, 'sell', 2.0, 15.00, 0.00), (6, 'buy', 6.0, 22.22, 2.50), (7, 'sell', 13.62345678, 23.10, 1.00)
    ) x(n, kind, sh, px, fee) ORDER BY n LOOP
    v_b0 := finance.fn_get_balance(v_giro);
    IF r.kind = 'buy' THEN
      v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id',v_depot,'settlement_id',v_giro,'isin','DE00PROPTRDE','symbol','PTR',
        'shares',r.sh,'price_per_share',r.px,'order_fee',r.fee,'quote_currency','EUR','transaction_date',current_date - 20 + r.n));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H Kauf %: %', r.n, v_res; END IF;
      v_h := (v_res->>'holding_id')::int;
      v_amt := -(SELECT -amount FROM finance.transactions WHERE id = (v_res->>'buy_tx_id')::int);
      v_sh := v_sh + r.sh; v_cost := v_cost + (-v_amt);
      IF abs(-v_amt - (r.sh * r.px + r.fee)) > 0.005 THEN RAISE EXCEPTION 'FAIL H1 Kaufbetrag %: %', r.n, -v_amt; END IF;
    ELSE
      v_res := finance.fn_book_stock_sell(jsonb_build_object('settlement_id',v_giro,'holding_id',v_h,'shares',r.sh,'price_per_share',r.px,
        'order_fee',r.fee,'quote_currency','EUR','transaction_date',current_date - 20 + r.n));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H Verkauf %: %', r.n, v_res; END IF;
      v_amt := (v_res->>'proceeds')::numeric;
      IF abs(v_amt - (r.sh * r.px - r.fee)) > 0.005 THEN RAISE EXCEPTION 'FAIL H1 Erloes %: %', r.n, v_amt; END IF;
      v_cost := v_cost - v_cost * r.sh / v_sh;   -- Durchschnitt bleibt
      v_sh := v_sh - r.sh;
    END IF;
    IF finance.fn_get_balance(v_giro) - v_b0 <> v_amt THEN
      RAISE EXCEPTION 'FAIL H1 Saldo %: % statt %', r.n, finance.fn_get_balance(v_giro) - v_b0, v_amt; END IF;
    v_vsh := NULL;
    SELECT shares, average_purchase_price, book_value INTO v_vsh, v_avg, v_bv FROM finance.depot_holdings_overview WHERE holding_id = v_h;
    IF v_sh = 0 THEN
      IF v_vsh IS NOT NULL THEN RAISE EXCEPTION 'FAIL H2 leere Position noch sichtbar: %', v_vsh; END IF;
    ELSE
      IF v_vsh <> v_sh OR abs(v_avg - v_cost / v_sh) > 0.000001 OR abs(v_bv - v_cost) > 0.01 THEN
        RAISE EXCEPTION 'FAIL H2 %: Stueck % (soll %), Einstand % (soll %), Buchwert % (soll %)', r.n, v_vsh, v_sh, v_avg, v_cost / v_sh, v_bv, v_cost; END IF;
      IF (v_res->>(CASE WHEN r.kind = 'buy' THEN 'total_shares' ELSE 'remaining_shares' END))::numeric <> v_vsh THEN
        RAISE EXCEPTION 'FAIL H2 Rueckgabe %: %', r.n, v_res; END IF;
    END IF;
    v_n := v_n + 1;
  END LOOP;

  -- H3/H4: Sparziel mit Sparplan; 150 liegen schon als Ziel-Geld auf dem Verrechnungskonto
  v_pot := (finance.fn_create_account('{"name":"__prop_tr_pot__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_res := finance.fn_create_savings_goal(jsonb_build_object('name','__prop_tr_goal__','target_amount',9000,'target_date',current_date + 900,
    'monthly_savings_rate',100,'account_id',v_giro,'reserve_account_id',v_pot,'schedule_day_of_month',1,'first_payment_date',current_date + 7));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H3 Ziel: %', v_res; END IF;
  v_goal := (v_res->>'goal_id')::int;
  v_res := finance.fn_create_savings_plan(jsonb_build_object('name','__prop_tr_plan__','depot_name','__prop_tr_depot__','isin','DE00PROPPLAN',
    'symbol','PPL','security_name','Plan AG','amount',90,'schedule_interval',1,'schedule_unit','month','first_payment_date',current_date + 2));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H3 Plan: %', v_res; END IF;
  v_rp := (v_res->>'recurring_payment_id')::int;
  v_res := finance.fn_set_savings_goal(jsonb_build_object('goal_id',v_goal,'link_savings_plan_name','__prop_tr_plan__'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H3 Verknuepfung: %', v_res; END IF;
  v_res := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id',v_goal,'account_id',v_giro,'amount',150));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H3 Zuordnung: %', v_res; END IF;

  -- Kauf 1 zahlt komplett aus Ziel-Geld (90 <= 150), Kauf 2 teils (60 Ziel, 30 neu), Kauf 3 nur neu
  FOR v_due IN SELECT o.due_date FROM finance.fn_recurring_due_open(current_date, current_date + 200) o
               WHERE o.recurring_payment_id = v_rp ORDER BY 1 LIMIT 3 LOOP
    SELECT current_amount INTO v_c0 FROM finance.savings_goal_progress WHERE id = v_goal;
    v_ds := pg_temp.share(v_goal, v_depot); v_gs := pg_temp.share(v_goal, v_giro);
    v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id',v_depot,'settlement_id',v_giro,'isin','DE00PROPPLAN','symbol','PPL',
      'shares',4,'price_per_share',22.25,'order_fee',1,'recurring_payment_id',v_rp,'due_date',v_due));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H3 Kauf %: %', v_due, v_res; END IF;
    v_x := 4 * 22.25 + 1;
    v_c := LEAST(v_gs, v_x);
    SELECT current_amount INTO v_c1 FROM finance.savings_goal_progress WHERE id = v_goal;
    IF pg_temp.share(v_goal, v_depot) - v_ds <> v_x OR v_gs - pg_temp.share(v_goal, v_giro) <> v_c OR v_c1 - v_c0 <> v_x - v_c THEN
      RAISE EXCEPTION 'FAIL H3 %: Depot +% (soll %), Konto -% (soll %), Fortschritt +% (soll %)', v_due,
        pg_temp.share(v_goal, v_depot) - v_ds, v_x, v_gs - pg_temp.share(v_goal, v_giro), v_c, v_c1 - v_c0, v_x - v_c; END IF;
    IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(current_date, current_date + 200) o WHERE o.recurring_payment_id = v_rp AND o.due_date = v_due) THEN
      RAISE EXCEPTION 'FAIL H3 % bleibt offen', v_due; END IF;
    v_k := v_k + 1;
  END LOOP;
  IF v_k <> 3 THEN RAISE EXCEPTION 'FAIL H3 setup: nur % Ausfuehrungen', v_k; END IF;

  -- H4: Verkauf mit Ziel, einmal kleiner und einmal groesser als der Depot-Anteil
  v_h := finance.fn_depot_holding_id(v_depot, 'DE00PROPPLAN', 'PPL');
  FOREACH v_x IN ARRAY ARRAY[3, 9]::numeric[] LOOP
    SELECT current_amount INTO v_c0 FROM finance.savings_goal_progress WHERE id = v_goal;
    v_ds := pg_temp.share(v_goal, v_depot); v_gs := pg_temp.share(v_goal, v_giro);
    v_res := finance.fn_book_stock_sell(jsonb_build_object('settlement_id',v_giro,'holding_id',v_h,'shares',v_x,'price_per_share',30,
      'order_fee',0.75,'quote_currency','EUR','savings_goal_name','__prop_tr_goal__'));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H4 Verkauf %: %', v_x, v_res; END IF;
    v_m := LEAST(v_ds, v_x * 30 - 0.75);
    SELECT current_amount INTO v_c1 FROM finance.savings_goal_progress WHERE id = v_goal;
    IF (v_res->>'derisk_amount')::numeric <> v_m OR v_ds - pg_temp.share(v_goal, v_depot) <> v_m
       OR pg_temp.share(v_goal, v_giro) - v_gs <> v_m OR v_c1 <> v_c0 OR (v_res->>'current_amount')::numeric <> round(v_c1, 2) THEN
      RAISE EXCEPTION 'FAIL H4 %: soll % Depot -% Konto +% Fortschritt % -> %, %', v_x, v_m, v_ds - pg_temp.share(v_goal, v_depot),
        pg_temp.share(v_goal, v_giro) - v_gs, v_c0, v_c1, v_res; END IF;
  END LOOP;

  RAISE NOTICE 'PASS prop depot trade vs holding [% Trades, Sparplan und Umschichten]', v_n;
END $$;

-- H5
DO $$
DECLARE
  v_giro INT; v_depot INT; v_res JSONB; r RECORD; v_h INT; v_tx INT; v_cut INT; v_after NUMERIC; v_all NUMERIC; v_n INT;
  v_row TEXT; v_soll TEXT; v_b NUMERIC;
BEGIN
  -- Grenze = Tag n des letzten gedeckten Trades; 0 = keine Grenze (Vergleichslauf)
  FOREACH v_cut IN ARRAY ARRAY[0, 1, 3, 4, 6] LOOP
    v_giro := (finance.fn_create_account(jsonb_build_object('name','__prop_h5_giro_' || v_cut,'account_type','cash','opening_balance',30000,
      'opening_balance_date',(current_date - 40)::text))->>'account_id')::int;
    v_depot := (finance.fn_create_account(jsonb_build_object('name','__prop_h5_depot_' || v_cut,'account_type','stocks_depot','settlement_id',v_giro))->>'account_id')::int;
    IF v_cut > 0 THEN
      v_res := finance.fn_reconcile_account(jsonb_build_object('account_id',v_giro,'confirmed_balance',30000,'reconciliation_date',(current_date - 20 + v_cut)::text));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H5 Abgleich: %', v_res; END IF;
    END IF;
    v_after := 0; v_all := 0;
    FOR r IN SELECT * FROM (VALUES
        (1, 'buy', 10.0, 20.15, 1.00), (2, 'buy', 3.5, 24.80, 0.00), (3, 'sell', 4.0, 26.00, 1.00),
        (4, 'buy', 0.12345678, 19.95, 0.50), (5, 'sell', 2.0, 15.00, 0.00), (6, 'buy', 6.0, 22.22, 2.50)
      ) x(n, kind, sh, px, fee) ORDER BY n LOOP
      v_b := finance.fn_get_balance(v_giro);
      IF r.kind = 'buy' THEN
        v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id',v_depot,'settlement_id',v_giro,'isin','DE00PROPTRH5','symbol','PH5',
          'shares',r.sh,'price_per_share',r.px,'order_fee',r.fee,'quote_currency','EUR','transaction_date',current_date - 20 + r.n));
        v_h := (v_res->>'holding_id')::int; v_tx := (v_res->>'buy_tx_id')::int;
      ELSE
        v_res := finance.fn_book_stock_sell(jsonb_build_object('settlement_id',v_giro,'holding_id',v_h,'shares',r.sh,'price_per_share',r.px,
          'order_fee',r.fee,'quote_currency','EUR','transaction_date',current_date - 20 + r.n));
        v_tx := (v_res->>'sell_tx_id')::int;
      END IF;
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL H5 Trade %: %', r.n, v_res; END IF;
      v_all := v_all + (SELECT amount FROM finance.transactions WHERE id = v_tx);
      IF r.n > v_cut THEN
        v_after := v_after + (SELECT amount FROM finance.transactions WHERE id = v_tx);
        -- nach der Grenze: nichts gegenzubuchen, auch bei erneuter Pruefung
        IF finance.fn_offset_confirmed_trade(v_tx) IS NOT NULL THEN RAISE EXCEPTION 'FAIL H5 Trade % nach der Grenze gegengebucht', r.n; END IF;
      END IF;
      IF finance.fn_get_balance(v_giro) <> 30000 + v_after OR (v_res->>'settlement_change')::numeric <> finance.fn_get_balance(v_giro) - v_b THEN
        RAISE EXCEPTION 'FAIL H5 Grenze %, Trade %: Konto % statt %', v_cut, r.n, finance.fn_get_balance(v_giro), 30000 + v_after; END IF;
    END LOOP;
    SELECT concat_ws('/', shares, average_purchase_price, book_value) INTO v_row FROM finance.depot_holdings_overview WHERE holding_id = v_h;
    IF v_cut = 0 THEN v_soll := v_row; END IF;
    IF v_row IS DISTINCT FROM v_soll THEN RAISE EXCEPTION 'FAIL H5 Grenze %: Position % statt %', v_cut, v_row, v_soll; END IF;

    -- Grenze faellt weg: jeder gedeckte Trade zaehlt genau einmal, die Position bleibt
    UPDATE finance.accounts SET last_reconciled_at = NULL, last_reconciled_balance = NULL WHERE id = v_giro;
    v_n := jsonb_array_length(finance.fn_release_trade_offsets(v_giro));
    SELECT concat_ws('/', shares, average_purchase_price, book_value) INTO v_row FROM finance.depot_holdings_overview WHERE holding_id = v_h;
    IF v_n <> v_cut OR finance.fn_get_balance(v_giro) <> 30000 + v_all OR v_row IS DISTINCT FROM v_soll
       OR finance.fn_release_trade_offsets(v_giro) <> '[]'::jsonb THEN
      RAISE EXCEPTION 'FAIL H5 Freigabe, Grenze %: % Zeilen, Konto % statt %, Position %', v_cut, v_n, finance.fn_get_balance(v_giro), 30000 + v_all, v_row; END IF;
  END LOOP;
  RAISE NOTICE 'PASS prop depot trade vs holding [bestaetigter Stand an 4 Grenzen]';
END $$;

ROLLBACK;
