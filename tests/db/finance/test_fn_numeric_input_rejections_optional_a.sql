-- tests/db/finance/test_fn_numeric_input_rejections_optional_a.sql
-- Optionale und Pflicht-Zahl-Eingaben der finance-Buchungs-fns (Form NULLIF(p->>'x','')::numeric): ein angegebener,
--   aber unlesbarer Wert ("abc") wird {ok:false, reason} mit Feld und Rohwert, ohne Exception und ohne geschriebene oder
--   geaenderte Zeile; ein gueltiger Wert als Text bucht den Wert, den ::numeric liefert. Teil a: book_*, Kreditrate/-abloesung,
--   Saldo-Abgleich, Immobilien-Verkauf, Order-Gebuehr. Teil b: create_*/set_* und der Baustein. Werte erfunden.
BEGIN;

-- Fingerabdruck aller Tabellen, die eine dieser fns schreibt: gleich vorher/nachher = kein Write
CREATE FUNCTION pg_temp.state() RETURNS text LANGUAGE sql AS $f$
  SELECT md5(concat_ws('|',
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.transactions x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.recurring_payments x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.loans x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.accounts x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.account_balances x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.real_estate x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.savings_goals x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.savings_goal_reserve_entries x),
    (SELECT string_agg(x::text, ',' ORDER BY x::text) FROM finance.depot_holdings x)));
$f$;

-- Ruft p_call (SQL-Ausdruck), erwartet {ok:false} mit reason LIKE p_like, keine Exception, keinen Write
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

-- fn_book_interest_occurrence: amount (optional, Override)
DO $$
DECLARE
  v_acct INT; v_r JSONB;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__test_nio_int__","account_type":"cash","currency":"EUR","interest_rate":4,"interest_credit_unit":"year","interest_valid_from":"2026-01-01"}'::jsonb)->>'account_id')::int;
  PERFORM pg_temp.expect_reject('interest_occurrence amount abc', format('finance.fn_book_interest_occurrence(%L::jsonb)',
    jsonb_build_object('account_id', v_acct, 'value_date', '2027-01-01', 'period_end', '2027-01-01', 'amount', 'abc')), '%amount%abc%');
  v_r := finance.fn_book_interest_occurrence(jsonb_build_object('account_id', v_acct, 'value_date', '2027-01-01',
           'period_end', '2027-01-01', 'amount', '123.45'));
  IF (v_r->>'amount')::numeric IS DISTINCT FROM 123.45 THEN
    RAISE EXCEPTION 'FAIL [interest_occurrence 123.45]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [book_interest_occurrence] amount abc -> ok:false ohne Zeile; 123.45 wie ::numeric';
END $$;

-- fn_book_recurring_occurrence und fn_book_recurring_transfer: amount (optional, Ist-Betrag)
DO $$
DECLARE
  v_a INT; v_b INT; v_rp INT; v_rt INT; v_r JSONB; v_due DATE := CURRENT_DATE + 3; v_amt NUMERIC;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_nio_rec_a__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__test_nio_rec_b__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_rp := (finance.fn_create_recurring_payment(jsonb_build_object('name', '__test_nio_rec_pay__', 'account_id', v_a,
            'direction', 'expense', 'amount', 200, 'schedule_unit', 'month', 'first_payment_date', v_due::text))->>'recurring_payment_id')::int;
  v_rt := (finance.fn_create_recurring_transfer(jsonb_build_object('name', '__test_nio_rec_tr__', 'from_account_id', v_a,
            'to_account_id', v_b, 'amount', 100, 'schedule_unit', 'month', 'first_payment_date', v_due::text))->>'recurring_payment_id')::int;
  IF v_rp IS NULL OR v_rt IS NULL THEN RAISE EXCEPTION 'SETUP FAIL [recurring]'; END IF;

  PERFORM pg_temp.expect_reject('recurring_occurrence amount abc', format('finance.fn_book_recurring_occurrence(%L::jsonb)',
    jsonb_build_object('recurring_payment_id', v_rp, 'due_date', v_due, 'amount', 'abc')), '%amount%abc%');
  PERFORM pg_temp.expect_reject('recurring_transfer amount abc', format('finance.fn_book_recurring_transfer(%L::jsonb)',
    jsonb_build_object('recurring_payment_id', v_rt, 'due_date', v_due, 'amount', 'abc')), '%amount%abc%');
  -- Delegation: das Transfer-Vorkommen ueber fn_book_recurring_occurrence
  PERFORM pg_temp.expect_reject('recurring_occurrence -> transfer amount abc', format('finance.fn_book_recurring_occurrence(%L::jsonb)',
    jsonb_build_object('recurring_payment_id', v_rt, 'due_date', v_due, 'amount', 'abc')), '%amount%abc%');

  v_r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', v_due, 'amount', '180.5'));
  SELECT amount INTO v_amt FROM finance.transactions WHERE id = (v_r->>'transaction_id')::int;
  IF v_amt IS DISTINCT FROM -180.5 THEN
    RAISE EXCEPTION 'FAIL [recurring_occurrence 180.5]: Tx %, got %', v_amt, v_r; END IF;
  v_r := finance.fn_book_recurring_transfer(jsonb_build_object('recurring_payment_id', v_rt, 'due_date', v_due, 'amount', '90.5'));
  SELECT amount INTO v_amt FROM finance.transactions WHERE id = (v_r->>'debit_tx_id')::int;
  IF v_amt IS DISTINCT FROM -90.5 THEN
    RAISE EXCEPTION 'FAIL [recurring_transfer 90.5]: Soll-Bein %, got %', v_amt, v_r; END IF;
  RAISE NOTICE 'PASS [book_recurring_occurrence/_transfer] amount abc -> ok:false ohne Zeile; 180.5/90.5 wie ::numeric';
END $$;

-- fn_get_loan_payment_split (Vorschau), fn_book_loan_payment: payment_amount, principal_amount; fn_settle_loan: settlement_amount
DO $$
DECLARE
  v_debit INT; v_loan INT; v_lacc INT; v_r JSONB;
BEGIN
  v_debit := (finance.fn_create_account('{"name":"__test_nio_loan_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_r := finance.fn_create_loan(jsonb_build_object('name', '__test_nio_loan__', 'lender', 'Testbank',
           'original_amount', 10000, 'current_balance', 10000, 'disbursement_date', CURRENT_DATE::text, 'interest_rate', 3,
           'monthly_annuity', 500, 'schedule_day_of_month', '1', 'first_payment_date', CURRENT_DATE::text, 'debit_account_id', v_debit));
  v_loan := (v_r->>'loan_id')::int; v_lacc := (v_r->>'loan_account_id')::int;
  IF v_loan IS NULL THEN RAISE EXCEPTION 'SETUP FAIL [loan]: %', v_r; END IF;

  PERFORM pg_temp.expect_reject('loan_payment_split payment abc', format('finance.fn_get_loan_payment_split(%L::jsonb)',
    jsonb_build_object('loan_id', v_loan, 'payment_amount', 'abc')), '%payment_amount%abc%');
  PERFORM pg_temp.expect_reject('loan_payment_split principal abc', format('finance.fn_get_loan_payment_split(%L::jsonb)',
    jsonb_build_object('loan_id', v_loan, 'payment_amount', '500', 'principal_amount', 'abc')), '%principal_amount%abc%');
  PERFORM pg_temp.expect_reject('book_loan_payment payment abc', format('finance.fn_book_loan_payment(%L::jsonb)',
    jsonb_build_object('loan_id', v_loan, 'loan_account_id', v_lacc, 'debit_account_id', v_debit, 'payment_amount', 'abc',
                       'payment_date', CURRENT_DATE::text)), '%payment_amount%abc%');
  PERFORM pg_temp.expect_reject('book_loan_payment principal abc', format('finance.fn_book_loan_payment(%L::jsonb)',
    jsonb_build_object('loan_id', v_loan, 'loan_account_id', v_lacc, 'debit_account_id', v_debit, 'payment_amount', '500',
                       'principal_amount', 'abc', 'payment_date', CURRENT_DATE::text)), '%principal_amount%abc%');

  -- gueltig: Vorschau mit Tilgung als Text, Buchung mit Rate als Text (Zins 10000 * 3 % / 12 = 25)
  v_r := finance.fn_get_loan_payment_split(jsonb_build_object('loan_id', v_loan, 'payment_amount', '500', 'principal_amount', '400'));
  IF (v_r->>'interest_portion')::numeric IS DISTINCT FROM 100 OR (v_r->>'principal_amount')::numeric IS DISTINCT FROM 400 THEN
    RAISE EXCEPTION 'FAIL [loan_payment_split 500/400]: got %', v_r; END IF;
  v_r := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_loan, 'loan_account_id', v_lacc, 'debit_account_id', v_debit,
           'payment_amount', '500.00', 'payment_date', CURRENT_DATE::text));
  IF (v_r->>'payment_amount')::numeric IS DISTINCT FROM 500 OR (v_r->>'interest_portion')::numeric IS DISTINCT FROM 25
     OR (v_r->>'remaining_debt')::numeric IS DISTINCT FROM 9525 THEN
    RAISE EXCEPTION 'FAIL [book_loan_payment 500.00]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [loan_payment_split/book_loan_payment] abc -> ok:false ohne Zeile; 500/400 und 500.00 wie ::numeric';

  PERFORM pg_temp.expect_reject('settle_loan amount abc', format('finance.fn_settle_loan(%L::jsonb)',
    jsonb_build_object('loan_name', '__test_nio_loan__', 'debit_account_id', v_debit, 'settlement_amount', 'abc')), '%settlement_amount%abc%');
  v_r := finance.fn_settle_loan(jsonb_build_object('loan_name', '__test_nio_loan__', 'debit_account_id', v_debit,
           'settlement_amount', '9600.50'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'interest')::numeric IS DISTINCT FROM 75.50 THEN
    RAISE EXCEPTION 'FAIL [settle_loan 9600.50]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [settle_loan] settlement_amount abc -> ok:false ohne Zeile; 9600.50 wie ::numeric (Restzins 75.50)';
END $$;

-- fn_reconcile_account: confirmed_balance (Pflicht); fn_sell_real_estate: sale_price (Pflicht)
DO $$
DECLARE
  v_acct INT; v_r JSONB;
BEGIN
  v_acct := (finance.fn_create_account('{"name":"__test_nio_rec_acct__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM pg_temp.expect_reject('reconcile_account abc', format('finance.fn_reconcile_account(%L::jsonb)',
    jsonb_build_object('account_id', v_acct, 'confirmed_balance', 'abc')), '%confirmed_balance%abc%');
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_acct, 'confirmed_balance', '250.50'));
  IF (v_r->>'confirmed_balance')::numeric IS DISTINCT FROM 250.50 OR (v_r->>'difference')::numeric IS DISTINCT FROM 250.50 THEN
    RAISE EXCEPTION 'FAIL [reconcile_account 250.50]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [reconcile_account] confirmed_balance abc -> ok:false ohne Zeile; 250.50 wie ::numeric';

  PERFORM finance.fn_create_real_estate('{"name":"__test_nio_re__","current_value":300000,"owner":"T"}'::jsonb);
  PERFORM pg_temp.expect_reject('sell_real_estate abc', format('finance.fn_sell_real_estate(%L::jsonb)',
    jsonb_build_object('real_estate_name', '__test_nio_re__', 'proceeds_account_id', v_acct, 'sale_price', 'abc')), '%sale_price%abc%');
  v_r := finance.fn_sell_real_estate(jsonb_build_object('real_estate_name', '__test_nio_re__', 'proceeds_account_id', v_acct,
           'sale_price', '320000.50'));
  IF (v_r->>'sale_price')::numeric IS DISTINCT FROM 320000.50
     OR (SELECT current_value FROM finance.real_estate WHERE id = (v_r->>'real_estate_id')::int) IS DISTINCT FROM 320000.50 THEN
    RAISE EXCEPTION 'FAIL [sell_real_estate 320000.50]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [sell_real_estate] sale_price abc -> ok:false ohne Zeile; 320000.50 wie ::numeric';
END $$;

-- fn_book_savings_goal_transfer (auch Zweig reassign) und fn_book_savings_reservation: amount
DO $$
DECLARE
  v_giro INT; v_topf1 INT; v_topf2 INT; v_goal INT; v_r JSONB;
BEGIN
  v_giro  := (finance.fn_create_account('{"name":"__test_nio_sg_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_topf1 := (finance.fn_create_account('{"name":"__test_nio_sg_topf1__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_topf2 := (finance.fn_create_account('{"name":"__test_nio_sg_topf2__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_r := finance.fn_create_savings_goal(jsonb_build_object('name', '__test_nio_sg_goal__', 'target_amount', 5000,
           'target_date', (CURRENT_DATE + 365)::text, 'monthly_savings_rate', 100, 'account_id', v_giro,
           'reserve_account_id', v_topf1, 'schedule_day_of_month', 1, 'first_payment_date', CURRENT_DATE::text));
  v_goal := (v_r->>'goal_id')::int;
  IF v_goal IS NULL THEN RAISE EXCEPTION 'SETUP FAIL [goal]: %', v_r; END IF;

  PERFORM pg_temp.expect_reject('goal_transfer deposit abc', format('finance.fn_book_savings_goal_transfer(%L::jsonb)',
    jsonb_build_object('savings_goal_id', v_goal, 'from_account_id', v_giro, 'to_account_id', v_topf1, 'amount', 'abc',
                       'direction', 'deposit')), '%amount%abc%');
  PERFORM pg_temp.expect_reject('goal_transfer reassign abc', format('finance.fn_book_savings_goal_transfer(%L::jsonb)',
    jsonb_build_object('savings_goal_id', v_goal, 'from_account_id', v_topf1, 'to_account_id', v_topf2, 'amount', 'abc',
                       'direction', 'reassign')), '%amount%abc%');
  v_r := finance.fn_book_savings_goal_transfer(jsonb_build_object('savings_goal_id', v_goal, 'from_account_id', v_giro,
           'to_account_id', v_topf1, 'amount', '500.25', 'direction', 'deposit', 'transaction_date', CURRENT_DATE::text));
  IF (v_r->>'current_amount')::numeric IS DISTINCT FROM 500.25 THEN
    RAISE EXCEPTION 'FAIL [goal_transfer 500.25]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [book_savings_goal_transfer] amount abc (deposit, reassign) -> ok:false ohne Zeile; 500.25 wie ::numeric';

  PERFORM pg_temp.expect_reject('savings_reservation abc', format('finance.fn_book_savings_reservation(%L::jsonb)',
    jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_topf1, 'amount', 'abc')), '%amount%abc%');
  v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_topf1, 'amount', '400.5'));
  IF (v_r->>'reserved')::numeric IS DISTINCT FROM 400.5 OR (v_r->>'delta')::numeric IS DISTINCT FROM -99.75 THEN
    RAISE EXCEPTION 'FAIL [savings_reservation 400.5]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [book_savings_reservation] amount abc -> ok:false ohne Zeile; 400.5 wie ::numeric (delta -99.75)';
END $$;

-- order_fee in fn_book_stock_buy / fn_book_stock_sell / fn_book_savings_plan_execution;
-- fn_book_stock_buy: unlesbarer price_per_share neben cost_basis_total wird abgelehnt statt still abgeleitet
DO $$
DECLARE
  v_settle INT; v_depot INT; v_hold INT; v_r JSONB;
BEGIN
  v_settle := (finance.fn_create_account('{"name":"__test_nio_fee_settle__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name', '__test_nio_fee_depot__', 'account_type', 'stocks_depot',
               'currency', 'EUR', 'settlement_id', v_settle))->>'account_id')::int;
  PERFORM pg_temp.expect_reject('stock_buy order_fee abc', format('finance.fn_book_stock_buy(%L::jsonb)',
    jsonb_build_object('price_currency_confirmed', true, 'depot_id', v_depot, 'settlement_id', v_settle, 'isin', 'IE00B4L5Y983',
                       'symbol', 'IUSQ', 'shares', '2', 'price_per_share', '80', 'order_fee', 'abc')), '%order_fee%abc%');
  PERFORM pg_temp.expect_reject('stock_buy price abc + cost_basis_total', format('finance.fn_book_stock_buy(%L::jsonb)',
    jsonb_build_object('price_currency_confirmed', true, 'depot_id', v_depot, 'settlement_id', v_settle, 'isin', 'IE00B4L5Y983',
                       'symbol', 'IUSQ', 'shares', '2', 'price_per_share', 'abc', 'cost_basis_total', '200')), '%price_per_share%abc%');
  v_r := finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed', true, 'depot_id', v_depot, 'settlement_id', v_settle,
           'isin', 'IE00B4L5Y983', 'symbol', 'IUSQ', 'shares', '2', 'price_per_share', '80', 'order_fee', '1.50'));
  v_hold := (v_r->>'holding_id')::int;
  IF (v_r->>'settlement_change')::numeric IS DISTINCT FROM -161.50
     OR (SELECT order_fee FROM finance.transactions WHERE id = (v_r->>'buy_tx_id')::int) IS DISTINCT FROM 1.50 THEN
    RAISE EXCEPTION 'FAIL [stock_buy fee 1.50]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [book_stock_buy] order_fee abc und Kurs abc neben cost_basis_total -> ok:false ohne Zeile; Gebuehr 1.50 wie ::numeric';

  PERFORM pg_temp.expect_reject('stock_sell order_fee abc', format('finance.fn_book_stock_sell(%L::jsonb)',
    jsonb_build_object('price_currency_confirmed', true, 'settlement_id', v_settle, 'holding_id', v_hold, 'shares', '1',
                       'price_per_share', '90', 'order_fee', 'abc')), '%order_fee%abc%');
  v_r := finance.fn_book_stock_sell(jsonb_build_object('price_currency_confirmed', true, 'settlement_id', v_settle,
           'holding_id', v_hold, 'shares', '1', 'price_per_share', '90', 'order_fee', '1.5'));
  IF (v_r->>'proceeds')::numeric IS DISTINCT FROM 88.50 THEN
    RAISE EXCEPTION 'FAIL [stock_sell fee 1.5]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [book_stock_sell] order_fee abc -> ok:false ohne Zeile; Gebuehr 1.5 wie ::numeric';
END $$;

DO $$
DECLARE
  v_settle INT; v_r JSONB;
BEGIN
  v_settle := (finance.fn_create_account('{"name":"__test_nio_spe_settle__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__test_nio_spe_depot__', 'account_type', 'stocks_depot',
            'currency', 'EUR', 'settlement_id', v_settle));
  v_r := finance.fn_create_savings_plan(jsonb_build_object('name', '__test_nio_spe_plan__', 'depot_name', '__test_nio_spe_depot__',
           'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'security_name', 'Beispiel', 'amount', 100,
           'schedule_unit', 'month', 'first_payment_date', (CURRENT_DATE - 5)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL [savings_plan]: %', v_r; END IF;
  PERFORM pg_temp.expect_reject('savings_plan_execution order_fee abc', format('finance.fn_book_savings_plan_execution(%L::jsonb)',
    jsonb_build_object('savings_plan_name', '__test_nio_spe_plan__', 'shares', '0.8', 'price_per_share', '125', 'order_fee', 'abc')),
    '%order_fee%abc%');
  v_r := finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name', '__test_nio_spe_plan__',
           'shares', '0.8', 'price_per_share', '125', 'order_fee', '0.5'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'total_cost')::numeric IS DISTINCT FROM 100.50 THEN
    RAISE EXCEPTION 'FAIL [savings_plan_execution fee 0.5]: got %', v_r; END IF;
  RAISE NOTICE 'PASS [book_savings_plan_execution] order_fee abc -> ok:false ohne Zeile; Gebuehr 0.5 wie ::numeric';
END $$;

ROLLBACK;
