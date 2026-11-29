-- tests/db/finance/test_fn_bank_initials.sql
-- finance.fn_bank_words / finance.fn_bank_initials: Bank-Kuerzel der Konto-Kachel in der Mini-App (Rechtsform-Woerter
-- fallen weg, zwei Woerter -> je erster Buchstabe, ein kurzes Wort ganz, ein langes Wort die ersten zwei, immer gross,
-- hoechstens drei Zeichen; leer -> NULL). Alle Banknamen erfunden.
BEGIN;
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('Lindenhof Kasse', 'LK'), ('lindenhof kasse', 'LK'), ('Nordische Bank AG', 'NB'),
      ('NWB', 'NWB'), ('K24', 'K24'), ('BKA AG', 'BKA'),
      ('Ulmenbank', 'UL'), ('Förderbank', 'FÖ'), ('Musterbank AG', 'MU'), ('Musterbank N.V.', 'MU'),
      ('Lindenbank eG', 'LI'), ('Ahorn-Kasse', 'AK'), ('NWB-Direkt', 'ND'), ('Oma Muster', 'OM'),
      ('Eichen Bank & Co. KGaA', 'EB'), ('Kiefer und Söhne GmbH', 'KS'), ('  Ahornbank  ', 'AH'),
      ('Erste Zweite Dritte Bank', 'EZ'), ('Bank (Nord)', 'BN')) AS t(bank, want)
  LOOP
    IF finance.fn_bank_initials(r.bank) IS DISTINCT FROM r.want THEN
      RAISE EXCEPTION 'FAIL [Kuerzel %]: % statt %', r.bank, finance.fn_bank_initials(r.bank), r.want;
    END IF;
    IF char_length(finance.fn_bank_initials(r.bank)) > 3 THEN RAISE EXCEPTION 'FAIL [hoechstens 3 Zeichen]: %', r.bank; END IF;
  END LOOP;

  -- kein Kuerzel: leer, nur Leerraum, nur Rechtsform
  IF finance.fn_bank_initials(NULL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [NULL]'; END IF;
  IF finance.fn_bank_initials('') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [leer]'; END IF;
  IF finance.fn_bank_initials('   ') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [Leerraum]'; END IF;
  IF finance.fn_bank_initials('GmbH & Co. KG') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [nur Rechtsform]'; END IF;

  -- Woerter ohne Rechtsform und Satzzeichen (Grundlage fuer „Bank steht schon im Kontonamen")
  IF finance.fn_bank_words('Musterbank N.V.') <> ARRAY['Musterbank'] THEN
    RAISE EXCEPTION 'FAIL [Woerter N.V.]: %', finance.fn_bank_words('Musterbank N.V.'); END IF;
  IF finance.fn_bank_words('Ahorn-Kasse eG') <> ARRAY['Ahorn', 'Kasse'] THEN
    RAISE EXCEPTION 'FAIL [Woerter Bindestrich]: %', finance.fn_bank_words('Ahorn-Kasse eG'); END IF;
  IF finance.fn_bank_words(NULL) <> '{}'::text[] OR finance.fn_bank_words('GmbH & Co. KG') <> '{}'::text[] THEN
    RAISE EXCEPTION 'FAIL [Woerter leer]'; END IF;

  IF (SELECT provolatile FROM pg_proc WHERE oid = 'finance.fn_bank_initials(text)'::regprocedure) <> 'i' THEN
    RAISE EXCEPTION 'FAIL [IMMUTABLE]'; END IF;
  RAISE NOTICE 'PASS fn_bank_initials';
END $$;
ROLLBACK;
