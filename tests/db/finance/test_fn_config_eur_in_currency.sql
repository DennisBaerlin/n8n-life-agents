-- tests/db/finance/test_fn_config_eur_in_currency.sql
-- finance.fn_config_eur_in_currency(key, currency, as_of) — EUR-Betrag aus core.config (Kategorie finance) in eine
--   Kontowaehrung: fehlender Wert -> config_missing (P0002), kaputter Wert -> laut (Cast), 0 bleibt 0, EUR unveraendert,
--   sonst Wert / Kurs (ungerundeter Kurs, Ergebnis auf Cent), ohne Kurs NULL. Die alte Fassung mit Standard-Argument gibt es
--   nicht mehr. Werte erfunden.
BEGIN;
DO $$
DECLARE
  t DATE := CURRENT_DATE;
  v NUMERIC;
BEGIN
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2), ('CHF', 2), ('CLP', 0) ON CONFLICT (code) DO NOTHING;
  DELETE FROM finance.fx_rates WHERE quote_currency IN ('USD', 'CHF', 'CLP');
  INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of) VALUES
    ('EUR', 'USD', 1.25, t - 10), ('EUR', 'USD', 2, t - 1), ('EUR', 'CLP', 1450, t - 1);
  DELETE FROM core.config WHERE category = 'finance' AND key = '__t_cfg_eur__';

  IF to_regprocedure('finance.fn_config_eur_in_currency(text, numeric, character, date)') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [0] alte Fassung mit Standard-Argument steht noch'; END IF;

  BEGIN
    v := finance.fn_config_eur_in_currency('__t_cfg_eur__', 'EUR', t);
    RAISE EXCEPTION 'FAIL [1] fehlender Wert -> kein Fehler, got %', v;
  EXCEPTION WHEN SQLSTATE 'P0002' THEN NULL;
  END;

  INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'finance', '__t_cfg_eur__', '400');
  v := finance.fn_config_eur_in_currency('__t_cfg_eur__', 'EUR', t);
  IF v IS DISTINCT FROM 400 THEN RAISE EXCEPTION 'FAIL [2] EUR unveraendert 400, got %', v; END IF;
  v := finance.fn_config_eur_in_currency('__t_cfg_eur__', 'USD', t - 5);
  IF v IS DISTINCT FROM 500.00 THEN RAISE EXCEPTION 'FAIL [3] USD zum Stichtag (1.25) -> 500, got %', v; END IF;
  v := finance.fn_config_eur_in_currency('__t_cfg_eur__', 'USD', t);
  IF v IS DISTINCT FROM 800.00 THEN RAISE EXCEPTION 'FAIL [4] USD juengster Kurs (2) -> 800, got %', v; END IF;
  v := finance.fn_config_eur_in_currency('__t_cfg_eur__', 'CLP', t);
  IF v IS DISTINCT FROM 580000.00 THEN RAISE EXCEPTION 'FAIL [5] CLP ungerundeter Kurs -> 580000, got %', v; END IF;
  v := finance.fn_config_eur_in_currency('__t_cfg_eur__', 'CHF', t);
  IF v IS NOT NULL THEN RAISE EXCEPTION 'FAIL [6] ohne Kurs NULL (nie der rohe EUR-Wert), got %', v; END IF;

  UPDATE core.config SET value = '250€' WHERE category = 'finance' AND key = '__t_cfg_eur__';
  BEGIN
    v := finance.fn_config_eur_in_currency('__t_cfg_eur__', 'EUR', t);
    RAISE EXCEPTION 'FAIL [7] kaputter Wert -> kein Fehler, got %', v;
  EXCEPTION WHEN invalid_text_representation THEN NULL;
  END;
  UPDATE core.config SET value = '0' WHERE category = 'finance' AND key = '__t_cfg_eur__';
  v := finance.fn_config_eur_in_currency('__t_cfg_eur__', 'EUR', t);
  IF v IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL [8] 0 ist ein gueltiger Wert (Puffer 0), got %', v; END IF;
  RAISE NOTICE 'PASS fn_config_eur_in_currency: fehlend laut, EUR, Kurs zum Stichtag, ohne Kurs NULL, kaputter Wert laut';
END $$;
ROLLBACK;
