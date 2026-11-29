-- tests/db/core/test_fn_update_cmp.sql
-- Update-Vergleich mit installiertem Vorab-Stand.
--   core.fn_version_base(t)          = Basis vX.Y.Z als int[] fuer ein stabiles oder Vorab-Tag, sonst NULL.
--   core.fn_update_cmp(target, inst) = 1|0|-1 wie fn_semver_cmp, installiert darf ein Vorab-Tag sein (gleiche Basis -> das
--                                      stabile Ziel ist neuer); Ziel nur stabil, sonst NULL.
-- Gemeinsame Fall-Tabelle mit release_cmp (tests/mock_runtime/cases.sh, Abschnitt VH): rc < stabil, stabil < hoehere Basis.
BEGIN;

DO $$
DECLARE
  v_case text[];
BEGIN
  -- ---------- 1) Basis ----------
  IF core.fn_version_base('v0.51.0') IS DISTINCT FROM ARRAY[0,51,0] THEN RAISE EXCEPTION 'FAIL [1a stabil]'; END IF;
  IF core.fn_version_base('v0.51.0-rc.4') IS DISTINCT FROM ARRAY[0,51,0] THEN RAISE EXCEPTION 'FAIL [1b Vorab]'; END IF;
  IF core.fn_version_base('v1.2.3-beta-2.x') IS DISTINCT FROM ARRAY[1,2,3] THEN RAISE EXCEPTION 'FAIL [1c Vorab mit - und .]'; END IF;
  IF core.fn_version_base('dev') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1d dev]'; END IF;
  IF core.fn_version_base('dev-abc123') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1e dev-<rev>]'; END IF;
  IF core.fn_version_base('v1.2.3-') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1f leerer Vorab-Teil]'; END IF;
  IF core.fn_version_base('v1.2.3-rc..1') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1g leerer Bezeichner]'; END IF;
  IF core.fn_version_base(NULL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1h NULL]'; END IF;

  -- ---------- 2) Vergleich: {Ziel, installiert, erwartet ('' = NULL)} ----------
  FOREACH v_case SLICE 1 IN ARRAY ARRAY[
    ['v0.51.0',      'v0.51.0-rc.4', '1'],    -- fertiges Release ueber seinem Vorab-Stand
    ['v0.51.1',      'v0.51.0-rc.4', '1'],    -- hoehere Basis
    ['v0.50.2',      'v0.51.0-rc.5', '-1'],   -- aelteres stabiles: kein Update
    ['v0.51.0',      'v0.51.0',      '0'],    -- stabil wie fn_semver_cmp
    ['v0.52.0',      'v0.51.0',      '1'],
    ['v0.50.0',      'v0.51.0',      '-1'],
    ['v0.52.0-rc.1', 'v0.51.0',      ''],     -- Vorab-Tag als Ziel: nie
    ['v0.52.0-rc.1', 'v0.51.0-rc.4', ''],
    ['v0.51.0',      'dev',          ''],
    ['v0.51.0',      'dev-abc123',   ''],
    ['v0.51.0',      '',             ''],
    ['nightly',      'v0.51.0-rc.4', '']
  ] LOOP
    IF core.fn_update_cmp(v_case[1], NULLIF(v_case[2], '')) IS DISTINCT FROM NULLIF(v_case[3], '')::int THEN
      RAISE EXCEPTION 'FAIL [2 % gegen %: erwartet %, ist %]', v_case[1], v_case[2], NULLIF(v_case[3], ''),
        core.fn_update_cmp(v_case[1], NULLIF(v_case[2], ''));
    END IF;
  END LOOP;

  RAISE NOTICE 'test_fn_update_cmp: alle Faelle gruen';
END $$;

ROLLBACK;
