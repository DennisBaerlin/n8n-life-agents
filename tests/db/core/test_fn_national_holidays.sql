-- tests/db/core/test_fn_national_holidays.sql
-- Ostern, bundesweite Feiertage und naechster Werktag: feste Kalendertage, unabhaengig von der Formel.
BEGIN;

DO $$
DECLARE
  r record;
  v date;
BEGIN
  -- [1] Ostersonntag, samt der zwei Korrektur-Ausnahmen der Osterformel (1954, 1981)
  FOR r IN SELECT * FROM (VALUES (1954, DATE '1954-04-18'), (1981, DATE '1981-04-19'), (2000, DATE '2000-04-23'),
             (2024, DATE '2024-03-31'), (2025, DATE '2025-04-20'), (2026, DATE '2026-04-05'), (2027, DATE '2027-03-28'),
             (2028, DATE '2028-04-16'), (2029, DATE '2029-04-01'), (2030, DATE '2030-04-21')) t(y, d) LOOP
    IF core.fn_easter_sunday(r.y) IS DISTINCT FROM r.d THEN
      RAISE EXCEPTION 'FAIL [1 Ostern %: % statt %]', r.y, core.fn_easter_sunday(r.y), r.d; END IF;
  END LOOP;

  -- [2] genau die neun bundesweiten Feiertage 2027
  IF (SELECT array_agg(d ORDER BY d) FROM unnest(core.fn_national_holidays(2027)) d) IS DISTINCT FROM
     ARRAY['2027-01-01','2027-03-26','2027-03-29','2027-05-01','2027-05-06','2027-05-17','2027-10-03','2027-12-25','2027-12-26']::date[] THEN
    RAISE EXCEPTION 'FAIL [2 Feiertage 2027: %]', core.fn_national_holidays(2027); END IF;

  -- [3] naechster Werktag: Werktag bleibt, Samstag -> Montag, Karfreitag -> Dienstag nach Ostern, Jahreswechsel
  FOR r IN SELECT * FROM (VALUES (DATE '2027-04-12', DATE '2027-04-12'), (DATE '2027-04-10', DATE '2027-04-12'),
             (DATE '2027-03-26', DATE '2027-03-30'), (DATE '2027-12-25', DATE '2027-12-27'), (DATE '2028-01-01', DATE '2028-01-03'),
             (DATE '2026-01-01', DATE '2026-01-02')) t(i, o) LOOP
    v := core.fn_next_workday(r.i);
    IF v IS DISTINCT FROM r.o THEN RAISE EXCEPTION 'FAIL [3 Werktag ab %: % statt %]', r.i, v, r.o; END IF;
  END LOOP;
  IF core.fn_next_workday(NULL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [3 NULL bleibt nicht NULL]'; END IF;

  RAISE NOTICE 'PASS [fn_easter_sunday, fn_national_holidays, fn_next_workday]';
END $$;

ROLLBACK;
