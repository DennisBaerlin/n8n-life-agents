-- ============================================================
-- core.fn_morning_reserve(p_source, p_key) (WRITE) — eine Quelle der Morgen-Nachricht reserviert ihren Merker
--   core.fn_should_notify mit der Frist general.morning_retry_minutes: core.fn_morning_done schreibt den Merker nach dem Senden fest oder
--   gibt ihn zurueck; stirbt der Lauf dazwischen, meldet ihn der erste Lauf nach der Frist neu.
--   RUECKGABE: true = jetzt melden, false = schon gemeldet oder gerade unterwegs.
--   INVOKER (Aufrufer: Host-Credential). Tests: tests/db/core/test_fn_morning_claim.sql, tests/db/core/test_fn_nudge_stage.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_morning_reserve(p_source text, p_key text)
RETURNS boolean
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN core.fn_should_notify(p_source, p_key, make_interval(mins => core.fn_config_require('core', 'general', 'morning_retry_minutes')::int));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_morning_reserve(text, text) FROM public;
