-- tests/db/finance/test_fn_round_money.sql
-- fn_round_money(p_amount, p_currency): Betrag auf die Nachkommastellen der Waehrung runden (finance.currencies.minor_unit).
-- Wertetabelle: 2-stellige Waehrung = round(x, 2) (Gleichheit zum alten Inline-Runden), 0-/3-stellige Waehrung als Soll,
-- unbekannte Waehrung und NULL-Waehrung = 2 Stellen (alter Ersatzwert), NULL-Betrag bleibt NULL.
BEGIN;

DO $$
DECLARE
  r record;
  v_got numeric;
BEGIN
  PERFORM finance.fn_ensure_currency(c) FROM unnest(ARRAY['USD', 'JPY', 'KWD']) c;

  FOR r IN
    SELECT * FROM (VALUES
      ('G1 EUR halber Cent auf',   0.125::numeric,  'EUR', 0.13::numeric),
      ('G2 EUR negativ',          -0.125,           'EUR', -0.13),
      ('G3 EUR schon glatt',       2.5,             'EUR', 2.5),
      ('G4 EUR vier Stellen',      1.2345,          'EUR', 1.23),
      ('G5 USD Uebertrag',         99.995,          'USD', 100),
      ('S1 JPY ohne Stellen',      1.2345,          'JPY', 1),
      ('S2 JPY halbe Einheit',     2.5,             'JPY', 3),
      ('S3 KWD drei Stellen',      1.2345,          'KWD', 1.235),
      ('S4 KWD bleibt genauer',    0.125,           'KWD', 0.125),
      ('U1 unbekannte Waehrung',   1.2345,          'ZZZ', 1.23),
      ('U2 Waehrung NULL',         1.2345,          NULL,  1.23),
      ('U3 Betrag NULL',           NULL,            'EUR', NULL)
    ) t(label, amount, ccy, want)
  LOOP
    v_got := finance.fn_round_money(r.amount, r.ccy);
    IF v_got IS DISTINCT FROM r.want THEN
      RAISE EXCEPTION 'FAIL fn_round_money [%]: got % want %', r.label, v_got, r.want;
    END IF;
    -- Gleichheit zum alten Inline-Runden: jede 2-stellige oder unbekannte Waehrung rundet wie round(x, 2).
    IF left(r.label, 1) IN ('G', 'U') AND v_got IS DISTINCT FROM round(r.amount, 2) THEN
      RAISE EXCEPTION 'FAIL fn_round_money [% gleich round(x,2)]: got % want %', r.label, v_got, round(r.amount, 2);
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS fn_round_money [Wertetabelle 12 Zeilen]';

  -- Gleichheit zur bisherigen Quelle der Aufrufer (Konto -> Waehrung -> minor_unit) fuer jede registrierte Waehrung.
  FOR r IN SELECT c.code, c.minor_unit FROM finance.currencies c LOOP
    IF finance.fn_round_money(1.23456, r.code) IS DISTINCT FROM round(1.23456, r.minor_unit) THEN
      RAISE EXCEPTION 'FAIL fn_round_money [Quelle %]: got % want %', r.code,
        finance.fn_round_money(1.23456, r.code), round(1.23456, r.minor_unit);
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS fn_round_money [jede registrierte Waehrung wie minor_unit]';
END $$;

ROLLBACK;
