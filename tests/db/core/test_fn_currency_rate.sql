-- tests/db/core/test_fn_currency_rate.sql
-- core.fn_currency_rate(base, quote) — Wechselkurs ueber die Anbieter-Registry core.rate_providers (Vertrag §3.14).
--   Prueft: kein Anbieter -> NULL; Anbieter mit Kurs -> {rate, as_of}; gleiche Waehrung -> Kurs 1; ungueltiger Code -> NULL;
--   Anbieter ohne Kurs oder mit Fehler -> naechster Anbieter bzw. NULL; fn fehlt (to_regprocedure) oder Paket inaktiv ->
--   uebersprungen; Anbieter-Reihenfolge nach Paket; Tabellen-CHECK (rate_fn im Schema des eigenen Pakets).
--   Test-Anbieter im Schema zz_rate_a/zz_rate_b; alle Werte erfunden.
BEGIN;

CREATE SCHEMA zz_rate_a;
CREATE SCHEMA zz_rate_b;
-- a: kennt nur USD->EUR (41 am 2026-03-11), sonst kein Kurs
CREATE FUNCTION zz_rate_a.fn_rate(p_base text, p_quote text, p_as_of date)
RETURNS TABLE(rate numeric, as_of date) LANGUAGE sql STABLE AS $f$
  SELECT 41::numeric, DATE '2026-03-11' WHERE p_base = 'USD' AND p_quote = 'EUR' $f$;
-- b: kennt USD->EUR (73, wird von a uebertrumpft), USD->GBP (57 am 2026-03-12) und wirft bei USD->CHF
CREATE FUNCTION zz_rate_b.fn_rate(p_base text, p_quote text, p_as_of date)
RETURNS TABLE(rate numeric, as_of date) LANGUAGE plpgsql STABLE AS $f$
BEGIN
  IF p_quote = 'CHF' THEN RAISE EXCEPTION 'Anbieter kaputt'; END IF;
  IF p_base = 'USD' AND p_quote = 'GBP' THEN rate := 57; as_of := DATE '2026-03-12'; RETURN NEXT; END IF;
  IF p_base = 'USD' AND p_quote = 'EUR' THEN rate := 73; as_of := DATE '2026-03-13'; RETURN NEXT; END IF;
END $f$;
INSERT INTO core.package_registry (package, status) VALUES ('zz_rate_a', 'active'), ('zz_rate_b', 'active');

DO $$
DECLARE
  r jsonb;
BEGIN
  DELETE FROM core.rate_providers;

  -- 1: ohne Anbieter kein Kurs
  r := core.fn_currency_rate('USD', 'EUR');
  IF r IS NOT NULL THEN RAISE EXCEPTION 'FAIL [ohne Anbieter]: %', r; END IF;

  INSERT INTO core.rate_providers (package, rate_fn) VALUES ('zz_rate_a', 'zz_rate_a.fn_rate'), ('zz_rate_b', 'zz_rate_b.fn_rate');

  -- 2: beide kennen USD->EUR: der Anbieter mit dem kleineren Paketnamen (a) gewinnt
  r := core.fn_currency_rate('USD', 'EUR');
  IF (r->>'rate')::numeric IS DISTINCT FROM 41 OR r->>'as_of' IS DISTINCT FROM '2026-03-11' THEN
    RAISE EXCEPTION 'FAIL [Kurs a]: %', r; END IF;

  -- 3: a hat keinen Kurs -> weiter zu b
  r := core.fn_currency_rate('USD', 'GBP');
  IF (r->>'rate')::numeric IS DISTINCT FROM 57 OR r->>'as_of' IS DISTINCT FROM '2026-03-12' THEN
    RAISE EXCEPTION 'FAIL [Kurs b nach a ohne Kurs]: %', r; END IF;

  -- 4: Anbieter wirft -> wie kein Kurs, keine Meldung nach aussen
  r := core.fn_currency_rate('USD', 'CHF');
  IF r IS NOT NULL THEN RAISE EXCEPTION 'FAIL [Fehler im Anbieter]: %', r; END IF;

  -- 5: gleiche Waehrung -> Kurs 1 ohne Anbieter
  r := core.fn_currency_rate('EUR', 'EUR');
  IF (r->>'rate')::numeric IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'FAIL [gleiche Waehrung]: %', r; END IF;

  -- 6: ungueltige Codes
  IF core.fn_currency_rate('usd', 'EUR') IS NOT NULL OR core.fn_currency_rate('USD', NULL) IS NOT NULL
     OR core.fn_currency_rate('USD', 'EURO') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [ungueltiger Code]'; END IF;

  -- 7: inaktives Paket wird uebersprungen (a inaktiv -> USD/EUR kommt von b)
  UPDATE core.package_registry SET status = 'inactive' WHERE package = 'zz_rate_a';
  IF (core.fn_currency_rate('USD', 'EUR')->>'rate')::numeric IS DISTINCT FROM 73 THEN RAISE EXCEPTION 'FAIL [Paket inaktiv]'; END IF;
  UPDATE core.package_registry SET status = 'active' WHERE package = 'zz_rate_a';

  -- 8: fn nicht mehr vorhanden -> uebersprungen, kein Fehler
  DROP FUNCTION zz_rate_a.fn_rate(text, text, date);
  IF (core.fn_currency_rate('USD', 'EUR')->>'rate')::numeric IS DISTINCT FROM 73 THEN RAISE EXCEPTION 'FAIL [fn fehlt]'; END IF;
  r := core.fn_currency_rate('USD', 'GBP');
  IF (r->>'rate')::numeric IS DISTINCT FROM 57 THEN RAISE EXCEPTION 'FAIL [b nach fehlender fn a]: %', r; END IF;

  -- 9: Tabellen-CHECK: rate_fn muss im Schema des eigenen Pakets liegen
  BEGIN
    INSERT INTO core.rate_providers (package, rate_fn) VALUES ('zz_rate_c', 'zz_rate_a.fn_rate');
    RAISE EXCEPTION 'FAIL [CHECK: fremdes Schema]';
  EXCEPTION WHEN check_violation THEN NULL; END;

  RAISE NOTICE 'PASS test_fn_currency_rate (kein Anbieter, Kurs, Reihenfolge, Fehler, inaktiv, fn fehlt, CHECK)';
END $$;

ROLLBACK;
