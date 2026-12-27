-- ============================================================
-- core.fn_package_source_fns(p_name) (READ) — welche aktiven Pakete liefern <pkg>.<p_name>(jsonb)?
--   Fuer die Sammel-Konventionen fn_open_items und fn_morning_due. Nur eine fn, deren Eigentuemer der des Schemas core ist: sie laeuft
--   mit den Rechten des Aufrufers. RUECKGABE: Zeilen (package, fn) nach Paketname.
--   INVOKER unter der Host-Credential. Tests: tests/db/core/test_fn_open_items.sql, tests/db/core/test_fn_morning_claim.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_package_source_fns(p_name text)
RETURNS TABLE (package text, fn regprocedure)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT r.package, pr.oid::regprocedure
      FROM core.package_registry r
      JOIN pg_catalog.pg_proc pr ON pr.oid = to_regprocedure(format('%I.%I(jsonb)', r.package, p_name))
     WHERE r.status = 'active' AND r.package <> 'core' AND r.package ~ '^[a-z][a-z0-9_]*$'
       AND pr.proowner = (SELECT n.nspowner FROM pg_catalog.pg_namespace n WHERE n.nspname = 'core')
     ORDER BY r.package;
$$;
REVOKE ALL ON FUNCTION core.fn_package_source_fns(text) FROM public;
