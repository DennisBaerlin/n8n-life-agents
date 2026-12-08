-- tests/db/finance/test_prop_depot_reservation_vs_share.sql
-- Eigenschafts-Test: fn_book_savings_reservation (absoluter Anteil) gegen alle Leser der Zuordnung.
--   V1 savings_goal_account_share = genannter Betrag, der Fortschritt = Summe der Anteile aller Konten
--   V2 Geld-Konto: Saldo unveraendert, fn_account_free_balance = Saldo - Anteile = Rueckgabe free_balance,
--      account_reserve_status.reserved = Anteile
--   V3 Depot: depot_reserve_status.reserved = Anteile, Fehlbetrag = Anteile - Marktwert (>= 0) = Rueckgabe shortfall
--   Betraege steigen, fallen und werden auf 0 gesetzt; zwei Ziele auf denselben Konten. Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.share(p_goal int, p_acct int) RETURNS numeric LANGUAGE sql AS $f$
  SELECT coalesce(sum(share_eur), 0) FROM finance.savings_goal_account_share WHERE goal_id = p_goal AND account_id = p_acct;
$f$;

DO $$
DECLARE
  v_cash INT; v_depot INT; v_res JSONB; v_g INT[] := '{}'; r RECORD; v_goal INT; v_acct INT; v_sum NUMERIC; v_cur NUMERIC;
  v_res_all NUMERIC; v_mv NUMERIC; v_n INT := 0; i INT;
BEGIN
  v_cash := (finance.fn_create_account('{"name":"__prop_rv_cash__","account_type":"cash","opening_balance":2400}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name','__prop_rv_depot__','account_type','stocks_depot','settlement_id',v_cash))->>'account_id')::int;
  INSERT INTO finance.depot_holdings (account_id, symbol, name, shares, average_purchase_price, currency)
    VALUES (v_depot, 'PRVX', 'Zuordnung AG', 8, 60, 'EUR');
  INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES ('PRVX', 75, 'EUR', current_date);   -- Marktwert 600
  FOR i IN 1..2 LOOP
    INSERT INTO finance.savings_goals (name, target_amount, target_date, status)
      VALUES ('__prop_rv_goal' || i || '__', 7000, current_date + 700, 'active') RETURNING id INTO v_goal;
    v_g := v_g || v_goal;
  END LOOP;

  FOR r IN SELECT * FROM (VALUES
      (1, 1, 'cash', 800.00),  (2, 2, 'cash', 450.25),  (3, 1, 'depot', 300.00), (4, 2, 'depot', 520.00),
      (5, 1, 'cash', 1200.00), (6, 1, 'cash', 99.99),   (7, 2, 'depot', 0.00),   (8, 1, 'depot', 910.00),
      (9, 2, 'cash', 0.00),    (10, 1, 'cash', 2400.00)
    ) x(n, goal, kind, amt) ORDER BY n LOOP
    v_goal := v_g[r.goal]; v_acct := CASE r.kind WHEN 'cash' THEN v_cash ELSE v_depot END;
    v_res := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id',v_goal,'account_id',v_acct,'amount',r.amt));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL V Schritt %: %', r.n, v_res; END IF;

    IF pg_temp.share(v_goal, v_acct) <> r.amt THEN RAISE EXCEPTION 'FAIL V1 Schritt %: Anteil % statt %', r.n, pg_temp.share(v_goal, v_acct), r.amt; END IF;
    SELECT current_amount INTO v_cur FROM finance.savings_goal_progress WHERE id = v_goal;
    v_sum := pg_temp.share(v_goal, v_cash) + pg_temp.share(v_goal, v_depot);
    IF v_cur <> v_sum OR (v_res->>'current_amount')::numeric <> round(v_cur, 2) THEN
      RAISE EXCEPTION 'FAIL V1 Schritt %: Fortschritt % Summe % Rueckgabe %', r.n, v_cur, v_sum, v_res->>'current_amount'; END IF;

    v_res_all := pg_temp.share(v_g[1], v_acct) + pg_temp.share(v_g[2], v_acct);
    IF r.kind = 'cash' THEN
      IF finance.fn_get_balance(v_cash) <> 2400 OR finance.fn_account_free_balance(v_cash) <> 2400 - v_res_all
         OR (v_res->>'free_balance')::numeric <> 2400 - v_res_all
         OR (SELECT reserved FROM finance.account_reserve_status WHERE account_id = v_cash) <> v_res_all THEN
        RAISE EXCEPTION 'FAIL V2 Schritt %: Anteile % frei % Rueckgabe %', r.n, v_res_all, finance.fn_account_free_balance(v_cash), v_res; END IF;
    ELSE
      SELECT market_value INTO v_mv FROM finance.depot_reserve_status WHERE account_id = v_depot;
      IF v_mv <> 600 OR (SELECT reserved FROM finance.depot_reserve_status WHERE account_id = v_depot) <> v_res_all
         OR (SELECT shortfall FROM finance.depot_reserve_status WHERE account_id = v_depot) <> GREATEST(v_res_all - 600, 0)
         OR (v_res->>'shortfall')::numeric <> GREATEST(v_res_all - 600, 0) THEN
        RAISE EXCEPTION 'FAIL V3 Schritt %: Anteile % Rueckgabe %', r.n, v_res_all, v_res; END IF;
    END IF;
    v_n := v_n + 1;
  END LOOP;

  RAISE NOTICE 'PASS prop depot reservation vs share [% Zuordnungen]', v_n;
END $$;

ROLLBACK;
