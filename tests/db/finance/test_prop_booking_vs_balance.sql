-- tests/db/finance/test_prop_booking_vs_balance.sql
-- Eigenschafts-Test: jede Geld-Buchung liest sich auf den Konten genau mit ihrem Betrag.
--   B1 fn_book_dividend (Erfolgsweg): Saldo des Kontos +Betrag, die Rueckgabe nennt denselben Saldo, die Position bleibt
--   B2 fn_book_transfer: Quelle -Betrag, Ziel +Betrag (Fremdwaehrung: +Zielbetrag), die Summe gleicher Waehrung bleibt
--   B3 fn_book_reward: Saldo unveraendert, Bestand +Stueck, Buchwert unveraendert (Zugang ohne Geld)
--   Nach jedem Schritt: gepflegter Saldo = Summe der Buchungen = account_overview.balance. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.bal_ok(p_acct int) RETURNS numeric LANGUAGE plpgsql AS $f$
DECLARE v_b NUMERIC := finance.fn_get_balance(p_acct); v_sum NUMERIC; v_view NUMERIC;
BEGIN
  SELECT coalesce(sum(amount), 0) INTO v_sum FROM finance.transactions WHERE account_id = p_acct;
  SELECT balance INTO v_view FROM finance.account_overview WHERE id = p_acct;
  IF coalesce(v_b, 0) <> v_sum OR coalesce(v_view, 0) <> v_sum THEN
    RAISE EXCEPTION 'FAIL B Saldo Konto %: gepflegt %, Summe %, Uebersicht %', p_acct, v_b, v_sum, v_view; END IF;
  RETURN v_sum;
END $f$;

DO $$
DECLARE
  v_a INT; v_b INT; v_usd INT; v_wallet INT; v_depot INT; v_div INT; v_res JSONB; v_h INT;
  v_x NUMERIC; v_y NUMERIC; v_a0 NUMERIC; v_b0 NUMERIC; v_sh NUMERIC; v_book NUMERIC; v_sh2 NUMERIC; v_book2 NUMERIC;
  v_n INT := 0;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__prop_bal_a__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__prop_bal_b__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_usd := (finance.fn_create_account('{"name":"__prop_bal_usd__","account_type":"cash","currency":"USD"}'::jsonb)->>'account_id')::int;
  v_wallet := (finance.fn_create_account(jsonb_build_object('name','__prop_bal_wallet__','account_type','crypto_depot','settlement_id',v_a))->>'account_id')::int;

  v_depot := (finance.fn_create_account(jsonb_build_object('name','__prop_bal_depot__','account_type','stocks_depot','settlement_id',v_a))->>'account_id')::int;
  v_div := finance.fn_depot_holding_id(v_depot, 'DE00PROPDIVI', 'PDV', '{"name":"Ausschuetter AG"}'::jsonb);

  -- B1
  FOREACH v_x IN ARRAY ARRAY[0.01, 7.30, 128.45, 3210.99]::numeric[] LOOP
    v_a0 := pg_temp.bal_ok(v_a);
    v_res := finance.fn_book_dividend(jsonb_build_object('account_id', v_a, 'amount', v_x, 'holding_id', v_div, 'transaction_date', current_date - v_n));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL B1 %: %', v_x, v_res; END IF;
    IF pg_temp.bal_ok(v_a) - v_a0 <> v_x OR (v_res->>'account_balance')::numeric <> v_a0 + v_x THEN
      RAISE EXCEPTION 'FAIL B1 Dividende %: Saldo % -> %, Rueckgabe %', v_x, v_a0, finance.fn_get_balance(v_a), v_res->>'account_balance'; END IF;
    IF (SELECT shares FROM finance.depot_holdings WHERE id = v_div) <> 0 THEN RAISE EXCEPTION 'FAIL B1 Bestand bewegt bei %', v_x; END IF;
    v_n := v_n + 1;
  END LOOP;

  -- B2: gleiche Waehrung, hin und zurueck
  FOR v_x, v_y IN SELECT * FROM (VALUES (213.40, 0), (0.05, 0), (918.77, 0), (-77.10, 0)) t(a, b) LOOP
    v_a0 := pg_temp.bal_ok(v_a); v_b0 := pg_temp.bal_ok(v_b);
    v_res := finance.fn_book_transfer(jsonb_build_object(
      'from_account_id', CASE WHEN v_x > 0 THEN v_a ELSE v_b END, 'to_account_id', CASE WHEN v_x > 0 THEN v_b ELSE v_a END,
      'from_amount', abs(v_x)));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL B2 %: %', v_x, v_res; END IF;
    IF pg_temp.bal_ok(v_a) - v_a0 <> -v_x OR pg_temp.bal_ok(v_b) - v_b0 <> v_x THEN
      RAISE EXCEPTION 'FAIL B2 Umbuchung %: % -> %, % -> %', v_x, v_a0, finance.fn_get_balance(v_a), v_b0, finance.fn_get_balance(v_b); END IF;
    IF (v_res->>(CASE WHEN v_x > 0 THEN 'from_balance' ELSE 'to_balance' END))::numeric <> finance.fn_get_balance(v_a) THEN
      RAISE EXCEPTION 'FAIL B2 Rueckgabe-Saldo %: %', v_x, v_res; END IF;
  END LOOP;
  -- B2: Fremdwaehrung
  v_a0 := pg_temp.bal_ok(v_a); v_b0 := pg_temp.bal_ok(v_usd);
  v_res := finance.fn_book_transfer(jsonb_build_object('from_account_id', v_a, 'to_account_id', v_usd, 'from_amount', 150, 'to_amount', 171.25));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL B2 FX: %', v_res; END IF;
  IF pg_temp.bal_ok(v_a) - v_a0 <> -150 OR pg_temp.bal_ok(v_usd) - v_b0 <> 171.25 THEN
    RAISE EXCEPTION 'FAIL B2 FX Salden: %, %', finance.fn_get_balance(v_a), finance.fn_get_balance(v_usd); END IF;

  -- B3: Bestand mit Einstand anlegen, dann Ertraege ohne Geld
  v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_wallet, 'settlement_id', v_a, 'symbol', 'TSTK',
    'name', 'Testmuenze', 'shares', 4, 'price_per_share', 52.5, 'quote_currency', 'EUR'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL B3 setup: %', v_res; END IF;
  v_h := (v_res->>'holding_id')::int;
  FOREACH v_x IN ARRAY ARRAY[0.00000001, 0.125, 1.5]::numeric[] LOOP
    v_a0 := pg_temp.bal_ok(v_a);
    SELECT shares, book_value INTO v_sh, v_book FROM finance.depot_holdings_overview WHERE holding_id = v_h;
    v_res := finance.fn_book_reward(v_wallet, v_a, NULL, 'TSTK', 'Testmuenze', v_x, current_date);
    SELECT shares, book_value INTO v_sh2, v_book2 FROM finance.depot_holdings_overview WHERE holding_id = v_h;
    IF pg_temp.bal_ok(v_a) <> v_a0 THEN RAISE EXCEPTION 'FAIL B3 Saldo bewegt bei %', v_x; END IF;
    IF v_sh2 - v_sh <> v_x OR (v_res->>'shares')::numeric <> v_sh2 OR (v_res->>'holding_id')::int <> v_h THEN
      RAISE EXCEPTION 'FAIL B3 Stueck %: % -> %, Rueckgabe %', v_x, v_sh, v_sh2, v_res; END IF;
    IF abs(v_book2 - v_book) > 0.01 THEN RAISE EXCEPTION 'FAIL B3 Buchwert %: % -> %', v_x, v_book, v_book2; END IF;
  END LOOP;

  RAISE NOTICE 'PASS prop booking vs balance [Dividende, Umbuchung, Ertrag]';
END $$;

ROLLBACK;
