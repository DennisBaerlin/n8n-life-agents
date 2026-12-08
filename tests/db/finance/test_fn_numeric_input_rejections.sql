-- tests/db/finance/test_fn_numeric_input_rejections.sql
-- Freie Zahl-Eingaben der finance-Schreib-fns: eine unlesbare Zahl ("abc") wird {ok:false, reason} mit Feld und
--   Rohwert, ohne Exception und ohne geschriebene Zeile; gueltige Eingaben liefern denselben Wert wie der
--   ::numeric-Cast. Dazu die Wertetabelle fn_parse_numeric_or_null(x, schalter) = x::numeric samt den bewussten
--   Abweichungen (Tausenderpunkt, Komma). Werte erfunden.
BEGIN;

-- Wertetabelle: Alle umgestellten Felder (Geld, Stueck, Kurs) lesen mit Schalter false. Jede Schreibweise, die der
--   Cast las, liefert exakt den Cast-Wert; Soll-Zeilen nennen die bewussten Abweichungen.
DO $$
DECLARE
  r RECORD;
BEGIN
  -- (a) Schalter false = Cast fuer jede cast-gueltige Schreibweise (auch Geld mit drei Nachkommastellen)
  FOR r IN SELECT x FROM unnest(ARRAY['100', '1234.50', '12.5', '0.125', '1.234', '10.005', '2.5', '-5', '+7', ' 42 ',
                                       '.5', '5.', '1e3', '1E-7', '0.00000001', '250.12345678', '1234.5678']) x LOOP
    IF finance.fn_parse_numeric_or_null(r.x, false) IS DISTINCT FROM r.x::numeric THEN
      RAISE EXCEPTION 'FAIL [Tabelle %]: % statt %', r.x, finance.fn_parse_numeric_or_null(r.x, false), r.x::numeric;
    END IF;
  END LOOP;
  -- (b) Soll-Zeilen der bewussten Abweichungen: x | Schalter | neu | Cast. Die true-Zeilen belegen, warum die
  --     Geldfelder hier false lesen: der Tausenderpunkt aenderte cast-gueltige Werte ("10.005" -> 10005).
  FOR r IN SELECT * FROM (VALUES
      ('1.234,50', false, 1234.50::numeric, 'error'),     -- deutsche Schreibweise, der Cast warf
      ('12,5',     false, 12.5::numeric,    'error'),     -- Dezimalkomma, der Cast warf
      ('100 EUR',  false, 100::numeric,     'error'),     -- Waehrung abgestreift, der Cast warf
      ('abc',      false, NULL::numeric,    'error'),     -- unlesbar -> NULL -> {ok:false}
      ('1.000.000', false, NULL::numeric,   'error'),     -- mehrere Punkte ohne Tausender-Schalter: auch fuer den Cast unlesbar
      ('10.005',   true,  10005::numeric,   '10.005'),    -- nicht genutzt: Tausenderpunkt veraenderte den Wert
      ('0.125',    true,  125::numeric,     '0.125')) t(x, sw, want, old) LOOP
    IF finance.fn_parse_numeric_or_null(r.x, r.sw) IS DISTINCT FROM r.want THEN
      RAISE EXCEPTION 'FAIL [Soll % / %]: erwartet %, got %', r.x, r.sw, r.want, finance.fn_parse_numeric_or_null(r.x, r.sw);
    END IF;
    IF r.old <> 'error' AND r.old::numeric = r.want THEN
      RAISE EXCEPTION 'FAIL [Soll % / %]: als Abweichung gefuehrt, ist aber gleich', r.x, r.sw;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS [Wertetabelle] gleiche Werte fuer gueltige Schreibweisen, Abweichungen wie Soll';
END $$;

-- fn_book_transaction: amount
DO $$
DECLARE
  v_acct INT; v_r JSONB; v_n INT;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__test_nir_btx__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  BEGIN
    v_r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct, 'amount', 'abc', 'direction', 'inflow'));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [book_transaction abc]: Exception statt ok:false: %', SQLERRM;
  END;
  SELECT count(*) INTO v_n FROM finance.transactions WHERE account_id = v_acct;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%Amount%abc%' OR v_n <> 0 THEN
    RAISE EXCEPTION 'FAIL [book_transaction abc]: got %, Zeilen %', v_r, v_n;
  END IF;
  v_r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct, 'amount', '1234.50', 'direction', 'inflow'));
  IF (v_r->>'amount')::numeric IS DISTINCT FROM 1234.50 THEN
    RAISE EXCEPTION 'FAIL [book_transaction 1234.50]: got %', v_r; END IF;
  v_r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct, 'amount', '12.5', 'direction', 'outflow'));
  IF (v_r->>'amount')::numeric IS DISTINCT FROM -12.5 THEN
    RAISE EXCEPTION 'FAIL [book_transaction 12.5]: got %', v_r; END IF;
  -- JSON-Zahl mit drei Nachkommastellen (interne Aufrufer): bleibt der Zahlwert, kein Tausenderpunkt
  v_r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct, 'amount', 12.345, 'direction', 'inflow'));
  IF (v_r->>'amount')::numeric IS DISTINCT FROM 12.35 THEN
    RAISE EXCEPTION 'FAIL [book_transaction JSON 12.345]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [book_transaction] abc -> ok:false ohne Zeile; 1234.50/12.5/JSON 12.345 wie ::numeric';
END $$;

-- fn_create_recurring_payment: amount
DO $$
DECLARE
  v_acct INT; v_r JSONB; v_amt NUMERIC;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__test_nir_rp__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  BEGIN
    v_r := finance.fn_create_recurring_payment(jsonb_build_object('name', '__test_nir_rp_bad__', 'account_id', v_acct,
             'direction', 'expense', 'amount', 'abc', 'schedule_unit', 'month', 'first_payment_date', (CURRENT_DATE + 3)::text));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [create_recurring_payment abc]: Exception statt ok:false: %', SQLERRM;
  END;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%mount%abc%'
     OR EXISTS (SELECT 1 FROM finance.recurring_payments WHERE name = '__test_nir_rp_bad__') THEN
    RAISE EXCEPTION 'FAIL [create_recurring_payment abc]: got %', v_r;
  END IF;
  v_r := finance.fn_create_recurring_payment(jsonb_build_object('name', '__test_nir_rp_ok__', 'account_id', v_acct,
           'direction', 'expense', 'amount', '250.50', 'schedule_unit', 'month', 'first_payment_date', (CURRENT_DATE + 3)::text));
  SELECT amount INTO v_amt FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int;
  IF v_amt IS DISTINCT FROM -250.50 THEN
    RAISE EXCEPTION 'FAIL [create_recurring_payment 250.50]: gespeichert %, got %', v_amt, v_r; END IF;
  v_r := finance.fn_create_recurring_payment(jsonb_build_object('name', '__test_nir_rp_json__', 'account_id', v_acct,
           'direction', 'income', 'amount', 12.345, 'schedule_unit', 'month', 'first_payment_date', (CURRENT_DATE + 3)::text));
  SELECT amount INTO v_amt FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int;
  IF round(v_amt, 2) IS DISTINCT FROM 12.35 AND v_amt IS DISTINCT FROM 12.345 THEN
    RAISE EXCEPTION 'FAIL [create_recurring_payment JSON 12.345]: gespeichert %, got %', v_amt, v_r; END IF;
  RAISE NOTICE 'PASS [create_recurring_payment] abc -> ok:false ohne Zeile; 250.50/JSON 12.345 wie ::numeric';
END $$;

-- fn_create_recurring_transfer: amount
DO $$
DECLARE
  v_a INT; v_b INT; v_r JSONB; v_amt NUMERIC;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_nir_rt_a__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__test_nir_rt_b__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  BEGIN
    v_r := finance.fn_create_recurring_transfer(jsonb_build_object('name', '__test_nir_rt_bad__', 'from_account_id', v_a,
             'to_account_id', v_b, 'amount', 'abc', 'schedule_unit', 'month', 'first_payment_date', (CURRENT_DATE + 3)::text));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [create_recurring_transfer abc]: Exception statt ok:false: %', SQLERRM;
  END;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%mount%abc%'
     OR EXISTS (SELECT 1 FROM finance.recurring_payments WHERE name = '__test_nir_rt_bad__') THEN
    RAISE EXCEPTION 'FAIL [create_recurring_transfer abc]: got %', v_r;
  END IF;
  v_r := finance.fn_create_recurring_transfer(jsonb_build_object('name', '__test_nir_rt_ok__', 'from_account_id', v_a,
           'to_account_id', v_b, 'amount', '100.25', 'schedule_unit', 'month', 'first_payment_date', (CURRENT_DATE + 3)::text));
  SELECT amount INTO v_amt FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int;
  IF v_amt IS DISTINCT FROM -100.25 THEN
    RAISE EXCEPTION 'FAIL [create_recurring_transfer 100.25]: gespeichert %, got %', v_amt, v_r; END IF;
  RAISE NOTICE 'PASS [create_recurring_transfer] abc -> ok:false ohne Zeile; 100.25 wie ::numeric';
END $$;

-- fn_create_savings_plan: amount
DO $$
DECLARE
  v_settle INT; v_r JSONB; v_amt NUMERIC;
BEGIN
  v_settle := (finance.fn_create_account('{"name":"__test_nir_sp_settle__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__test_nir_sp_depot__', 'account_type', 'stocks_depot',
            'currency', 'EUR', 'settlement_id', v_settle));
  BEGIN
    v_r := finance.fn_create_savings_plan(jsonb_build_object('name', '__test_nir_sp_bad__', 'depot_name', '__test_nir_sp_depot__',
             'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'security_name', 'Beispiel', 'amount', 'abc',
             'schedule_unit', 'month', 'first_payment_date', (CURRENT_DATE + 3)::text));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [create_savings_plan abc]: Exception statt ok:false: %', SQLERRM;
  END;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%mount%abc%'
     OR EXISTS (SELECT 1 FROM finance.savings_plans WHERE name = '__test_nir_sp_bad__') THEN
    RAISE EXCEPTION 'FAIL [create_savings_plan abc]: got %', v_r;
  END IF;
  v_r := finance.fn_create_savings_plan(jsonb_build_object('name', '__test_nir_sp_ok__', 'depot_name', '__test_nir_sp_depot__',
           'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'security_name', 'Beispiel', 'amount', '100.50',
           'schedule_unit', 'month', 'first_payment_date', (CURRENT_DATE + 3)::text));
  SELECT amount INTO v_amt FROM finance.recurring_payments WHERE id = (v_r->>'recurring_payment_id')::int;
  IF abs(v_amt) IS DISTINCT FROM 100.50 THEN
    RAISE EXCEPTION 'FAIL [create_savings_plan 100.50]: gespeichert %, got %', v_amt, v_r; END IF;
  RAISE NOTICE 'PASS [create_savings_plan] abc -> ok:false ohne Zeile; 100.50 wie ::numeric';
END $$;

-- fn_book_stock_buy (shares) und fn_book_stock_sell (shares, price_per_share)
DO $$
DECLARE
  v_settle INT; v_depot INT; v_hold INT; v_r JSONB; v_n INT; v_sh NUMERIC;
BEGIN
  v_settle := (finance.fn_create_account('{"name":"__test_nir_tr_settle__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name', '__test_nir_tr_depot__', 'account_type', 'stocks_depot',
               'currency', 'EUR', 'settlement_id', v_settle))->>'account_id')::int;
  BEGIN
    v_r := finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed', true, 'depot_id', v_depot,
             'settlement_id', v_settle, 'isin', 'IE00B4L5Y983', 'symbol', 'IUSQ', 'shares', 'abc', 'price_per_share', '80'));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [book_stock_buy shares abc]: Exception statt ok:false: %', SQLERRM;
  END;
  SELECT count(*) INTO v_n FROM finance.transactions WHERE account_id = v_settle;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%hare%abc%' OR v_n <> 0 THEN
    RAISE EXCEPTION 'FAIL [book_stock_buy shares abc]: got %, Zeilen %', v_r, v_n;
  END IF;
  v_r := finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed', true, 'depot_id', v_depot,
           'settlement_id', v_settle, 'isin', 'IE00B4L5Y983', 'symbol', 'IUSQ', 'shares', '2.5', 'price_per_share', '80'));
  v_hold := (v_r->>'holding_id')::int;
  SELECT shares INTO v_sh FROM finance.depot_holdings WHERE id = v_hold;
  IF v_sh IS DISTINCT FROM 2.5 THEN
    RAISE EXCEPTION 'FAIL [book_stock_buy 2.5]: shares %, got %', v_sh, v_r; END IF;
  RAISE NOTICE 'PASS [book_stock_buy] shares abc -> ok:false ohne Zeile; 2.5 wie ::numeric';

  SELECT count(*) INTO v_n FROM finance.transactions WHERE account_id = v_settle;
  BEGIN
    v_r := finance.fn_book_stock_sell(jsonb_build_object('price_currency_confirmed', true, 'settlement_id', v_settle,
             'holding_id', v_hold, 'shares', 'abc', 'price_per_share', '90'));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [book_stock_sell shares abc]: Exception statt ok:false: %', SQLERRM;
  END;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%hare%abc%' THEN
    RAISE EXCEPTION 'FAIL [book_stock_sell shares abc]: got %', v_r;
  END IF;
  BEGIN
    v_r := finance.fn_book_stock_sell(jsonb_build_object('price_currency_confirmed', true, 'settlement_id', v_settle,
             'holding_id', v_hold, 'shares', '1', 'price_per_share', 'abc'));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [book_stock_sell price abc]: Exception statt ok:false: %', SQLERRM;
  END;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%rice%abc%' THEN
    RAISE EXCEPTION 'FAIL [book_stock_sell price abc]: got %', v_r;
  END IF;
  -- unlesbarer Kurs neben total_credited: Ablehnung statt still aus dem Gesamtbetrag abgeleitet
  v_r := finance.fn_book_stock_sell(jsonb_build_object('price_currency_confirmed', true, 'settlement_id', v_settle,
           'holding_id', v_hold, 'shares', '1', 'price_per_share', 'abc', 'total_credited', '90'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%rice%abc%' THEN
    RAISE EXCEPTION 'FAIL [book_stock_sell price abc + total]: got %', v_r;
  END IF;
  IF (SELECT count(*) FROM finance.transactions WHERE account_id = v_settle) <> v_n THEN
    RAISE EXCEPTION 'FAIL [book_stock_sell abc]: Zeile geschrieben'; END IF;
  v_r := finance.fn_book_stock_sell(jsonb_build_object('price_currency_confirmed', true, 'settlement_id', v_settle,
           'holding_id', v_hold, 'shares', '1.5', 'price_per_share', '90.5'));
  SELECT shares INTO v_sh FROM finance.depot_holdings WHERE id = v_hold;
  IF v_sh IS DISTINCT FROM 1.0 OR (v_r->>'proceeds')::numeric IS DISTINCT FROM 135.75 THEN
    RAISE EXCEPTION 'FAIL [book_stock_sell 1.5 @ 90.5]: shares %, got %', v_sh, v_r; END IF;
  RAISE NOTICE 'PASS [book_stock_sell] shares/price abc -> ok:false ohne Zeile; 1.5 @ 90.5 wie ::numeric';
END $$;

-- fn_book_savings_plan_execution: shares, price_per_share
DO $$
DECLARE
  v_settle INT; v_r JSONB; v_n INT; v_sh NUMERIC;
BEGIN
  v_settle := (finance.fn_create_account('{"name":"__test_nir_spe_settle__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__test_nir_spe_depot__', 'account_type', 'stocks_depot',
            'currency', 'EUR', 'settlement_id', v_settle));
  v_r := finance.fn_create_savings_plan(jsonb_build_object('name', '__test_nir_spe_plan__', 'depot_name', '__test_nir_spe_depot__',
           'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'security_name', 'Beispiel', 'amount', 100,
           'schedule_unit', 'month', 'first_payment_date', (CURRENT_DATE - 5)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'SETUP FAIL [savings_plan]: %', v_r; END IF;
  BEGIN
    v_r := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name', '__test_nir_spe_plan__',
             'shares', 'abc', 'price_per_share', '100'));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [savings_plan_execution shares abc]: Exception statt ok:false: %', SQLERRM;
  END;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%hares%abc%' THEN
    RAISE EXCEPTION 'FAIL [savings_plan_execution shares abc]: got %', v_r;
  END IF;
  BEGIN
    v_r := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name', '__test_nir_spe_plan__',
             'shares', '1', 'price_per_share', 'abc'));
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'FAIL [savings_plan_execution price abc]: Exception statt ok:false: %', SQLERRM;
  END;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE '%rice%abc%' THEN
    RAISE EXCEPTION 'FAIL [savings_plan_execution price abc]: got %', v_r;
  END IF;
  SELECT count(*) INTO v_n FROM finance.transactions WHERE account_id = v_settle;
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL [savings_plan_execution abc]: % Zeilen geschrieben', v_n; END IF;
  v_r := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name', '__test_nir_spe_plan__',
           'shares', '0.8', 'price_per_share', '125.25'));
  SELECT shares INTO v_sh FROM finance.depot_holdings WHERE id = (v_r->>'holding_id')::int;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_sh IS DISTINCT FROM 0.8
     OR (v_r->>'total_cost')::numeric IS DISTINCT FROM 100.20 THEN
    RAISE EXCEPTION 'FAIL [savings_plan_execution 0.8 @ 125.25]: shares %, got %', v_sh, v_r; END IF;
  RAISE NOTICE 'PASS [book_savings_plan_execution] shares/price abc -> ok:false ohne Zeile; 0.8 @ 125.25 wie ::numeric';
END $$;

ROLLBACK;
