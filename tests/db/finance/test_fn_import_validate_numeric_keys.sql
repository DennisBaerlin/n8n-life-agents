-- tests/db/finance/test_fn_import_validate_numeric_keys.sql
-- fn_import_validate_row: jedes Zahlfeld einer Import-Zeile wird vor den Regel-Pruefungen gelesen; ein unlesbarer Wert
-- ergibt die Zeilen-Meldung '<feld> "<wert>" must be a number' mit Feldname, keinen Cast-Fehler. Geprueft fuer die
-- Felder, die erst in spaeteren Zweigen gecastet werden (Sparziel: already_saved; Renteninformation: earning_points,
-- scenario_1pct, scenario_2pct).
BEGIN;

DO $$
DECLARE
  r record;
  v_err TEXT;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('savings_goal',      'already_saved',  '{"name":"__test_ivn_goal__","target_amount":"1000"}'::jsonb),
      ('pension_statement', 'earning_points', '{"pension":"__test_ivn_pen__","projection":"100"}'::jsonb),
      ('pension_statement', 'scenario_1pct',  '{"pension":"__test_ivn_pen__","projection":"100"}'::jsonb),
      ('pension_statement', 'scenario_2pct',  '{"pension":"__test_ivn_pen__","projection":"100"}'::jsonb)
    ) t(row_type, key, base)
  LOOP
    v_err := finance.fn_import_validate_row(gen_random_uuid(), 1, r.row_type, r.base || jsonb_build_object(r.key, 'abc'));
    IF v_err IS DISTINCT FROM format('%s "abc" must be a number', r.key) THEN
      RAISE EXCEPTION 'FAIL fn_import_validate_row [% %]: got %', r.row_type, r.key, v_err;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS fn_import_validate_row [unlesbares Zahlfeld -> Meldung mit Feldname, 4 Felder]';
END $$;

ROLLBACK;
