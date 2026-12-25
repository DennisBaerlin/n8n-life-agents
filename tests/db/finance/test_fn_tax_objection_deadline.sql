-- tests/db/finance/test_fn_tax_objection_deadline.sql
-- Ende der Einspruchsfrist aus dem Bescheiddatum (§§ 108, 122, 355 AO); erwartete Tage von Hand am Kalender gerechnet.
BEGIN;

DO $$
DECLARE
  r record;
  v date;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('Werktage',                          DATE '2027-03-08', DATE '2027-04-12'),
      ('Monatswechsel',                     DATE '2027-05-03', DATE '2027-06-07'),
      ('vierter Tag ist ein Samstag',       DATE '2025-02-04', DATE '2025-03-10'),
      ('2024: dritter Tag, Ende am Sonntag', DATE '2024-03-04', DATE '2024-04-08'),
      ('31. Januar + 1 Monat im Schaltjahr', DATE '2028-01-27', DATE '2028-02-29'),
      ('Ende am Karfreitag',                DATE '2027-02-22', DATE '2027-03-30')) t(name, i, o) LOOP
    v := finance.fn_tax_objection_deadline(r.i);
    IF v IS DISTINCT FROM r.o THEN RAISE EXCEPTION 'FAIL [%: % -> % statt %]', r.name, r.i, v, r.o; END IF;
  END LOOP;

  -- Bekanntgabe: letzter Tag alte Regel, erster Tag neue Regel
  IF finance.fn_tax_notice_date(DATE '2024-12-31') IS DISTINCT FROM DATE '2025-01-03' THEN
    RAISE EXCEPTION 'FAIL [31.12.2024: drei Tage, ist %]', finance.fn_tax_notice_date(DATE '2024-12-31'); END IF;
  IF finance.fn_tax_notice_date(DATE '2025-01-02') IS DISTINCT FROM DATE '2025-01-06' THEN
    RAISE EXCEPTION 'FAIL [02.01.2025: vier Tage, ist %]', finance.fn_tax_notice_date(DATE '2025-01-02'); END IF;
  IF finance.fn_tax_objection_deadline(NULL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [NULL]'; END IF;

  RAISE NOTICE 'PASS [fn_tax_notice_date, fn_tax_objection_deadline]';
END $$;

ROLLBACK;
