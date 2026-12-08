-- tests/db/finance/test_prop_depot_holding_vs_overview.sql
-- Eigenschafts-Test: fn_set_holding und fn_delete_holding gegen die Depot-Sicht.
--   M1 fn_set_holding aendert nur die genannten Angaben; Stueck, Einstand, Buchwert und der Verrechnungskonto-Saldo
--      bleiben; die Sicht zeigt die neuen Werte, die anderen Positionen bleiben gleich
--   M2 ein neues Symbol bekommt den Kurs dieses Symbols (Marktwert aus der Sicht), zurueckgesetzt den alten
--   M3 fn_delete_holding: eine Position mit Buchungen bleibt unveraendert; eine leere verschwindet, alles andere bleibt
-- Werte erfunden.
BEGIN;

CREATE FUNCTION pg_temp.sig(p_depot int, p_skip int) RETURNS text LANGUAGE sql AS $f$
  SELECT coalesce(string_agg(concat_ws('/', holding_id, symbol, isin, name, shares, average_purchase_price, book_value, market_value, asset_class), ';'
                             ORDER BY holding_id), '-')
  FROM finance.depot_holdings_overview WHERE account_id = p_depot AND holding_id <> p_skip;
$f$;

DO $$
DECLARE
  v_giro INT; v_depot INT; v_res JSONB; v_h INT; v_h2 INT; v_empty INT; v_others TEXT; v_bal NUMERIC;
  v_row finance.depot_holdings_overview%ROWTYPE; v_new finance.depot_holdings_overview%ROWTYPE; v_sig TEXT; r RECORD;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__prop_hm_giro__","account_type":"cash","opening_balance":8000}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name','__prop_hm_depot__','account_type','stocks_depot','settlement_id',v_giro))->>'account_id')::int;
  v_h := (finance.fn_book_stock_buy(jsonb_build_object('depot_id',v_depot,'settlement_id',v_giro,'isin','DE00PROPMETA','symbol','PMA',
    'name','Meta AG','shares',7,'price_per_share',31.40,'quote_currency','EUR'))->>'holding_id')::int;
  v_h2 := (finance.fn_book_stock_buy(jsonb_build_object('depot_id',v_depot,'settlement_id',v_giro,'isin','DE00PROPOTHR','symbol','POT',
    'name','Andere AG','shares',2,'price_per_share',55,'quote_currency','EUR'))->>'holding_id')::int;
  INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES
    ('PMA', 33, 'EUR', current_date), ('PMB', 48.5, 'EUR', current_date), ('POT', 57, 'EUR', current_date);

  -- M1/M2
  v_others := pg_temp.sig(v_depot, v_h);
  v_bal := finance.fn_get_balance(v_giro);
  SELECT * INTO v_row FROM finance.depot_holdings_overview WHERE holding_id = v_h;
  FOR r IN SELECT * FROM (VALUES ('{"name":"Meta Neu AG"}'::jsonb), ('{"asset_class":"sp500"}'), ('{"symbol":"PMB"}'),
                                 ('{"isin":"DE00PROPMET2","name":"Meta Neu2 AG"}'), ('{"symbol":"PMA"}')) t(chg) LOOP
    v_res := finance.fn_set_holding(jsonb_build_object('holding_id', v_h) || r.chg);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL M1 %: %', r.chg, v_res; END IF;
    SELECT * INTO v_new FROM finance.depot_holdings_overview WHERE holding_id = v_h;
    v_row.name := coalesce(r.chg->>'name', v_row.name);
    v_row.asset_class := coalesce(r.chg->>'asset_class', v_row.asset_class);
    v_row.symbol := coalesce(r.chg->>'symbol', v_row.symbol);
    v_row.isin := coalesce(r.chg->>'isin', v_row.isin);
    IF (v_new.name, v_new.asset_class, v_new.symbol, v_new.isin, v_new.shares, v_new.average_purchase_price, v_new.book_value)
       IS DISTINCT FROM (v_row.name, v_row.asset_class, v_row.symbol, v_row.isin, v_row.shares, v_row.average_purchase_price, v_row.book_value) THEN
      RAISE EXCEPTION 'FAIL M1 %: % statt %', r.chg, v_new, v_row; END IF;
    IF v_new.market_value <> round(v_row.shares * (CASE v_row.symbol WHEN 'PMA' THEN 33 ELSE 48.5 END), 2) THEN
      RAISE EXCEPTION 'FAIL M2 %: Marktwert %', r.chg, v_new.market_value; END IF;
    IF pg_temp.sig(v_depot, v_h) IS DISTINCT FROM v_others OR finance.fn_get_balance(v_giro) <> v_bal THEN
      RAISE EXCEPTION 'FAIL M1 % Nebenwirkung', r.chg; END IF;
  END LOOP;

  -- M3: mit Buchungen nicht loeschbar
  v_sig := pg_temp.sig(v_depot, 0);
  v_res := finance.fn_delete_holding(jsonb_build_object('holding_id', v_h));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR pg_temp.sig(v_depot, 0) IS DISTINCT FROM v_sig THEN
    RAISE EXCEPTION 'FAIL M3 gebuchte Position: %', v_res; END IF;
  -- leere Position (Fehlanlage)
  v_empty := finance.fn_depot_holding_id(v_depot, 'DE00PROPEMPT', 'PEM', '{"name":"Leer AG"}'::jsonb);
  IF pg_temp.sig(v_depot, 0) IS DISTINCT FROM v_sig THEN RAISE EXCEPTION 'FAIL M3 leere Position ist sichtbar'; END IF;
  v_res := finance.fn_delete_holding(jsonb_build_object('holding_id', v_empty));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR EXISTS (SELECT 1 FROM finance.depot_holdings WHERE id = v_empty)
     OR pg_temp.sig(v_depot, 0) IS DISTINCT FROM v_sig OR finance.fn_get_balance(v_giro) <> v_bal THEN
    RAISE EXCEPTION 'FAIL M3 Loeschen: %', v_res; END IF;

  RAISE NOTICE 'PASS prop depot holding vs overview [Aendern und Loeschen]';
END $$;

ROLLBACK;
