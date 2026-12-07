-- tests/db/finance/test_prop_booking_takeover_vs_holding.sql
-- Eigenschafts-Test: fn_book_takeover_pair gegen Verrechnungskonto und Depot-Sicht.
--   T1 mit Gegenbuchung bleibt der Saldo unveraendert, ohne sie sinkt er um Stueck x Kurs + Gebuehr
--   T2 Stueck in depot_holdings_overview = Summe der Tranchen; Buchwert = Summe der Tranchen-Einstaende (Rundung 1 Cent)
--   T3 Uebernahme in einem Schritt = Uebernahme in Tranchen (gleicher Bestand, gleicher Buchwert)
-- Werte erfunden.
BEGIN;

DO $$
DECLARE
  v_giro INT; v_depot INT; v_h INT; v_h2 INT; v_res JSONB; r RECORD; v_b0 NUMERIC; v_cost NUMERIC := 0; v_shares NUMERIC := 0;
  v_g UUID := gen_random_uuid(); v_sh NUMERIC; v_bv NUMERIC; v_one NUMERIC;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__prop_to_giro__","account_type":"cash","opening_balance":20000}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name','__prop_to_depot__','account_type','stocks_depot','settlement_id',v_giro))->>'account_id')::int;
  v_h := finance.fn_depot_holding_id(v_depot, 'DE00PROPTAKE', 'PTK', '{"name":"Tranchen AG"}'::jsonb);
  v_h2 := finance.fn_depot_holding_id(v_depot, 'DE00PROPONCE', 'PON', '{"name":"Block AG"}'::jsonb);

  FOR r IN SELECT * FROM (VALUES (1, 3.0, 41.37, 0.99, true), (2, 0.5, 38.00, 0.00, true), (3, 2.25, 44.18, 1.50, false),
                                 (4, 1.00000001, 39.99, 0.00, true), (5, 4.0, 40.25, 0.00, false)) x(n, sh, px, fee, counter) ORDER BY n LOOP
    v_b0 := finance.fn_get_balance(v_giro);
    v_res := finance.fn_book_takeover_pair(v_h, v_giro, r.sh, r.px, r.fee, current_date - 30 + r.n, v_g, 'PTK', r.counter);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL T Tranche %: %', r.n, v_res; END IF;
    v_shares := v_shares + r.sh; v_cost := v_cost + r.sh * r.px + r.fee;
    IF finance.fn_get_balance(v_giro) - v_b0 <> (CASE WHEN r.counter THEN 0 ELSE
         (SELECT amount FROM finance.transactions WHERE id = (v_res->>'buy_tx_id')::int) END) THEN
      RAISE EXCEPTION 'FAIL T1 Tranche %: Saldo-Delta %', r.n, finance.fn_get_balance(v_giro) - v_b0; END IF;
    IF NOT r.counter AND abs((finance.fn_get_balance(v_giro) - v_b0) + (r.sh * r.px + r.fee)) > 0.005 THEN
      RAISE EXCEPTION 'FAIL T1 Tranche % Abfluss %', r.n, finance.fn_get_balance(v_giro) - v_b0; END IF;
    SELECT shares, book_value INTO v_sh, v_bv FROM finance.depot_holdings_overview WHERE holding_id = v_h;
    IF v_sh <> v_shares OR abs(v_bv - v_cost) > 0.01 THEN
      RAISE EXCEPTION 'FAIL T2 Tranche %: Stueck % (soll %), Buchwert % (soll %)', r.n, v_sh, v_shares, v_bv, v_cost; END IF;
  END LOOP;

  -- T3: dieselbe Menge zum Durchschnitts-Einstand in einem Schritt
  v_res := finance.fn_book_takeover_pair(v_h2, v_giro, v_shares, round(v_cost / v_shares, 8), 0, current_date, gen_random_uuid(), 'PON');
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL T3: %', v_res; END IF;
  SELECT book_value INTO v_one FROM finance.depot_holdings_overview WHERE holding_id = v_h2;
  IF abs(v_one - v_bv) > 0.01 THEN RAISE EXCEPTION 'FAIL T3: Block % Tranchen %', v_one, v_bv; END IF;

  RAISE NOTICE 'PASS prop booking takeover vs holding [5 Tranchen]';
END $$;

ROLLBACK;
