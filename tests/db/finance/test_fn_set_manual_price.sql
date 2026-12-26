-- tests/db/finance/test_fn_set_manual_price.sql
-- fn_set_manual_price: Kurs je Position von Hand (market_prices unter dem Holding-Symbol, Kurswaehrung der Position bzw.
-- des letzten Kurses, Quelle fn_manual_rate_source()); Ablehnungen ohne Write; Plausi; Alter-Regel ueber fn_price_status
-- (2 Argumente) in fn_holding_price_status und depot_holdings_overview.
BEGIN;

DO $$
DECLARE
  v_r JSONB; v_cash INT; v_depot INT; v_h INT; v_row RECORD;
  v_far NUMERIC := core.fn_config_require('finance', 'finance', 'manual_rate_far_pct')::numeric;
  v_mdays INT := core.fn_config_require('finance', 'finance', 'manual_rate_stale_days')::int;
  v_pdays INT := core.fn_config_require('core', 'advisor', 'price_stale_days')::int;
BEGIN
  v_cash := (finance.fn_create_account('{"name":"__mpr_verr__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name', '__mpr_depot__', 'account_type', 'stocks_depot', 'settlement_id', v_cash))->>'account_id')::int;
  PERFORM finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_cash,
    'isin', 'DE000MPR0001', 'symbol', 'MPRFOND', 'shares', 10, 'price_per_share', 12, 'existing_position', true));
  SELECT id INTO v_h FROM finance.depot_holdings WHERE symbol = 'MPRFOND';
  DELETE FROM finance.market_prices WHERE symbol = 'MPRFOND';

  -- 1 Kurs ohne bisherigen Kurs: Waehrung der Position, heute, Quelle user, Status danach ok
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', '12,40'));
  SELECT * INTO v_row FROM finance.market_prices WHERE symbol = 'MPRFOND';
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_row.price IS DISTINCT FROM 12.40 OR v_row.currency IS DISTINCT FROM 'EUR'
     OR v_row.as_of IS DISTINCT FROM current_date OR v_row.source IS DISTINCT FROM 'user'
     OR (v_r->>'price')::numeric IS DISTINCT FROM 12.40 OR v_r->>'currency' IS DISTINCT FROM 'EUR' OR v_r->>'price_status' IS DISTINCT FROM 'ok'
     OR (v_r->>'holding_id')::int IS DISTINCT FROM v_h OR v_r ? 'far_pct' THEN
    RAISE EXCEPTION 'FAIL [1 erster Hand-Kurs]: r=% row=%', v_r, to_jsonb(v_row); END IF;

  -- 2 Plausi gegen den letzten Kurs (zu frueherem Datum; die Waehrung des letzten Kurses gilt)
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2) ON CONFLICT (code) DO NOTHING;
  UPDATE finance.market_prices SET as_of = current_date - 3, currency = 'USD' WHERE symbol = 'MPRFOND';
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', round(12.40 * (1 + (v_far + 5) / 100), 2)));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_r->>'currency' IS DISTINCT FROM 'USD' OR v_r->>'far_direction' IS DISTINCT FROM 'up'
     OR (v_r->>'previous_price')::numeric IS DISTINCT FROM 12.40 OR (v_r->>'previous_as_of')::date IS DISTINCT FROM current_date - 3
     OR v_r->'card_lines'->0->>'value' IS DISTINCT FROM 'finance.note.manual_rate_far_up' THEN
    RAISE EXCEPTION 'FAIL [2 Plausi]: %', v_r; END IF;

  -- 3 Ablehnungen ohne Write
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', '-1', 'price_date', (current_date - 9)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR EXISTS (SELECT 1 FROM finance.market_prices WHERE symbol = 'MPRFOND' AND as_of = current_date - 9) THEN
    RAISE EXCEPTION 'FAIL [3 negativ]: %', v_r; END IF;
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', 5, 'price_date', (current_date + 2)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [3 Zukunft]: %', v_r; END IF;
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'missing_required' THEN RAISE EXCEPTION 'FAIL [3 ohne Kurs]: %', v_r; END IF;
  -- "50.000" heisst 50 oder 50000 -> nachfragen, nichts schreiben; als Zahl oder mit anderer Stellenzahl eindeutig
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', '50.000', 'price_date', (current_date - 9)::text));
  IF v_r->>'code' IS DISTINCT FROM 'price_ambiguous' OR EXISTS (SELECT 1 FROM finance.market_prices WHERE symbol = 'MPRFOND' AND as_of = current_date - 9) THEN
    RAISE EXCEPTION 'FAIL [3 Kurs mehrdeutig]: %', v_r; END IF;
  -- "1.234": der genannte Weg fuer 1,234 wird danach angenommen und gespeichert; ein Zusatz ist unlesbar, der Grund bleibt
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', '1.234', 'price_date', (current_date - 9)::text));
  IF v_r->>'code' IS DISTINCT FROM 'price_ambiguous' OR v_r->>'reason' NOT LIKE '%1234 or 1.2340%' THEN RAISE EXCEPTION 'FAIL [3 Weg fuer 1,234]: %', v_r; END IF;
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', '1.2340', 'price_date', (current_date - 9)::text));
  IF (v_r->>'price')::numeric IS DISTINCT FROM 1.234 THEN RAISE EXCEPTION 'FAIL [3 1.2340 angenommen]: %', v_r; END IF;
  DELETE FROM finance.market_prices WHERE symbol = 'MPRFOND' AND as_of = current_date - 9;
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', 'etwa 1.500'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' IS NULL THEN RAISE EXCEPTION 'FAIL [3 Kurs mit Zusatz ohne Grund]: %', v_r; END IF;
  IF finance.fn_price_text_ambiguous('{"a":50.000}'::jsonb, 'a') OR finance.fn_price_text_ambiguous('{"a":"0.125"}'::jsonb, 'a')
     OR finance.fn_price_text_ambiguous('{"a":"50000.00"}'::jsonb, 'a') OR finance.fn_price_text_ambiguous('{"a":"12,400"}'::jsonb, 'a') THEN
    RAISE EXCEPTION 'FAIL [3 eindeutiger Kurs als mehrdeutig]'; END IF;

  -- 4 Alter-Regel: Hand-Kurs nach price_stale_days noch ok, nach manual_rate_stale_days stale; Feed-Kurs wie bisher
  DELETE FROM finance.market_prices WHERE symbol = 'MPRFOND';
  INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('MPRFOND', 12, 'EUR', current_date - v_pdays - 1, 'user');
  IF finance.fn_price_status(current_date - v_pdays - 1, 'user') IS DISTINCT FROM 'ok'
     OR (SELECT status FROM finance.fn_holding_price_status(ARRAY[v_h])) IS DISTINCT FROM 'ok'
     OR (SELECT price_source FROM finance.fn_holding_price_status(ARRAY[v_h])) IS DISTINCT FROM 'user'
     OR (SELECT price_status FROM finance.depot_holdings_overview WHERE id = v_h) IS DISTINCT FROM 'ok' THEN
    RAISE EXCEPTION 'FAIL [4 Hand-Kurs nach price_stale_days ok]'; END IF;
  UPDATE finance.market_prices SET as_of = current_date - v_mdays - 1 WHERE symbol = 'MPRFOND';
  IF (SELECT status FROM finance.fn_holding_price_status(ARRAY[v_h])) IS DISTINCT FROM 'stale'
     OR (SELECT price_status FROM finance.depot_holdings_overview WHERE id = v_h) IS DISTINCT FROM 'stale' THEN
    RAISE EXCEPTION 'FAIL [4 Hand-Kurs nach manual_rate_stale_days stale]'; END IF;
  IF finance.fn_price_status(current_date - v_pdays - 1, 'yahoo') IS DISTINCT FROM 'stale'
     OR finance.fn_price_status(current_date - v_pdays - 1) IS DISTINCT FROM 'stale' OR finance.fn_price_status(NULL, 'user') IS DISTINCT FROM 'missing' THEN
    RAISE EXCEPTION 'FAIL [4 Feed-Regel unveraendert]'; END IF;
  RAISE NOTICE 'PASS fn_set_manual_price [Kurs, Plausi, Ablehnungen, Alter-Regel]';
END $$;

-- 5 Weg ueber fn_set_holding: Kurs + Wechselkurs der Kurswaehrung, Ablehnung ohne Write (auch Metadaten)
DO $$
DECLARE v_r JSONB; v_cash INT; v_depot INT; v_h INT;
BEGIN
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2) ON CONFLICT (code) DO NOTHING;
  DELETE FROM finance.fx_rates WHERE quote_currency = 'USD';
  v_cash := (finance.fn_create_account('{"name":"__mps_verr__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name', '__mps_depot__', 'account_type', 'stocks_depot', 'settlement_id', v_cash))->>'account_id')::int;
  PERFORM finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_cash,
    'isin', 'US000MPS0001', 'symbol', 'MPSUS', 'shares', 3, 'price_per_share', 20, 'existing_position', true));
  SELECT id INTO v_h FROM finance.depot_holdings WHERE symbol = 'MPSUS';
  DELETE FROM finance.market_prices WHERE symbol = 'MPSUS';

  v_r := finance.fn_set_holding(jsonb_build_object('holding_id', v_h, 'quote_currency', 'usd', 'price', '21,5',
           'fx_rate', '0,9', 'fx_rate_unit', 'eur_per_unit', 'price_date', 'yesterday'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->'price_manual'->>'price')::numeric IS DISTINCT FROM 21.5
     OR v_r->'price_manual'->>'currency' IS DISTINCT FROM 'USD' OR (v_r->'price_manual'->>'as_of')::date IS DISTINCT FROM current_date - 1
     OR v_r->'fx_manual'->>'currency' IS DISTINCT FROM 'USD' OR (v_r->'fx_manual'->>'rate')::numeric IS DISTINCT FROM round(1 / 0.9, 10)
     OR jsonb_typeof(v_r->'card_lines') IS DISTINCT FROM 'array' OR v_r->'price_manual' ? 'ok' THEN
    RAISE EXCEPTION 'FAIL [5 set_holding]: %', v_r; END IF;

  -- Ablehnungen der fn selbst ohne Write: Spaltengrenze numeric(20,8), mehr als 8 Nachkommastellen, unlesbarer Text,
  -- unlesbares Datum; check_only schreibt nichts
  DELETE FROM finance.market_prices WHERE symbol = 'MPSUS' AND as_of = current_date;
  FOR v_r IN SELECT finance.fn_set_manual_price(x) FROM unnest(ARRAY[
      jsonb_build_object('holding_id', v_h, 'price', 1e12),
      jsonb_build_object('holding_id', v_h, 'price', '1,123456789'),
      jsonb_build_object('holding_id', v_h, 'price', 'viel'),
      jsonb_build_object('holding_id', v_h, 'price', 5, 'price_date', 'irgendwann')]) x LOOP
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [6 Ablehnung]: %', v_r; END IF;
  END LOOP;
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', 5, 'check_only', 'true'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_r ? 'price'
     OR EXISTS (SELECT 1 FROM finance.market_prices WHERE symbol = 'MPSUS' AND as_of = current_date) THEN
    RAISE EXCEPTION 'FAIL [6 check_only ohne Write]: %', v_r; END IF;
  v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', 5));
  IF v_r->>'symbol' IS DISTINCT FROM 'MPSUS' OR (v_r->>'as_of')::date IS DISTINCT FROM current_date THEN
    RAISE EXCEPTION 'FAIL [6 Rueckgabe symbol/as_of]: %', v_r; END IF;
  DELETE FROM finance.market_prices WHERE symbol = 'MPSUS' AND as_of = current_date;

  v_r := finance.fn_set_holding(jsonb_build_object('holding_id', v_h, 'name', '__mps_neu__', 'price', '0'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR (SELECT name FROM finance.depot_holdings WHERE id = v_h) = '__mps_neu__' THEN
    RAISE EXCEPTION 'FAIL [5 Kurs-Ablehnung ohne Write]: %', v_r; END IF;
  v_r := finance.fn_set_holding(jsonb_build_object('holding_id', v_h, 'name', '__mps_neu__', 'price', 22, 'fx_rate', '1,1'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'missing_required'
     OR (SELECT name FROM finance.depot_holdings WHERE id = v_h) = '__mps_neu__'
     OR EXISTS (SELECT 1 FROM finance.market_prices WHERE symbol = 'MPSUS' AND as_of = current_date) THEN
    RAISE EXCEPTION 'FAIL [5 Wechselkurs-Ablehnung ohne Write]: %', v_r; END IF;
  v_r := finance.fn_set_holding(jsonb_build_object('holding_id', v_h, 'name', '__mps_neu2__'));
  IF v_r->'card_lines' IS DISTINCT FROM '[]'::jsonb OR v_r ? 'price_manual' OR v_r ? 'fx_manual' THEN
    RAISE EXCEPTION 'FAIL [5 ohne Kurs]: %', v_r; END IF;
  RAISE NOTICE 'PASS fn_set_holding [Kurs und Wechselkurs von Hand]';
END $$;

ROLLBACK;
