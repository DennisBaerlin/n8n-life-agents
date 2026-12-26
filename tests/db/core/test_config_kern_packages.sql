-- tests/db/core/test_config_kern_packages.sql
-- Gesetz config_kern_packages_check: runtime.kern_packages ist 'none' oder eine Kommaliste ohne Leerzeichen; andere Einstellungen berührt es nicht.
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE v text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM core.config WHERE category = 'runtime' AND key = 'kern_packages' AND value = 'none' AND default_value = 'none') THEN RAISE EXCEPTION 'FAIL kern_packages [Standard]'; END IF;
  FOREACH v IN ARRAY ARRAY['career', 'estate,career', 'none'] LOOP
    UPDATE core.config SET value = v WHERE category = 'runtime' AND key = 'kern_packages';
  END LOOP;
  FOREACH v IN ARRAY ARRAY['estate, career', 'Career', 'career,', '', '*'] LOOP
    BEGIN
      UPDATE core.config SET value = v WHERE category = 'runtime' AND key = 'kern_packages';
      RAISE EXCEPTION 'FAIL kern_packages [''%'' angenommen]', v;
    EXCEPTION WHEN check_violation THEN NULL; END;
  END LOOP;
  BEGIN
    UPDATE core.config SET default_value = 'A B' WHERE category = 'runtime' AND key = 'kern_packages';
    RAISE EXCEPTION 'FAIL kern_packages [Standard ungeprüft]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  UPDATE core.config SET value = '15' WHERE category = 'runtime' AND key = 'run_content_days';
  RAISE NOTICE 'PASS kern_packages [Standard none, Liste, verbotene Formen, andere Einstellungen frei]';
END $$;

ROLLBACK;
