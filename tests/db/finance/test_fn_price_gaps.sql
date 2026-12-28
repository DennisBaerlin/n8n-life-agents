-- tests/db/finance/test_fn_price_gaps.sql
-- Kurs-Luecken: finance.fn_price_gaps (Lueckenliste, Feed-Ausfall). Gemeldet wird in test_fn_price_gap_morning. Prueft:
--   (1) Lueckenliste enthaelt missing + stale, nicht ok; Referenzkurs = letzter Kurs, sonst Einstand;
--   (5) Feed-Ausfall: >= 2 Positionen mit Kurs-Historie, keine ok -> feed_down; ein frischer Kurs -> false; alte Hand-Kurse zaehlen nicht;
--   (6) finance_rw darf ausfuehren (Rollen-Perspektive).
BEGIN;
DO $$
DECLARE
  v_days int := COALESCE(NULLIF(core.fn_config_get('core','advisor','price_stale_days'), '')::int, 7);
  v_cash int; v_depot int; v_a int; v_b int; v_c int;
  r jsonb; g jsonb;
BEGIN
  -- Isolation fuer den Feed-Ausfall-Fall: alle bestehenden Kurse weg (Rollback am Ende)
  DELETE FROM finance.market_prices;

  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__pg_cash__','cash','EUR','active') RETURNING id INTO v_cash;
  INSERT INTO finance.accounts (name, account_type, currency, status, settlement_account_id)
  VALUES ('__pg_depot__','stocks_depot','EUR','active', v_cash) RETURNING id INTO v_depot;
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency)
  VALUES (v_depot,'IE00TESTPG01','PGA','Fonds A', 2, 50, 'EUR') RETURNING id INTO v_a;   -- bekommt frischen Kurs
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency)
  VALUES (v_depot,'IE00TESTPG02','PGB','Fonds B', 3, 40, 'EUR') RETURNING id INTO v_b;   -- stale
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, shares, average_purchase_price, currency)
  VALUES (v_depot,'IE00TESTPG03','PGC','Fonds C', 4, 30, 'EUR') RETURNING id INTO v_c;   -- missing
  INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES
    ('PGA', 52, 'EUR', current_date),
    ('PGB', 44, 'EUR', current_date - v_days - 2);

  -- (1) Lueckenliste (+ FX-Karte fuer den Plausi-Vergleich in EUR, fn_fx_rate_map: juengster Kurs gewinnt)
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2) ON CONFLICT (code) DO NOTHING;
  INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of, source) VALUES
    ('EUR','USD', 1.05, current_date - 3, 'test'), ('EUR','USD', 1.10, current_date, 'test')
  ON CONFLICT (base_currency, quote_currency, as_of) DO UPDATE SET rate = EXCLUDED.rate;
  r := finance.fn_price_gaps();
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'gaps') e WHERE e->>'account_label' IS DISTINCT FROM finance.fn_account_label(NULL, 'stocks_depot', '__pg_depot__')) THEN
    RAISE EXCEPTION 'FAIL [1 account_label]: %', r->'gaps'; END IF;
  IF (r->'fx'->>'EUR')::numeric <> 1 OR (r->'fx'->>'USD')::numeric <> 1.10 THEN
    RAISE EXCEPTION 'FAIL [1 fx]: erwartet EUR 1 / USD 1.10, got %', r->'fx'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(r->'gaps') e WHERE (e->>'holding_id')::int = v_a) THEN
    RAISE EXCEPTION 'FAIL [1]: ok-Position in der Lueckenliste: %', r->'gaps'; END IF;
  SELECT e INTO g FROM jsonb_array_elements(r->'gaps') e WHERE (e->>'holding_id')::int = v_b;
  IF g IS NULL OR g->>'status' <> 'stale' OR (g->>'price')::numeric <> 44 OR g->>'price_currency' <> 'EUR'
     OR (g->>'avg_price')::numeric <> 40 OR g->>'currency' <> 'EUR'
     OR g->>'isin' <> 'IE00TESTPG02' OR g->>'name' <> 'Fonds B' OR g->>'feed_symbol' <> 'PGB' THEN
    RAISE EXCEPTION 'FAIL [1 stale]: got %', g; END IF;
  SELECT e INTO g FROM jsonb_array_elements(r->'gaps') e WHERE (e->>'holding_id')::int = v_c;
  IF g IS NULL OR g->>'status' <> 'missing' OR g->>'price' IS NOT NULL OR (g->>'avg_price')::numeric <> 30 THEN
    RAISE EXCEPTION 'FAIL [1 missing, nur Einstand als Referenz]: got %', g; END IF;
  IF (r->>'feed_down')::boolean THEN
    RAISE EXCEPTION 'FAIL [1 feed_down]: eine ok-Position vorhanden, feed_down muss false sein'; END IF;
  RAISE NOTICE 'PASS fn_price_gaps [missing+stale, Referenzen letzter Kurs + Einstand, kein feed_down]';

  -- (5) Feed-Ausfall: alle Positionen mit Historie stale, keine ok
  DELETE FROM finance.market_prices;
  -- Grenze: genau 2 Positionen mit (veralteter) Historie reichen schon
  INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES
    ('PGA', 50, 'EUR', current_date - v_days - 3),
    ('PGB', 44, 'EUR', current_date - v_days - 3);
  IF NOT (finance.fn_price_gaps()->>'feed_down')::boolean THEN
    RAISE EXCEPTION 'FAIL [5 feed_down bei genau 2 veralteten Kursen]'; END IF;
  DELETE FROM finance.market_prices;
  INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES
    ('PGA', 50, 'EUR', current_date - v_days - 3),
    ('PGB', 44, 'EUR', current_date - v_days - 3),
    ('PGC', 30, 'EUR', current_date - v_days - 3);
  r := finance.fn_price_gaps();
  IF NOT (r->>'feed_down')::boolean OR (r->>'stale_since')::date <> current_date - v_days - 3 THEN
    RAISE EXCEPTION 'FAIL [5 feed_down]: erwartet true + stale_since, got %/%', r->>'feed_down', r->>'stale_since'; END IF;
  INSERT INTO finance.market_prices (symbol, price, currency, as_of) VALUES ('PGA', 51, 'EUR', current_date);
  r := finance.fn_price_gaps();
  IF (r->>'feed_down')::boolean THEN RAISE EXCEPTION 'FAIL [5 feed zurueck]: %', r; END IF;
  RAISE NOTICE 'PASS fn_price_gaps [Feed-Ausfall erkannt, nach dem ersten frischen Kurs vorbei]';

  -- (5b) alte Hand-Kurse: kein Feed-Ausfall (kein Abruf fiel aus), je Luecke manual=true; Feed-Kurs manual=false
  DELETE FROM finance.market_prices;
  INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES
    ('PGA', 50, 'EUR', current_date - core.fn_config_require('finance', 'finance', 'manual_rate_stale_days')::int - 1, finance.fn_manual_rate_source()),
    ('PGB', 44, 'EUR', current_date - core.fn_config_require('finance', 'finance', 'manual_rate_stale_days')::int - 1, finance.fn_manual_rate_source()),
    ('PGC', 30, 'EUR', current_date - v_days - 3, 'yahoo');
  r := finance.fn_price_gaps();
  IF (r->>'feed_down')::boolean
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(r->'gaps') x WHERE x->>'symbol' = 'PGA' AND x->>'status' = 'stale' AND (x->>'manual')::boolean
                   AND (x->>'age_days')::int = core.fn_config_require('finance', 'finance', 'manual_rate_stale_days')::int + 1)
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(r->'gaps') x WHERE x->>'symbol' = 'PGC' AND NOT (x->>'manual')::boolean) THEN
    RAISE EXCEPTION 'FAIL [5b Hand-Kurs]: %', r; END IF;
  RAISE NOTICE 'PASS fn_price_gaps [alter Hand-Kurs: kein Feed-Ausfall, manual=true]';

  -- (6) Rollen-Perspektive finance_rw (Kurs-Suche)
  SET LOCAL ROLE finance_rw;
  r := finance.fn_price_gaps();
  RESET ROLE;
  RAISE NOTICE 'PASS finance_rw [fn_price_gaps ausfuehrbar]';
END $$;

ROLLBACK;
